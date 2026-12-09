import CommonCrypto
import Foundation

/// A temporary download link for one file. Folders and projects are zipped
/// when the link is made, so the link always serves a single file.
package struct ShareLink: Codable, Equatable, Identifiable {
    /// Random token that is also the URL path. Knowing it is what grants access.
    package var id: String
    /// File name the browser saves the download as.
    package var name: String
    /// File on this Mac that the link serves.
    package var path: String
    /// True when Camp made the file (a zip) and should delete it with the link.
    package var ownsFile: Bool
    package var created: Date
    package var expires: Date
    /// nil means no limit.
    package var maxDownloads: Int?
    package var downloads: Int
    package var passwordSalt: String?
    package var passwordHash: String?
    package var failedPasswordAttempts: Int

    /// After this many wrong passwords the link stops working, so a short
    /// password cannot be guessed by someone on the same network.
    package static let maxPasswordAttempts = 10
    static let pbkdf2Rounds: UInt32 = 120_000

    package var requiresPassword: Bool { passwordHash != nil }
    package var fileURL: URL { URL(fileURLWithPath: path) }

    package enum State: Equatable {
        case active
        case expired
        case usedUp
        case locked
        case missingFile
    }

    package func state(at now: Date = Date(), fileManager: FileManager = .default) -> State {
        if now >= expires { return .expired }
        if let maxDownloads, downloads >= maxDownloads { return .usedUp }
        if failedPasswordAttempts >= Self.maxPasswordAttempts { return .locked }
        if !fileManager.fileExists(atPath: path) { return .missingFile }
        return .active
    }

    package var remainingDownloads: Int? {
        maxDownloads.map { max(0, $0 - downloads) }
    }

    package mutating func setPassword(_ password: String?) throws {
        guard let password, !password.isEmpty else {
            passwordSalt = nil
            passwordHash = nil
            return
        }
        let salt = try Secrets.password(length: 24)
        let hash = Self.hash(password: password, salt: salt)
        guard !hash.isEmpty else {
            throw StackError.message("Camp could not protect the link with that password.")
        }
        passwordSalt = salt
        passwordHash = hash
    }

    package func checkPassword(_ candidate: String) -> Bool {
        guard let passwordHash, let passwordSalt else { return true }
        guard !candidate.isEmpty else { return false }
        let computed = Self.hash(password: candidate, salt: passwordSalt)
        return Self.constantTimeEqual(Array(computed.utf8), Array(passwordHash.utf8))
    }

    static func hash(password: String, salt: String) -> String {
        let passwordBytes = Array(password.utf8).map { Int8(bitPattern: $0) }
        let saltBytes = Array(salt.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordBytes, passwordBytes.count,
            saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            pbkdf2Rounds,
            &derived, derived.count
        )
        // An empty result never matches a stored hash, so a failure denies access.
        guard status == Int32(kCCSuccess) else { return "" }
        return derived.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    package static func makeToken() throws -> String {
        try Secrets.password(length: 32)
    }
}

/// Choices offered when making a link.
package enum ShareExpiry: Int, CaseIterable, Identifiable {
    case oneHour = 3600
    case oneDay = 86400
    case oneWeek = 604800

    package var id: Int { rawValue }
    package var interval: TimeInterval { TimeInterval(rawValue) }

    package var title: String {
        switch self {
        case .oneHour: return "1 hour"
        case .oneDay: return "1 day"
        case .oneWeek: return "7 days"
        }
    }
}

/// Keeps share links in a JSON file only this account can read. Safe to call
/// from the share server's queue and the main thread.
package final class ShareLinkStore: @unchecked Sendable {
    package let file: URL
    package let zipFolder: URL
    private let lock = NSLock()
    private var links: [ShareLink]

    package static var defaultFile: URL { StackLayout.conf.appendingPathComponent("share-links.json") }
    package static var defaultZipFolder: URL { StackLayout.tmp.appendingPathComponent("share", isDirectory: true) }

    package init(file: URL = ShareLinkStore.defaultFile, zipFolder: URL = ShareLinkStore.defaultZipFolder) {
        self.file = file
        self.zipFolder = zipFolder
        if let data = try? Data(contentsOf: file),
           let decoded = try? Self.decoder.decode([ShareLink].self, from: data) {
            links = decoded
        } else {
            links = []
        }
    }

    package var all: [ShareLink] {
        lock.lock(); defer { lock.unlock() }
        return links.sorted { $0.created > $1.created }
    }

    package func link(id: String) -> ShareLink? {
        lock.lock(); defer { lock.unlock() }
        return links.first { $0.id == id }
    }

    /// Makes a link for a file, or zips a folder first and links the zip.
    package func create(
        for source: URL,
        expiry: ShareExpiry,
        maxDownloads: Int?,
        password: String?,
        now: Date = Date()
    ) throws -> ShareLink {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw StackError.message("\(source.lastPathComponent) no longer exists.")
        }
        if let maxDownloads, maxDownloads < 1 {
            throw StackError.message("A download limit has to be at least 1.")
        }
        let token = try ShareLink.makeToken()
        var served = source
        var name = source.lastPathComponent
        var owns = false
        if isDirectory.boolValue {
            served = try zip(folder: source, token: token)
            name = source.lastPathComponent + ".zip"
            owns = true
        }
        var link = ShareLink(
            id: token,
            name: name,
            path: served.path,
            ownsFile: owns,
            created: now,
            expires: now.addingTimeInterval(expiry.interval),
            maxDownloads: maxDownloads,
            downloads: 0,
            passwordSalt: nil,
            passwordHash: nil,
            failedPasswordAttempts: 0
        )
        do {
            try link.setPassword(password)
            try mutate { $0.append(link) }
        } catch {
            if owns { try? FileManager.default.removeItem(at: served) }
            throw error
        }
        return link
    }

    package func remove(id: String) throws {
        var removed: ShareLink?
        try mutate { links in
            if let index = links.firstIndex(where: { $0.id == id }) {
                removed = links.remove(at: index)
            }
        }
        if let removed { deleteOwnedFile(of: removed) }
    }

    /// Drops links that can no longer be used and deletes zips Camp made for them.
    @discardableResult
    package func pruneInactive(now: Date = Date()) -> Int {
        var dropped: [ShareLink] = []
        try? mutate { links in
            dropped = links.filter { $0.state(at: now) != .active }
            links.removeAll { $0.state(at: now) != .active }
        }
        dropped.forEach(deleteOwnedFile)
        return dropped.count
    }

    /// Counts a download if the link still allows one. Returns the link to
    /// serve, or nil when it has expired, run out, or been removed.
    package func claimDownload(id: String, now: Date = Date()) -> ShareLink? {
        var claimed: ShareLink?
        try? mutate { links in
            guard let index = links.firstIndex(where: { $0.id == id }),
                  links[index].state(at: now) == .active else { return }
            links[index].downloads += 1
            claimed = links[index]
        }
        return claimed
    }

    /// Records a wrong password. Returns true once the link is locked.
    @discardableResult
    package func recordFailedPassword(id: String) -> Bool {
        var locked = false
        try? mutate { links in
            guard let index = links.firstIndex(where: { $0.id == id }) else { return }
            links[index].failedPasswordAttempts += 1
            locked = links[index].failedPasswordAttempts >= ShareLink.maxPasswordAttempts
        }
        return locked
    }

    private func mutate(_ change: (inout [ShareLink]) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var copy = links
        try change(&copy)
        guard copy != links else { return }
        try persist(copy)
        links = copy
    }

    private func persist(_ value: [ShareLink]) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(value)
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func zip(folder: URL, token: String) throws -> URL {
        try FileManager.default.createDirectory(at: zipFolder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: zipFolder.path)
        let destination = zipFolder.appendingPathComponent("\(token).zip")
        let result = Shell.run(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", folder.path, destination.path],
            timeout: 600
        )
        guard result.status == 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw StackError.command("ditto", result.combined)
        }
        return destination
    }

    private func deleteOwnedFile(of link: ShareLink) {
        guard link.ownsFile else { return }
        // Only delete files inside Camp's own zip folder, whatever the JSON says.
        let parent = link.fileURL.deletingLastPathComponent().standardizedFileURL.path
        guard parent == zipFolder.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: link.fileURL)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
