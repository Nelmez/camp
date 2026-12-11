import Darwin
import Foundation

/// The request line and headers of an HTTP/1.1 request. Camp Share reads only
/// what it needs: no chunked bodies, no keep-alive, one request per connection.
package struct HTTPRequestHead: Equatable {
    package var method: String
    package var path: String
    package var query: [String: String]
    package var headers: [String: String]

    package static let maxHeaderBytes = 16 * 1024
    private static let terminator = Data([13, 10, 13, 10])

    /// Offset just past the blank line that ends the headers, if it has arrived.
    package static func headerEnd(in data: Data) -> Int? {
        data.range(of: terminator).map { $0.upperBound - data.startIndex }
    }

    package static func parse(_ data: Data) -> HTTPRequestHead? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return nil }
        let method = String(requestLine[0])
        let target = String(requestLine[1])
        guard !method.isEmpty, target.hasPrefix("/") else { return nil }

        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else { return nil }
            headers[name] = value
        }

        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = String(parts[0]).removingPercentEncoding else { return nil }
        let query = parts.count > 1 ? FormEncoding.decode(String(parts[1])) : [:]
        return HTTPRequestHead(method: method, path: path, query: query, headers: headers)
    }

    /// nil when absent; -1 when present but not a valid length.
    package var contentLength: Int64? {
        guard let raw = headers["content-length"] else { return nil }
        guard let value = Int64(raw), value >= 0 else { return -1 }
        return value
    }

    package var isChunked: Bool {
        headers["transfer-encoding"].map { !$0.isEmpty && $0.lowercased() != "identity" } ?? false
    }

    package func cookie(named name: String) -> String? {
        guard let header = headers["cookie"] else { return nil }
        for pair in header.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == name {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}

package enum FormEncoding {
    /// Decodes `a=1&b=two+words` (query strings and urlencoded form bodies).
    package static func decode(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = unescape(String(parts[0]))
            let value = parts.count > 1 ? unescape(String(parts[1])) : ""
            if let key, !key.isEmpty, let value { result[key] = value }
        }
        return result
    }

    private static func unescape(_ text: String) -> String? {
        text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
}

package struct HTTPResponse {
    package var status: Int
    package var headers: [(String, String)]
    package var body: Data

    package init(status: Int, headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    package static func html(_ status: Int, _ page: String, extraHeaders: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(
            status: status,
            headers: [("Content-Type", "text/html; charset=utf-8")] + extraHeaders,
            body: Data(page.utf8)
        )
    }

    package static func text(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")], body: Data(message.utf8))
    }

    package static func redirect(to location: String, extraHeaders: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: 303, headers: [("Location", location)] + extraHeaders)
    }

    /// Headers sent with every response: no caching, no sniffing, no referrer,
    /// and a policy that only lets pages talk back to this server.
    package static let securityHeaders: [(String, String)] = [
        ("Cache-Control", "no-store"),
        ("X-Content-Type-Options", "nosniff"),
        ("Referrer-Policy", "no-referrer"),
        ("X-Frame-Options", "DENY"),
        ("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; img-src 'self' data:; frame-ancestors 'none'"),
        ("Connection", "close"),
    ]

    /// Status line and headers. `contentLength` overrides the body size for streamed files.
    package func headData(contentLength: Int64? = nil) -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (name, value) in Self.securityHeaders + headers {
            text += "\(name): \(value)\r\n"
        }
        text += "Content-Length: \(contentLength ?? Int64(body.count))\r\n\r\n"
        return Data(text.utf8)
    }

    package static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 303: return "See Other"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 410: return "Gone"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 507: return "Insufficient Storage"
        default: return "Status"
        }
    }

    /// `attachment` disposition with an ASCII fallback and the UTF-8 name.
    package static func attachment(filename: String) -> String {
        let ascii = String(filename.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && scalar.value >= 0x20 && scalar != "\"" && scalar != "\\" ? Character(scalar) : "_"
        })
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ascii
        return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
    }
}

package enum ShareFileNames {
    /// Turns a name sent by a browser into a plain file name, or nil if
    /// nothing usable is left. Strips folders, control characters, and
    /// leading dots so an upload cannot escape the drop folder or hide itself.
    package static func sanitize(_ raw: String) -> String? {
        let lastComponent = raw
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last.map(String.init) ?? ""
        var cleaned = String(lastComponent.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && scalar != ":"
        }.map(Character.init))
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.utf8.count > 200 { cleaned.removeLast() }
        return cleaned.isEmpty ? nil : cleaned
    }

    /// `photo.jpg` → `photo 2.jpg` → `photo 3.jpg` until the name is free.
    package static func uniqueURL(for name: String, in folder: URL, fileManager: FileManager = .default) -> URL {
        let first = folder.appendingPathComponent(name)
        guard fileManager.fileExists(atPath: first.path) else { return first }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
            let url = folder.appendingPathComponent(candidate)
            if !fileManager.fileExists(atPath: url.path) { return url }
            counter += 1
        }
    }

    /// Regular, visible files directly inside `folder`. Symlinks are skipped
    /// so a link inside the drop folder cannot expose the rest of the disk.
    package static func listing(of folder: URL, fileManager: FileManager = .default) -> [(name: String, size: Int64, modified: Date)] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return [] }
        var files: [(String, Int64, Date)] = []
        for name in names where !name.hasPrefix(".") {
            if let entry = regularFile(named: name, in: folder, fileManager: fileManager) {
                files.append((name, entry.size, entry.modified))
            }
        }
        return files.sorted { $0.2 > $1.2 }.map { (name: $0.0, size: $0.1, modified: $0.2) }
    }

    /// The file `name` inside `folder` if it is a visible regular file (not a link or folder).
    package static func regularFile(named name: String, in folder: URL, fileManager: FileManager = .default) -> (url: URL, size: Int64, modified: Date)? {
        guard sanitize(name) == name else { return nil }
        let url = folder.appendingPathComponent(name)
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = attributes[.modificationDate] as? Date ?? .distantPast
        return (url, size, modified)
    }
}

/// Which addresses count as "this network".
package enum LANAddress {
    package struct Interface: Equatable {
        package var name: String
        package var address: String
    }

    /// 10/8, 172.16/12, 192.168/16 and 169.254/16 (self-assigned).
    package static func isPrivate(ipv4 bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true
        default: return false
        }
    }

    package static func isLoopback(ipv4 bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 127
    }

    /// Peers Camp Share answers: private and link-local IPv4, loopback,
    /// IPv6 link-local and unique-local, and IPv4-mapped forms of those.
    package static func isAllowedPeer(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            return isPrivate(ipv4: bytes) || isLoopback(ipv4: bytes)
        }
        guard bytes.count == 16 else { return false }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return isAllowedPeer(Array(bytes[12..<16]))
        }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }   // ::1
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return true }             // fe80::/10
        if (bytes[0] & 0xfe) == 0xfc { return true }                                  // fc00::/7
        return false
    }

    package static func parseIPv4(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard let value = UInt8(part), String(value) == part else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    /// Private IPv4 addresses on interfaces that are up, Wi-Fi and Ethernet first.
    package static func current() -> [Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [Interface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            guard let bytes = parseIPv4(text), isPrivate(ipv4: bytes) else { continue }
            found.append(Interface(name: String(cString: entry.pointee.ifa_name), address: text))
        }
        return sortedByPreference(found)
    }

    package static func preferred() -> String? { current().first?.address }

    /// en* (Wi-Fi, Ethernet) before bridges and VPNs; self-assigned 169.254 last.
    package static func sortedByPreference(_ interfaces: [Interface]) -> [Interface] {
        func rank(_ interface: Interface) -> Int {
            var score = interface.name.hasPrefix("en") ? 0 : 10
            if interface.address.hasPrefix("169.254.") { score += 100 }
            return score
        }
        return interfaces.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }
}

package enum HTML {
    package static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            default: result.append(character)
            }
        }
        return result
    }

    package static func byteCount(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}
