import Foundation

/// Runs the bundled `mariadb` and `mariadb-dump` tools against the active
/// project's server, over its socket, as root.
package struct MariaDBClient {
    package static let systemDatabases: Set<String> = ["information_schema", "performance_schema", "mysql", "sys"]

    package init() {}

    package static func clientPath() throws -> String {
        guard let client = StackLayout.binary(["bin/mariadb", "bin/mysql"]) else {
            throw StackError.message("The mariadb client is not in the Camp prefix. Reinstall the stack from Camp.")
        }
        return client.path
    }

    package static func dumpPath() throws -> String {
        guard let tool = StackLayout.binary(["bin/mariadb-dump", "bin/mysqldump"]) else {
            throw StackError.message("mariadb-dump is not in the Camp prefix. Reinstall the stack from Camp.")
        }
        return tool.path
    }

    /// Quotes an identifier for SQL: `name`, with backticks doubled.
    package static func quoted(_ identifier: String) -> String {
        "`" + identifier.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// The databases in `SHOW DATABASES` output that belong to the user.
    package static func userDatabases(in showDatabasesOutput: String) -> [String] {
        showDatabasesOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !systemDatabases.contains($0.lowercased()) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    package func userDatabases() throws -> [String] {
        let result = try withDefaultsFile { defaults in
            Shell.run(executable: try Self.clientPath(), arguments: [
                "--defaults-file=\(defaults.path)", "-N", "-B", "-e", "SHOW DATABASES",
            ])
        }
        guard result.status == 0 else { throw StackError.command("mariadb (listing databases)", result.combined) }
        return Self.userDatabases(in: result.stdout)
    }

    package func execute(_ sql: String, timeout: TimeInterval = 600) throws {
        let result = try withDefaultsFile { defaults in
            Shell.run(
                executable: try Self.clientPath(),
                arguments: ["--defaults-file=\(defaults.path)", "--default-character-set=utf8mb4", "-e", sql],
                timeout: timeout
            )
        }
        guard result.status == 0 else { throw StackError.command("mariadb", result.combined) }
    }

    /// Runs `body` with a client options file that holds the root password.
    /// The file is readable only by this user and removed afterwards, so the
    /// password never shows up in a process list.
    package func withDefaultsFile<T>(_ body: (URL) throws -> T) throws -> T {
        let manager = FileManager.default
        try manager.createDirectory(at: StackLayout.tmp, withIntermediateDirectories: true)
        let url = StackLayout.tmp.appendingPathComponent("client-\(UUID().uuidString).cnf")
        var text = "[client]\nuser=root\nsocket=\(StackLayout.mysqlSocket.path)\nprotocol=socket\n"
        if let password = CredentialStore.get(account: CredentialStore.databaseAccount), !password.isEmpty {
            text += "password=\(password)\n"
        }
        guard manager.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw StackError.message("Camp could not write \(url.path).")
        }
        defer { try? manager.removeItem(at: url) }
        return try body(url)
    }
}
