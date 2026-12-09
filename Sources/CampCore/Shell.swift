import Darwin
import Foundation
import LocalAuthentication
import Security

package struct ShellResult {
    package var status: Int32
    package var stdout: String
    package var stderr: String

    package var combined: String { stdout + stderr }
}

package enum Shell {
    /// How long `run` waits by default before it stops a command.
    package static let defaultTimeout: TimeInterval = 60
    /// Exit status `run` reports when it had to stop a command (as timeout(1) does).
    package static let timedOutStatus: Int32 = 124

    /// Runs a command and collects its output. A command still running after
    /// `timeout` seconds gets SIGTERM, then SIGKILL two seconds later, and the
    /// result has status `timedOutStatus`, so a hung `launchctl` or database
    /// client cannot stall Camp.
    @discardableResult
    package static func run(
        executable: String,
        arguments: [String] = [],
        directory: URL? = nil,
        stdin: String? = nil,
        timeout: TimeInterval = defaultTimeout
    ) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let out = Pipe()
        let err = Pipe()
        let input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return ShellResult(status: 127, stdout: "", stderr: error.localizedDescription)
        }

        // Collect output as it arrives rather than reading to EOF. A process
        // started at the same moment on another thread can inherit these pipe
        // ends and hold them open long after our command exits, so EOF may
        // come late; the bytes our command wrote are already here by then.
        let group = DispatchGroup()
        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        func collect(_ pipe: Pipe, into append: @escaping (Data) -> Void) {
            group.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    group.leave()
                } else {
                    lock.lock(); append(chunk); lock.unlock()
                }
            }
        }
        collect(out) { outData.append($0) }
        collect(err) { errData.append($0) }
        if let stdin {
            // Write off the calling thread: a child that never reads its
            // input must not block us past the timeout.
            DispatchQueue.global().async {
                input.fileHandleForWriting.write(Data(stdin.utf8))
                input.fileHandleForWriting.closeFile()
            }
        } else {
            input.fileHandleForWriting.closeFile()
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
        }
        // Wait briefly for EOF, then stop reading: whatever still holds the
        // pipes open is not our command.
        if group.wait(timeout: .now() + 0.5) == .timedOut {
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            lock.lock()
            outData.append(Self.drain(out.fileHandleForReading))
            errData.append(Self.drain(err.fileHandleForReading))
            lock.unlock()
        }
        lock.lock()
        let stdoutText = String(data: outData, encoding: .utf8) ?? ""
        var stderrText = String(data: errData, encoding: .utf8) ?? ""
        lock.unlock()
        if timedOut {
            let name = URL(fileURLWithPath: executable).lastPathComponent
            stderrText += "\n\(name) did not finish within \(Int(timeout)) seconds and was stopped.\n"
            return ShellResult(status: timedOutStatus, stdout: stdoutText, stderr: stderrText)
        }
        return ShellResult(status: process.terminationStatus, stdout: stdoutText, stderr: stderrText)
    }

    /// Reads whatever is buffered in a pipe without waiting for more.
    private static func drain(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    @discardableResult
    package static func stream(
        executable: String,
        arguments: [String] = [],
        onOutput: @escaping (String) -> Void
    ) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
            onOutput(text)
        }
        do {
            try process.run()
        } catch {
            onOutput(error.localizedDescription + "\n")
            return 127
        }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        return process.terminationStatus
    }
}

/// Camp's generated passwords (MariaDB root, FTP, phpMyAdmin blowfish secret).
///
/// The store is `conf/.credentials`: a JSON file readable only by the user who
/// owns Camp's data folder (mode 0600). This is deliberate. The MariaDB root
/// password must also sit in `conf/camp-web.php` so phpMyAdmin can log in, and
/// Camp's ad-hoc signature changes with every update, so Keychain items it
/// creates would prompt for access after each update. Earlier builds also
/// wrote to the login Keychain; those items are read once, without any UI, to
/// migrate them into the file.
package enum CredentialStore {
    package static let service = "com.nelmez.camp"
    package static let databaseAccount = "mariadb-root"
    package static let ftpAccount = "ftp-camp"
    package static let blowfishAccount = "phpmyadmin-blowfish"

    package static func set(account: String, password: String) throws {
        var stored = try load()
        stored[account] = password
        try save(stored)
    }

    package static func get(account: String) -> String? {
        if let stored = try? load(), let value = stored[account], !value.isEmpty {
            return value
        }
        // Migrate passwords from older builds: the database password from
        // camp-web.php, then anything left in the login Keychain.
        var recovered: String?
        if account == databaseAccount {
            recovered = readDatabasePasswordFromWebConfig()
        }
        if recovered == nil {
            recovered = legacyKeychainPassword(account: account)
        }
        if let recovered {
            try? set(account: account, password: recovered)
        }
        return recovered
    }

    /// The phpMyAdmin cookie secret, generated and stored on first use so it
    /// stays the same across config rewrites.
    package static func blowfishSecret() throws -> String {
        if let existing = get(account: blowfishAccount) { return existing }
        let secret = try Secrets.password(length: 32)
        try set(account: blowfishAccount, password: secret)
        return secret
    }

    package static func remove(account: String) throws {
        var stored = try load()
        guard stored.removeValue(forKey: account) != nil else { return }
        try save(stored)
    }

    private static func load() throws -> [String: String] {
        let url = StackLayout.credentials
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        try restrictPermissions(url)
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw StackError.message("\(url.path) is not a valid Camp credentials file.")
        }
        return json
    }

    private static func save(_ stored: [String: String]) throws {
        let data = try JSONSerialization.data(withJSONObject: stored, options: [.prettyPrinted, .sortedKeys])
        let url = StackLayout.credentials
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Create the file 0600 before any secret is written into it.
        if !manager.fileExists(atPath: url.path) {
            guard manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw StackError.message("Camp could not create \(url.path).")
            }
        }
        try restrictPermissions(url)
        try data.write(to: url, options: .atomic)
        try restrictPermissions(url)
    }

    private static func restrictPermissions(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if (attributes[.posixPermissions] as? NSNumber)?.intValue != 0o600 {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private static func legacyKeychainPassword(account: String) -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let password = String(data: data, encoding: .utf8), !password.isEmpty {
            return password
        }
        return nil
    }

    private static func readDatabasePasswordFromWebConfig() -> String? {
        let web = StackLayout.conf.appendingPathComponent("camp-web.php")
        guard let content = try? String(contentsOf: web, encoding: .utf8) else { return nil }
        let pattern = #"'password'\s*=>\s*'([^']*)'"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: content) else {
            return nil
        }
        let password = String(content[range])
        return password.isEmpty ? nil : password
    }
}

package enum Secrets {
    package static func password(length: Int) throws -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        guard length > 0 else { return "" }
        let usableByteLimit = 256 - (256 % alphabet.count)
        var result = [Character]()
        result.reserveCapacity(length)
        while result.count < length {
            let needed = length - result.count
            var bytes = [UInt8](repeating: 0, count: max(16, needed * 2))
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            guard status == errSecSuccess else {
                throw StackError.message("macOS could not provide secure random bytes for a Camp credential (\(status)).")
            }
            for byte in bytes where Int(byte) < usableByteLimit {
                result.append(alphabet[Int(byte) % alphabet.count])
                if result.count == length { break }
            }
        }
        return String(result)
    }
}
