import Foundation
import Network

/// Camp Share's web server: the drop folder and share links.
///
/// It runs inside the Camp app only while Camp Share is turned on, and binds
/// to one private LAN address (never 0.0.0.0), so nothing listens when the
/// feature is off and nothing outside the local network can connect when it
/// is on. Connections from addresses that are not private or link-local are
/// closed before they are read, as a second line of defence.
///
/// The drop folder needs an access key that Camp puts in the QR code. The
/// first visit swaps it for an HttpOnly cookie. Share links need their own
/// random token, and the download itself is a POST so link previews in chat
/// apps cannot use up a download.
package final class ShareServer: @unchecked Sendable {
    package struct Configuration: Equatable {
        package var host: String
        package var port: Int
        package var dropFolder: URL
        package var displayName: String
        package var maxUploadBytes: Int64

        package init(host: String, port: Int, dropFolder: URL, displayName: String, maxUploadBytes: Int64 = 8 << 30) {
            self.host = host
            self.port = port
            self.dropFolder = dropFolder
            self.displayName = displayName
            self.maxUploadBytes = maxUploadBytes
        }
    }

    package enum Status: Equatable {
        case stopped
        case starting
        case running
        case failed(String)
    }

    package static let cookieName = "camp_share"
    static let maxConnections = 64
    static let idleTimeout: TimeInterval = 60
    static let chunkSize = 256 * 1024

    package let store: ShareLinkStore
    let queue = DispatchQueue(label: "camp.share.server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ShareConnection] = [:]
    private var _status: Status = .stopped
    private var _configuration: Configuration?
    private var _boundPort: Int?
    private var _accessKey = ""

    /// Called on the server's queue whenever the status changes.
    package var onStatusChange: ((Status) -> Void)?

    package init(store: ShareLinkStore) {
        self.store = store
    }

    package var status: Status { queue.sync { _status } }
    package var configuration: Configuration? { queue.sync { _configuration } }

    /// Address phones open, without the key. nil unless running.
    package var baseURL: URL? {
        queue.sync {
            guard _status == .running, let config = _configuration, let port = _boundPort else { return nil }
            return URL(string: "http://\(config.host):\(port)")
        }
    }

    /// Drop folder address with its access key, for the QR code.
    package var dropURL: URL? {
        guard let base = baseURL else { return nil }
        let key = queue.sync { _accessKey }
        return URL(string: "\(base.absoluteString)/drop?k=\(key)")
    }

    package func url(for link: ShareLink) -> URL? {
        baseURL.flatMap { URL(string: "\($0.absoluteString)/s/\(link.id)") }
    }

    package func start(_ configuration: Configuration) throws {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: configuration.port)),
              (0...65535).contains(configuration.port) else {
            throw StackError.message("Camp Share has an invalid port.")
        }
        guard let bytes = LANAddress.parseIPv4(configuration.host),
              LANAddress.isPrivate(ipv4: bytes) || LANAddress.isLoopback(ipv4: bytes) else {
            throw StackError.message("Camp Share only listens on a private network address.")
        }
        try FileManager.default.createDirectory(at: configuration.dropFolder, withIntermediateDirectories: true)
        let key = try Secrets.password(length: 24)

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(configuration.host), port: port)
        let listener = try NWListener(using: parameters)

        queue.sync {
            stopLocked()
            self._configuration = configuration
            self._accessKey = key
            self._boundPort = nil
            self.listener = listener
            setStatus(.starting)
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                self._boundPort = listener.port.map { Int($0.rawValue) } ?? configuration.port
                self.setStatus(.running)
            case .failed(let error):
                self.stopLocked()
                self.setStatus(.failed(Self.describe(error)))
            case .waiting(let error):
                self.setStatus(.failed(Self.describe(error)))
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    /// Stops listening and closes every connection. With a reason, the
    /// status becomes `.failed(reason)` so the app can say why.
    package func stop(reason: String? = nil) {
        queue.sync {
            stopLocked()
            _configuration = nil
            setStatus(reason.map { .failed($0) } ?? .stopped)
        }
    }

    /// Waits until the listener is ready or failed. For tests and the CLI.
    package func waitUntilStarted(timeout: TimeInterval = 5) -> Status {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = status
            if current != .starting { return current }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return status
    }

    private func stopLocked() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.close() }
        connections.removeAll()
        _boundPort = nil
    }

    private func setStatus(_ status: Status) {
        guard status != _status else { return }
        _status = status
        onStatusChange?(status)
    }

    private static func describe(_ error: NWError) -> String {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return "Another program is using that port. Pick a different one in Settings."
        }
        if case .posix(let code) = error, code == .EADDRNOTAVAIL {
            return "The network address changed. Camp Share will restart on the new one."
        }
        return error.localizedDescription
    }

    // MARK: Connections (all on `queue`)

    private func accept(_ connection: NWConnection) {
        guard Self.peerAllowed(connection.endpoint), connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let handler = ShareConnection(connection: connection, server: self)
        connections[ObjectIdentifier(handler)] = handler
        handler.start()
    }

    func finished(_ handler: ShareConnection) {
        connections.removeValue(forKey: ObjectIdentifier(handler))
    }

    static func peerAllowed(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return LANAddress.isAllowedPeer(Array(address.rawValue))
        case .ipv6(let address): return LANAddress.isAllowedPeer(Array(address.rawValue))
        default: return false
        }
    }

    // MARK: Routing

    func handle(_ request: HTTPRequestHead, on connection: ShareConnection) {
        guard let config = _configuration else { return connection.respond(.text(503, "Camp Share is off.")) }
        let path = request.path

        if path == "/" {
            if hasDropAccess(request) { return connection.respond(.redirect(to: "/drop")) }
            return connection.respond(.html(404, SharePages.message(
                title: "Camp Share",
                detail: "Scan the QR code in Camp on the Mac to open the drop folder."
            )))
        }

        if path == "/drop" {
            guard request.method == "GET" else { return connection.respond(.text(405, "Use GET.")) }
            if let key = request.query["k"] {
                guard Self.matches(key, _accessKey) else { return forbidden(connection) }
                let cookie = "\(Self.cookieName)=\(_accessKey); Path=/; HttpOnly; SameSite=Strict"
                return connection.respond(.redirect(to: "/drop", extraHeaders: [("Set-Cookie", cookie)]))
            }
            guard hasDropAccess(request) else { return forbidden(connection) }
            let files = ShareFileNames.listing(of: config.dropFolder)
            return connection.respond(.html(200, SharePages.drop(macName: config.displayName, files: files)))
        }

        if path.hasPrefix("/drop/files/") {
            guard request.method == "GET" else { return connection.respond(.text(405, "Use GET.")) }
            guard hasDropAccess(request) else { return forbidden(connection) }
            let name = String(path.dropFirst("/drop/files/".count))
            guard let file = ShareFileNames.regularFile(named: name, in: config.dropFolder) else {
                return connection.respond(.text(404, "That file is not in the drop folder."))
            }
            return connection.sendFile(file.url, downloadName: name)
        }

        if path == "/drop/upload" {
            guard request.method == "PUT" else { return connection.respond(.text(405, "Use PUT.")) }
            // The custom header forces a CORS preflight, which this server never approves,
            // so another web page cannot make a visitor's browser upload here.
            guard hasDropAccess(request), request.headers["x-camp-share"] == "1" else {
                return connection.discardBody(request) { [weak self] in self?.forbidden(connection) }
            }
            return receiveUpload(request, config: config, on: connection)
        }

        if path.hasPrefix("/s/") {
            return handleLink(request, on: connection)
        }

        connection.respond(.text(404, "Not found."))
    }

    private func handleLink(_ request: HTTPRequestHead, on connection: ShareConnection) {
        let parts = request.path.dropFirst(3).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let token = parts.first, !token.isEmpty, parts.count <= 2 else {
            return connection.respond(.text(404, "Not found."))
        }
        guard let link = store.link(id: token), link.state() == .active else {
            return connection.respond(.html(410, SharePages.message(
                title: "Link not available",
                detail: "This link has expired, reached its download limit, or was removed."
            )))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: link.path)[.size] as? NSNumber)?.int64Value ?? 0

        if parts.count == 1 {
            guard request.method == "GET" else { return connection.respond(.text(405, "Use GET.")) }
            return connection.respond(.html(200, SharePages.link(link, size: size)))
        }
        guard parts[1] == "download", request.method == "POST" else {
            return connection.respond(.text(404, "Not found."))
        }
        connection.readSmallBody(request, limit: 4096) { [weak self] body in
            guard let self else { return }
            guard let body else { return connection.respond(.text(400, "Bad request.")) }
            if link.requiresPassword {
                let form = FormEncoding.decode(String(decoding: body, as: UTF8.self))
                guard link.checkPassword(form["password"] ?? "") else {
                    let locked = self.store.recordFailedPassword(id: link.id)
                    if locked {
                        return connection.respond(.html(410, SharePages.message(
                            title: "Link locked",
                            detail: "Too many wrong passwords. Ask for a new link."
                        )))
                    }
                    return connection.respond(.html(403, SharePages.link(link, size: size, wrongPassword: true)))
                }
            }
            guard let claimed = self.store.claimDownload(id: link.id) else {
                return connection.respond(.html(410, SharePages.message(
                    title: "Link not available",
                    detail: "This link has expired, reached its download limit, or was removed."
                )))
            }
            connection.sendFile(claimed.fileURL, downloadName: claimed.name)
        }
    }

    private func receiveUpload(_ request: HTTPRequestHead, config: Configuration, on connection: ShareConnection) {
        guard !request.isChunked, let length = request.contentLength, length >= 0 else {
            return connection.discardBody(request) { connection.respond(.text(411, "Camp Share needs the file size up front.")) }
        }
        guard length <= config.maxUploadBytes else {
            return connection.respond(.text(413, "That file is larger than Camp Share accepts (\(HTML.byteCount(config.maxUploadBytes)))."))
        }
        guard let name = request.query["name"].flatMap(ShareFileNames.sanitize) else {
            return connection.discardBody(request) { connection.respond(.text(400, "That file name cannot be saved.")) }
        }
        let free = (try? config.dropFolder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).flatMap { $0 }.map(Int64.init)
        if let free, free < length + (256 << 20) {
            return connection.discardBody(request) { connection.respond(.text(507, "The Mac does not have enough free space for that file.")) }
        }
        let partial = config.dropFolder.appendingPathComponent(".camp-upload-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: partial) else {
            return connection.discardBody(request) { connection.respond(.text(500, "Camp could not write to the drop folder.")) }
        }
        connection.streamBody(length: length, into: handle) { [weak self] ok in
            try? handle.close()
            guard self != nil else { return }
            guard ok else {
                try? FileManager.default.removeItem(at: partial)
                return connection.respond(.text(400, "The upload stopped before it finished."))
            }
            let destination = ShareFileNames.uniqueURL(for: name, in: config.dropFolder)
            do {
                try FileManager.default.moveItem(at: partial, to: destination)
                connection.respond(.text(201, destination.lastPathComponent))
            } catch {
                try? FileManager.default.removeItem(at: partial)
                connection.respond(.text(500, "Camp could not save the file."))
            }
        }
    }

    private func hasDropAccess(_ request: HTTPRequestHead) -> Bool {
        guard let cookie = request.cookie(named: Self.cookieName) else { return false }
        return Self.matches(cookie, _accessKey)
    }

    private func forbidden(_ connection: ShareConnection) {
        connection.respond(.html(403, SharePages.message(
            title: "Camp Share",
            detail: "This address needs the QR code from Camp. Scan it again on the Mac; it changes each time Camp Share starts."
        )))
    }

    static func matches(_ candidate: String, _ key: String) -> Bool {
        !key.isEmpty && ShareLink.constantTimeEqual(Array(candidate.utf8), Array(key.utf8))
    }
}

/// One HTTP exchange on one TCP connection. Lives on the server's queue.
final class ShareConnection {
    private let connection: NWConnection
    private weak var server: ShareServer?
    private var buffer = Data()
    private var idleTimer: DispatchWorkItem?
    private var closed = false
    private var responded = false

    init(connection: NWConnection, server: ShareServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        guard let server else { return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: server.queue)
        touch()
        readHead()
    }

    private func touch() {
        idleTimer?.cancel()
        guard let server, !closed else { return }
        let timer = DispatchWorkItem { [weak self] in self?.close() }
        idleTimer = timer
        server.queue.asyncAfter(deadline: .now() + ShareServer.idleTimeout, execute: timer)
    }

    private func readHead() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            self.touch()
            if let data { self.buffer.append(data) }
            if let end = HTTPRequestHead.headerEnd(in: self.buffer) {
                guard end <= HTTPRequestHead.maxHeaderBytes,
                      let head = HTTPRequestHead.parse(self.buffer.prefix(end)) else {
                    return self.respond(.text(end > HTTPRequestHead.maxHeaderBytes ? 431 : 400, "Bad request."))
                }
                self.buffer = Data(self.buffer.dropFirst(end))
                self.server?.handle(head, on: self)
            } else if self.buffer.count > HTTPRequestHead.maxHeaderBytes {
                self.respond(.text(431, "Request headers are too large."))
            } else if isComplete || error != nil {
                self.close()
            } else {
                self.readHead()
            }
        }
    }

    /// Reads a short request body (a form) fully into memory.
    func readSmallBody(_ request: HTTPRequestHead, limit: Int, completion: @escaping (Data?) -> Void) {
        guard !request.isChunked else { return completion(nil) }
        let length = Int(request.contentLength ?? 0)
        guard length >= 0, length <= limit else { return completion(nil) }
        func step() {
            if buffer.count >= length {
                return completion(Data(buffer.prefix(length)))
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return }
                self.touch()
                if let data { self.buffer.append(data) }
                if self.buffer.count >= length { return completion(Data(self.buffer.prefix(length))) }
                if isComplete || error != nil { return completion(nil) }
                step()
            }
        }
        step()
    }

    /// Reads and throws away a request body of up to `limit` bytes before
    /// answering. Clients such as browsers and URLSession only read the
    /// response once they have sent the whole body, so refusing an upload
    /// without draining it leaves them waiting. Larger bodies are not read:
    /// the reply is sent and the connection closed.
    func discardBody(_ request: HTTPRequestHead, limit: Int64 = 4 << 20, then reply: @escaping () -> Void) {
        guard !request.isChunked, let length = request.contentLength, length > 0, length <= limit else {
            return reply()
        }
        var remaining = length - Int64(buffer.count)
        buffer = Data()
        func step() {
            if remaining <= 0 { return reply() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: Int(min(remaining, Int64(ShareServer.chunkSize)))) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return }
                self.touch()
                remaining -= Int64(data?.count ?? 0)
                if remaining <= 0 || isComplete || error != nil { return reply() }
                step()
            }
        }
        step()
    }

    /// Writes exactly `length` body bytes to `handle`, then calls `completion(true)`.
    func streamBody(length: Int64, into handle: FileHandle, completion: @escaping (Bool) -> Void) {
        var remaining = length
        func write(_ data: Data) -> Bool {
            let slice = data.prefix(Int(min(Int64(data.count), remaining)))
            guard !slice.isEmpty else { return true }
            do {
                try handle.write(contentsOf: slice)
            } catch {
                return false
            }
            remaining -= Int64(slice.count)
            return true
        }
        guard write(buffer) else { return completion(false) }
        buffer = Data()
        func step() {
            if remaining == 0 { return completion(true) }
            let want = Int(min(remaining, Int64(ShareServer.chunkSize)))
            connection.receive(minimumIncompleteLength: 1, maximumLength: want) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return completion(false) }
                self.touch()
                if let data, !write(data) { return completion(false) }
                if remaining == 0 { return completion(true) }
                if isComplete || error != nil { return completion(false) }
                step()
            }
        }
        step()
    }

    func respond(_ response: HTTPResponse) {
        guard !responded, !closed else { return }
        responded = true
        var payload = response.headData()
        payload.append(response.body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    /// Streams a file as an attachment in chunks so large files never sit in memory.
    func sendFile(_ url: URL, downloadName: String) {
        guard !responded, !closed else { return }
        guard let handle = try? FileHandle(forReadingFrom: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
            return respond(.text(404, "That file is no longer available."))
        }
        responded = true
        let head = HTTPResponse(status: 200, headers: [
            ("Content-Type", "application/octet-stream"),
            ("Content-Disposition", HTTPResponse.attachment(filename: downloadName)),
        ]).headData(contentLength: size)
        var sent: Int64 = 0
        func pump(_ chunk: Data) {
            let isLast = sent >= size
            // Every part goes out in the same (final) message context, completed
            // only by the last part. Switching contexts mid-stream leaves the
            // earlier, never-completed message blocking the last chunk.
            connection.send(content: chunk, contentContext: .finalMessage, isComplete: isLast,
                            completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { try? handle.close(); return }
                self.touch()
                if error != nil || isLast {
                    try? handle.close()
                    return self.close()
                }
                let want = Int(min(Int64(ShareServer.chunkSize), size - sent))
                guard let next = try? handle.read(upToCount: want), !next.isEmpty else {
                    // The file shrank while sending; stop rather than send a short body.
                    try? handle.close()
                    return self.close()
                }
                sent += Int64(next.count)
                pump(next)
            })
        }
        if size == 0 {
            pump(head)
        } else {
            // Send headers first as a message of their own, then the file.
            connection.send(content: head, contentContext: .finalMessage, isComplete: false, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { try? handle.close(); return }
                guard error == nil, let first = try? handle.read(upToCount: Int(min(Int64(ShareServer.chunkSize), size))), !first.isEmpty else {
                    try? handle.close()
                    return self.close()
                }
                sent = Int64(first.count)
                pump(first)
            })
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        idleTimer?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.finished(self)
    }
}
