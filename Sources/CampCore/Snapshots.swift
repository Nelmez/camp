import Foundation

/// A saved copy of one project's web files and database, taken together so
/// the two can be rolled back to the same moment.
///
/// Snapshots live in `dataRoot/snapshots/<project id>/<snapshot id>/`, outside
/// the project folder, so restoring a project's files never touches its
/// snapshots and FTP users cannot see them. Each folder holds:
/// - `files.tar.gz`: the project's `htdocs` folder.
/// - `database.sql.gz`: a `mariadb-dump` of the project's databases, taken
///   while its MariaDB was running (`database == .dump`), or
/// - `mysql.tar.gz`: the project's whole MariaDB data folder, copied while
///   its MariaDB was stopped (`database == .dataFolder`).
/// - `snapshot.json`: this manifest, written last. A folder without it is an
///   unfinished snapshot and is ignored.
package struct ProjectSnapshot: Codable, Identifiable, Equatable {
    package enum Kind: String, Codable {
        /// Taken by the user.
        case manual
        /// Taken by Camp right before a restore, so the restore can be undone.
        case automatic
    }

    package enum DatabaseCapture: String, Codable {
        /// The project has no database, or MariaDB is off for it.
        case notIncluded
        /// A logical dump of the project's own databases (not the `mysql`
        /// system database, so Camp's root password is never rolled back).
        case dump
        /// A copy of the stopped server's data folder, accounts included.
        case dataFolder
    }

    package static let manifestName = "snapshot.json"
    package static let filesArchiveName = "files.tar.gz"
    package static let dumpName = "database.sql.gz"
    package static let dataFolderArchiveName = "mysql.tar.gz"

    package var id: String
    package var projectId: String
    package var label: String
    package var createdAt: Date
    package var kind: Kind
    package var database: DatabaseCapture
    /// The databases in the dump (`database == .dump` only).
    package var databases: [String]
    package var sizeBytes: Int64

    package init(
        id: String,
        projectId: String,
        label: String = "",
        createdAt: Date = Date(),
        kind: Kind = .manual,
        database: DatabaseCapture = .notIncluded,
        databases: [String] = [],
        sizeBytes: Int64 = 0
    ) {
        self.id = id
        self.projectId = projectId
        self.label = label
        self.createdAt = createdAt
        self.kind = kind
        self.database = database
        self.databases = databases
        self.sizeBytes = sizeBytes
    }

    package var formattedDate: String {
        createdAt.formatted(date: .abbreviated, time: .shortened)
    }

    /// The label, or the date when the snapshot has none.
    package var title: String {
        label.isEmpty ? formattedDate : label
    }

    package var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    package var contentSummary: String {
        switch database {
        case .notIncluded:
            return "Files only"
        case .dataFolder:
            return "Files + database"
        case .dump:
            switch databases.count {
            case 0: return "Files + database (empty)"
            case 1: return "Files + 1 database"
            default: return "Files + \(databases.count) databases"
            }
        }
    }
}

/// Reads and writes the snapshot folders under one root.
package struct SnapshotStore {
    package let root: URL
    private var fileManager: FileManager { .default }

    package init(root: URL = StackLayout.snapshotsRoot) {
        self.root = root
    }

    package func folder(forProject projectId: String) -> URL {
        root.appendingPathComponent(projectId, isDirectory: true)
    }

    package func folder(for snapshot: ProjectSnapshot) -> URL {
        folder(forProject: snapshot.projectId).appendingPathComponent(snapshot.id, isDirectory: true)
    }

    /// The project's finished snapshots, newest first.
    package func list(projectId: String) -> [ProjectSnapshot] {
        let projectFolder = folder(forProject: projectId)
        guard let items = try? fileManager.contentsOfDirectory(atPath: projectFolder.path) else { return [] }
        let decoder = Self.decoder
        var snapshots: [ProjectSnapshot] = []
        for item in items where !item.hasPrefix(".") {
            let manifest = projectFolder.appendingPathComponent(item).appendingPathComponent(ProjectSnapshot.manifestName)
            guard let data = try? Data(contentsOf: manifest),
                  var snapshot = try? decoder.decode(ProjectSnapshot.self, from: data) else { continue }
            // The folder name is what restore and delete act on.
            snapshot.id = item
            snapshot.projectId = projectId
            snapshots.append(snapshot)
        }
        return snapshots.sorted {
            $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id > $1.id
        }
    }

    /// Finds a snapshot by id (case-insensitive), or by "latest".
    package func find(_ id: String, projectId: String) throws -> ProjectSnapshot {
        let snapshots = list(projectId: projectId)
        let wanted = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if wanted.lowercased() == "latest", let newest = snapshots.first {
            return newest
        }
        guard let match = snapshots.first(where: { $0.id.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw StackError.message("Snapshot '\(wanted)' not found for project '\(projectId)'.")
        }
        return match
    }

    /// A folder name for a snapshot taken at `date`: its local time, with a
    /// counter added if another snapshot already uses that second.
    package func newId(at date: Date, projectId: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = formatter.string(from: date)
        let projectFolder = folder(forProject: projectId)
        var candidate = base
        var counter = 2
        while fileManager.fileExists(atPath: projectFolder.appendingPathComponent(candidate).path)
            || fileManager.fileExists(atPath: projectFolder.appendingPathComponent(".partial-\(candidate)").path) {
            candidate = "\(base)-\(counter)"
            counter += 1
        }
        return candidate
    }

    /// A hidden folder to build a snapshot in before `commit` makes it visible.
    package func makePartialFolder(id: String, projectId: String) throws -> URL {
        let url = folder(forProject: projectId).appendingPathComponent(".partial-\(id)", isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Writes the manifest into `partial` and moves it into place.
    @discardableResult
    package func commit(_ snapshot: ProjectSnapshot, from partial: URL) throws -> ProjectSnapshot {
        var finished = snapshot
        finished.sizeBytes = Self.size(of: partial)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(finished).write(to: partial.appendingPathComponent(ProjectSnapshot.manifestName), options: .atomic)
        try fileManager.moveItem(at: partial, to: folder(for: finished))
        return finished
    }

    package func delete(_ snapshot: ProjectSnapshot) throws {
        let url = folder(for: snapshot)
        guard fileManager.fileExists(atPath: url.path) else {
            throw StackError.message("Snapshot '\(snapshot.id)' no longer exists.")
        }
        try fileManager.removeItem(at: url)
    }

    /// Removes every snapshot of a project, for when the project is deleted.
    package func deleteAll(projectId: String, moveToTrash: Bool) throws {
        let url = folder(forProject: projectId)
        guard fileManager.fileExists(atPath: url.path) else { return }
        if moveToTrash {
            try fileManager.trashItem(at: url, resultingItemURL: nil)
        } else {
            try fileManager.removeItem(at: url)
        }
    }

    /// Leftovers of snapshots that failed midway.
    package func removePartialFolders(projectId: String) {
        let projectFolder = folder(forProject: projectId)
        guard let items = try? fileManager.contentsOfDirectory(atPath: projectFolder.path) else { return }
        for item in items where item.hasPrefix(".partial-") {
            try? fileManager.removeItem(at: projectFolder.appendingPathComponent(item))
        }
    }

    package static func size(of folder: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Packs a folder into a .tar.gz and puts it back.
package enum SnapshotArchive {
    /// Big sites take a while to pack; do not let Shell.run's default stop them.
    package static let timeout: TimeInterval = 3600
    private static let tar = "/usr/bin/tar"

    /// Packs the contents of `directory` (not the folder itself) into `archive`.
    package static func pack(_ directory: URL, into archive: URL) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw StackError.message("\(directory.path) does not exist.")
        }
        let result = Shell.run(
            executable: tar,
            arguments: ["-czf", archive.path, "-C", directory.path, "."],
            timeout: timeout
        )
        if result.status != 0 {
            try? FileManager.default.removeItem(at: archive)
            throw StackError.command("tar (packing \(directory.lastPathComponent))", result.combined)
        }
    }

    /// Replaces `directory` with the contents of `archive`. The archive is
    /// unpacked next to the folder first, so if that fails the folder is left
    /// exactly as it was.
    package static func unpack(_ archive: URL, replacing directory: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: archive.path) else {
            throw StackError.message("\(archive.path) is missing.")
        }
        let parent = directory.deletingLastPathComponent()
        let token = UUID().uuidString.prefix(8)
        let staging = parent.appendingPathComponent(".camp-restore-\(directory.lastPathComponent)-\(token)", isDirectory: true)
        let old = parent.appendingPathComponent(".camp-replaced-\(directory.lastPathComponent)-\(token)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }

        let result = Shell.run(
            executable: tar,
            arguments: ["-xzpf", archive.path, "-C", staging.path],
            timeout: timeout
        )
        if result.status != 0 {
            throw StackError.command("tar (unpacking \(archive.lastPathComponent))", result.combined)
        }

        let hadDirectory = manager.fileExists(atPath: directory.path)
        if hadDirectory {
            try manager.moveItem(at: directory, to: old)
        }
        do {
            try manager.moveItem(at: staging, to: directory)
        } catch {
            if hadDirectory {
                try? manager.moveItem(at: old, to: directory)
            }
            throw error
        }
        if hadDirectory {
            try? manager.removeItem(at: old)
        }
    }
}

/// What a restore does with the database, decided before anything changes.
package enum SnapshotRestorePlan: Equatable {
    /// The snapshot has no database; the project's database is left alone.
    case filesOnly
    /// Load the dump into the project's MariaDB, starting it first if needed.
    case loadDump(startServer: Bool)
    /// Swap in the saved data folder, stopping the running server around it.
    case replaceDataFolder(restartServer: Bool)
}

package enum SnapshotPolicy {
    /// How to save the database of a project right now. A running server is
    /// dumped with `--single-transaction`, so the site keeps working; a
    /// stopped one is copied as files, which is consistent because nothing
    /// is writing to them.
    package static func capture(
        hasMariaDB: Bool,
        databaseInitialized: Bool,
        isActive: Bool,
        serverRunning: Bool
    ) -> ProjectSnapshot.DatabaseCapture {
        guard hasMariaDB && databaseInitialized else { return .notIncluded }
        return isActive && serverRunning ? .dump : .dataFolder
    }

    package static func restorePlan(
        for snapshot: ProjectSnapshot,
        projectName: String,
        hasMariaDB: Bool,
        isActive: Bool,
        serverRunning: Bool
    ) throws -> SnapshotRestorePlan {
        switch snapshot.database {
        case .notIncluded:
            return .filesOnly
        case .dump, .dataFolder:
            guard hasMariaDB else {
                throw StackError.message(
                    "This snapshot includes a database, but MariaDB is turned off for “\(projectName)”. "
                        + "Turn it on in Project Settings, then restore again."
                )
            }
        }
        if snapshot.database == .dump {
            guard isActive else {
                throw StackError.message(
                    "Switch to “\(projectName)” first. Its snapshot database is loaded into the running MariaDB, "
                        + "which only runs for the active project."
                )
            }
            return .loadDump(startServer: !serverRunning)
        }
        return .replaceDataFolder(restartServer: isActive && serverRunning)
    }
}

/// Takes, restores and deletes project snapshots.
package struct SnapshotManager {
    package let settings: CampSettings
    package let controller: ServiceController
    package let store: SnapshotStore

    package init(settings: CampSettings, controller: ServiceController = ServiceController(), store: SnapshotStore = SnapshotStore()) {
        self.settings = settings
        self.controller = controller
        self.store = store
    }

    package func list(for project: CampProject) -> [ProjectSnapshot] {
        store.list(projectId: project.id)
    }

    private func isActive(_ project: CampProject) -> Bool {
        let manager = ProjectManager.shared
        return manager.getActiveProject(in: manager.load())?.id == project.id
    }

    private var serverRunning: Bool {
        controller.status(.mariadb, settings: settings) == .running
    }

    /// Saves the project's web files and database as a new snapshot.
    @discardableResult
    package func create(
        for project: CampProject,
        label: String = "",
        kind: ProjectSnapshot.Kind = .manual
    ) throws -> ProjectSnapshot {
        let now = Date()
        store.removePartialFolders(projectId: project.id)
        let id = store.newId(at: now, projectId: project.id)
        let partial = try store.makePartialFolder(id: id, projectId: project.id)
        do {
            let capture = SnapshotPolicy.capture(
                hasMariaDB: project.features.mariadb,
                databaseInitialized: project.isMariaDBInitialized,
                isActive: isActive(project),
                serverRunning: serverRunning
            )
            var snapshot = ProjectSnapshot(
                id: id,
                projectId: project.id,
                label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: now,
                kind: kind,
                database: capture
            )
            // Database first: it is the part most likely to change while
            // the files are being packed.
            switch capture {
            case .notIncluded:
                break
            case .dump:
                let database = SnapshotDatabase()
                snapshot.databases = try database.userDatabases()
                if !snapshot.databases.isEmpty {
                    try database.dump(snapshot.databases, to: partial.appendingPathComponent(ProjectSnapshot.dumpName))
                }
            case .dataFolder:
                try SnapshotArchive.pack(project.mysqlDataUrl, into: partial.appendingPathComponent(ProjectSnapshot.dataFolderArchiveName))
            }
            try SnapshotArchive.pack(project.htdocsUrl, into: partial.appendingPathComponent(ProjectSnapshot.filesArchiveName))
            return try store.commit(snapshot, from: partial)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    /// Rolls the project back to `snapshot`. Camp first takes an automatic
    /// snapshot of the current state, which is returned, so the restore can
    /// itself be undone.
    @discardableResult
    package func restore(_ snapshot: ProjectSnapshot, to project: CampProject) throws -> ProjectSnapshot {
        guard snapshot.projectId == project.id else {
            throw StackError.message("Snapshot '\(snapshot.id)' belongs to another project.")
        }
        let folder = store.folder(for: snapshot)
        let filesArchive = folder.appendingPathComponent(ProjectSnapshot.filesArchiveName)
        let dump = folder.appendingPathComponent(ProjectSnapshot.dumpName)
        let dataArchive = folder.appendingPathComponent(ProjectSnapshot.dataFolderArchiveName)

        // Check everything before changing anything.
        let plan = try SnapshotPolicy.restorePlan(
            for: snapshot,
            projectName: project.name,
            hasMariaDB: project.features.mariadb,
            isActive: isActive(project),
            serverRunning: serverRunning
        )
        var required = [filesArchive]
        if snapshot.database == .dump && !snapshot.databases.isEmpty { required.append(dump) }
        if snapshot.database == .dataFolder { required.append(dataArchive) }
        for url in required where !FileManager.default.fileExists(atPath: url.path) {
            throw StackError.message("Snapshot '\(snapshot.id)' is incomplete: \(url.lastPathComponent) is missing.")
        }

        let safety = try create(for: project, label: "Before restoring \(snapshot.title)", kind: .automatic)

        do {
            try SnapshotArchive.unpack(filesArchive, replacing: project.htdocsUrl)
            switch plan {
            case .filesOnly:
                break
            case .loadDump(let startServer):
                if startServer {
                    try startDatabase()
                }
                let database = SnapshotDatabase()
                let keep = Set(snapshot.databases)
                try database.drop(try database.userDatabases().filter { !keep.contains($0) })
                if !snapshot.databases.isEmpty {
                    try database.load(dump)
                }
            case .replaceDataFolder(let restartServer):
                if restartServer {
                    controller.stop(.mariadb, settings: settings)
                }
                var unpackError: Error?
                do {
                    try SnapshotArchive.unpack(dataArchive, replacing: project.mysqlDataUrl)
                } catch {
                    unpackError = error
                }
                // Bring the server back even if the swap failed, so the
                // project keeps its old database rather than none.
                if restartServer {
                    try startDatabase()
                }
                if let unpackError { throw unpackError }
            }
        } catch {
            throw StackError.message(
                "Camp could not finish restoring snapshot '\(snapshot.id)': \(error.localizedDescription)\n"
                    + "The project as it was before the restore is saved as snapshot '\(safety.id)'."
            )
        }
        return safety
    }

    package func delete(_ snapshot: ProjectSnapshot) throws {
        try store.delete(snapshot)
    }

    private func startDatabase() throws {
        let validated = try settings.validated()
        try controller.start(.mariadb, settings: validated)
        try StackBootstrap().waitForDatabase(port: validated.mariadbPort)
        _ = try StackBootstrap().ensureDatabasePassword(port: validated.mariadbPort, settings: validated)
    }
}

/// Talks to the active project's MariaDB over its socket as root.
package struct SnapshotDatabase {
    package static let systemDatabases: Set<String> = ["information_schema", "performance_schema", "mysql", "sys"]
    private let timeout = SnapshotArchive.timeout

    package init() {}

    package static func userDatabases(in showDatabasesOutput: String) -> [String] {
        showDatabasesOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !systemDatabases.contains($0.lowercased()) }
            .sorted()
    }

    package static func quoted(_ identifier: String) -> String {
        "`" + identifier.replacingOccurrences(of: "`", with: "``") + "`"
    }

    package func userDatabases() throws -> [String] {
        let result = try withDefaultsFile { defaults in
            Shell.run(executable: try client(), arguments: [
                "--defaults-file=\(defaults.path)", "-N", "-B", "-e", "SHOW DATABASES",
            ])
        }
        guard result.status == 0 else { throw StackError.command("mariadb (listing databases)", result.combined) }
        return Self.userDatabases(in: result.stdout)
    }

    /// Dumps `databases` into a gzip file at `archive` (which must end in .gz).
    package func dump(_ databases: [String], to archive: URL) throws {
        guard let tool = StackLayout.binary(["bin/mariadb-dump", "bin/mysqldump"]) else {
            throw StackError.message("mariadb-dump is not in the Camp prefix.")
        }
        let plain = archive.deletingPathExtension()
        let result = try withDefaultsFile { defaults in
            Shell.run(
                executable: tool.path,
                arguments: [
                    "--defaults-file=\(defaults.path)",
                    "--single-transaction",
                    "--routines", "--events", "--triggers",
                    "--hex-blob",
                    "--add-drop-database",
                    "--result-file=\(plain.path)",
                    "--databases",
                ] + databases,
                timeout: timeout
            )
        }
        guard result.status == 0 else {
            try? FileManager.default.removeItem(at: plain)
            throw StackError.command("mariadb-dump", result.combined)
        }
        let gzip = Shell.run(executable: "/usr/bin/gzip", arguments: ["-n", "-f", plain.path], timeout: timeout)
        guard gzip.status == 0 else {
            try? FileManager.default.removeItem(at: plain)
            throw StackError.command("gzip", gzip.combined)
        }
    }

    /// Streams a gzip'd dump into the server.
    package func load(_ archive: URL) throws {
        let client = try client()
        let result = try withDefaultsFile { defaults in
            Shell.run(
                executable: "/bin/bash",
                arguments: [
                    "-c", #"set -o pipefail; /usr/bin/gzip -dc "$1" | "$2" --defaults-file="$3""#,
                    "camp-restore", archive.path, client, defaults.path,
                ],
                timeout: timeout
            )
        }
        guard result.status == 0 else { throw StackError.command("mariadb (loading snapshot)", result.combined) }
    }

    package func drop(_ databases: [String]) throws {
        guard !databases.isEmpty else { return }
        let sql = databases.map { "DROP DATABASE IF EXISTS \(Self.quoted($0));" }.joined(separator: " ")
        let result = try withDefaultsFile { defaults in
            Shell.run(executable: try client(), arguments: ["--defaults-file=\(defaults.path)", "-e", sql])
        }
        guard result.status == 0 else { throw StackError.command("mariadb (dropping databases)", result.combined) }
    }

    private func client() throws -> String {
        guard let client = StackLayout.binary(["bin/mariadb", "bin/mysql"]) else {
            throw StackError.message("The mariadb client is not in the Camp prefix.")
        }
        return client.path
    }

    /// A client options file with the root password, readable only by this
    /// user, so the password never appears in a process list.
    private func withDefaultsFile<T>(_ body: (URL) throws -> T) throws -> T {
        let manager = FileManager.default
        try manager.createDirectory(at: StackLayout.tmp, withIntermediateDirectories: true)
        let url = StackLayout.tmp.appendingPathComponent("snapshot-\(UUID().uuidString).cnf")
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
