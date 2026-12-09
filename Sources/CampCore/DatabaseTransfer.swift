import Darwin
import Foundation

/// Where an import puts the dump's tables.
package enum DatabaseImportTarget: Equatable {
    /// Everything goes into this database, whatever names the file uses: its
    /// CREATE DATABASE, DROP DATABASE and USE lines are skipped. The database
    /// is created (utf8mb4) when it does not exist.
    case database(String)
    /// Run the file as it is, so it creates and switches to the databases it
    /// names itself.
    case asInFile
}

package struct DatabaseImportOptions: Equatable {
    package var target: DatabaseImportTarget
    /// Drop the target database and create it again before importing.
    package var replaceExisting: Bool
    /// The .sql file to use from a .zip.
    package var zipEntry: String?

    package init(target: DatabaseImportTarget, replaceExisting: Bool = false, zipEntry: String? = nil) {
        self.target = target
        self.replaceExisting = replaceExisting
        self.zipEntry = zipEntry
    }
}

package struct DatabaseTransferProgress: Equatable, Sendable {
    package var done: Int64
    /// 0 when the total is unknown (exports).
    package var total: Int64

    package init(done: Int64, total: Int64) {
        self.done = done
        self.total = total
    }

    package var fraction: Double? {
        total > 0 ? min(1, Double(done) / Double(total)) : nil
    }

    package var summary: String {
        let doneText = ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
        guard total > 0 else { return doneText }
        let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "\(doneText) of \(totalText)"
    }
}

package struct DatabaseImportResult: Equatable {
    /// The databases that received data.
    package var databases: [String]
    package var duration: TimeInterval
}

/// A MariaDB error from an import, turned into something a person can act on.
package struct ImportFailure: Equatable {
    package var code: Int?
    package var line: Int?
    package var message: String

    /// Reads the first `ERROR 1064 (42000) at line 12: ...` in the client's output.
    package init(clientOutput: String) {
        let lines = clientOutput.split(whereSeparator: \.isNewline).map(String.init)
        let errorLine = lines.first { $0.hasPrefix("ERROR") } ?? lines.first { !$0.isEmpty } ?? ""
        let pattern = #"^ERROR (\d+)(?: \([0-9A-Z]{5}\))?(?: at line (\d+))?: (.*)$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: errorLine, range: NSRange(errorLine.startIndex..., in: errorLine)) {
            func group(_ index: Int) -> String? {
                Range(match.range(at: index), in: errorLine).map { String(errorLine[$0]) }
            }
            code = group(1).flatMap { Int($0) }
            line = group(2).flatMap { Int($0) }
            message = group(3) ?? errorLine
        } else {
            code = nil
            line = nil
            message = errorLine.isEmpty ? "The mariadb client stopped without saying why." : errorLine
        }
    }

    /// What usually causes this error in a school or project dump, and what to do.
    package var hint: String? {
        switch code {
        case 1046:
            return "The file does not say which database to use. Import it into a database you pick."
        case 1049:
            return "The file switches to a database that does not exist. Import it into a database you pick instead."
        case 1007:
            return "The file creates a database that already exists. Import it into that database with “Replace” turned on, or pick another name."
        case 1050:
            return "The database already has a table with this name. Turn on “Replace the database's contents”, or import into a new database."
        case 1062:
            return "Rows with the same key are already in the database. Turn on “Replace the database's contents”, or import into a new database."
        case 1064:
            return "MariaDB cannot read the SQL on this line. The file may come from another database system (PostgreSQL, SQL Server, SQLite) or be cut off."
        case 1153, 2006, 2013:
            return "One statement in the file is larger than MariaDB accepts (max_allowed_packet). Export the dump again with smaller INSERT statements."
        case 1273, 1115:
            return "The file uses a character set or collation this MariaDB does not know. Replace it in the file with utf8mb4 / utf8mb4_unicode_ci."
        case 1300, 1366:
            return "The file is probably not saved as UTF-8 (for example Windows-1250). Open it in a text editor, save it as UTF-8, and import again."
        case 1215, 1451, 1452, 1005:
            return "A foreign key check failed. Dumps usually turn checks off at the top (SET FOREIGN_KEY_CHECKS=0); this one may be incomplete or out of order."
        case 1045, 1044, 1698:
            return "Camp could not log in to MariaDB as root. Restart MariaDB from Camp and try again."
        case 2002:
            return "MariaDB is not running. Start it from Camp and try again."
        default:
            return nil
        }
    }

    package var description: String {
        var text = line.map { "Import stopped at line \($0) of the file: \(message)" } ?? "Import failed: \(message)"
        if let hint { text += "\n\(hint)" }
        return text
    }
}

package enum DatabaseTransferError: LocalizedError, Equatable {
    case cancelled
    case importFailed(ImportFailure)
    case unreadableFile(String)
    case exportFailed(String)

    package var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Cancelled."
        case .importFailed(let failure):
            return failure.description
        case .unreadableFile(let detail):
            return "Camp could not unpack the file. It may be damaged or incomplete.\n\(detail)"
        case .exportFailed(let detail):
            return "The export failed.\n\(detail)"
        }
    }
}

/// One import or export. Streams the dump between files and MariaDB without
/// loading it into memory and without PHP's upload limits; `cancel()` stops
/// it from any thread.
package final class DatabaseTransferJob: @unchecked Sendable {
    package struct Command: Equatable {
        package var executable: String
        package var arguments: [String]

        package init(executable: String, arguments: [String]) {
            self.executable = executable
            self.arguments = arguments
        }
    }

    package struct StreamResult: Equatable {
        /// Databases the dump named (CREATE DATABASE, DROP DATABASE, USE).
        package var databases: [String]
        package var bytesRead: Int64
    }

    private static let chunkSize = 1 << 20
    private let lock = NSLock()
    private var cancelled = false
    private var processes: [Process] = []

    package init() {}

    package var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    package func cancel() {
        lock.lock()
        cancelled = true
        let running = processes
        lock.unlock()
        for process in running where process.isRunning {
            process.terminate()
        }
    }

    private func launch(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw DatabaseTransferError.cancelled }
        try process.run()
        processes.append(process)
    }

    private func stop(_ process: Process?) {
        if let process, process.isRunning { process.terminate() }
    }

    /// Feeds the SQL in `file` to `client` on its standard input.
    ///
    /// `client` is normally the mariadb client; tests pass `/bin/sh`. With
    /// `stripDatabaseStatements`, lines that create, drop or switch databases
    /// are blanked so the client's default database receives everything.
    @discardableResult
    package func stream(
        _ file: DumpFile,
        entry: ZipEntry?,
        stripDatabaseStatements: Bool,
        into client: Command,
        progress: (DatabaseTransferProgress) -> Void
    ) throws -> StreamResult {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appendingPathComponent("camp-import-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: scratch) }
        let clientLog = scratch.appendingPathComponent("client.log")
        let sourceLog = scratch.appendingPathComponent("source.log")
        manager.createFile(atPath: clientLog.path, contents: nil)
        manager.createFile(atPath: sourceLog.path, contents: nil)

        // The client, reading SQL from a pipe.
        let clientInput = try RawPipe()
        defer { clientInput.closeBoth() }
        let clientProcess = Process()
        clientProcess.executableURL = URL(fileURLWithPath: client.executable)
        clientProcess.arguments = client.arguments
        clientProcess.standardInput = FileHandle(fileDescriptor: clientInput.readFD, closeOnDealloc: false)
        clientProcess.standardOutput = FileHandle.nullDevice
        let clientErrors = try FileHandle(forWritingTo: clientLog)
        defer { try? clientErrors.close() }
        clientProcess.standardError = clientErrors
        try launch(clientProcess)
        clientInput.closeRead()

        // Where the SQL text comes from.
        let total: Int64
        let counter = ByteCounter()
        var plainInput: FileHandle?
        var sourceProcess: Process?
        var sourceOutput: RawPipe?
        var feeder: Thread?
        var sourceName = ""
        do {
            switch file.format {
            case .plain:
                total = file.size
                plainInput = try FileHandle(forReadingFrom: file.url)
            case .gzip:
                total = file.size
                sourceName = "gzip"
                let input = try RawPipe()
                let output = try RawPipe()
                sourceOutput = output
                let process = Process()
                process.executableURL = URL(fileURLWithPath: DumpFile.gzip)
                process.arguments = ["-dc"]
                process.standardInput = FileHandle(fileDescriptor: input.readFD, closeOnDealloc: false)
                process.standardOutput = FileHandle(fileDescriptor: output.writeFD, closeOnDealloc: false)
                process.standardError = try FileHandle(forWritingTo: sourceLog)
                try launch(process)
                sourceProcess = process
                input.closeRead()
                output.closeWrite()
                // Feed the compressed file from another thread, counting
                // bytes for the progress bar.
                let reader = try FileHandle(forReadingFrom: file.url)
                let thread = Thread { [weak self] in
                    defer {
                        try? reader.close()
                        input.closeWrite()
                    }
                    while self?.isCancelled != true {
                        guard let chunk = try? reader.read(upToCount: Self.chunkSize), !chunk.isEmpty else { return }
                        guard input.writeAll(chunk) else { return }
                        counter.add(Int64(chunk.count))
                    }
                }
                feeder = thread
                thread.start()
            case .zip:
                guard let entry else { throw StackError.message("Choose which .sql file in \(file.fileName) to import.") }
                total = entry.size
                sourceName = "unzip"
                let output = try RawPipe()
                sourceOutput = output
                let process = Process()
                process.executableURL = URL(fileURLWithPath: DumpFile.unzip)
                process.arguments = ["-p", file.url.path, ZipEntry.unzipPattern(entry.name)]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle(fileDescriptor: output.writeFD, closeOnDealloc: false)
                process.standardError = try FileHandle(forWritingTo: sourceLog)
                try launch(process)
                sourceProcess = process
                output.closeWrite()
            case .unsupported:
                throw StackError.message("\(file.fileName) is not a SQL dump Camp can read.")
            }
        } catch {
            stop(clientProcess)
            stop(sourceProcess)
            clientInput.closeWrite()
            sourceOutput?.closeRead()
            clientProcess.waitUntilExit()
            sourceProcess?.waitUntilExit()
            throw error
        }

        // Pump: read, filter, write to the client.
        var filter = DumpStatementFilter(stripDatabaseStatements: stripDatabaseStatements)
        var filterError: Error?
        var clientGone = false
        var bytesRead: Int64 = 0
        var lastReport = Date.distantPast
        progress(DatabaseTransferProgress(done: 0, total: total))
        while !isCancelled {
            let chunk: Data
            if let plainInput {
                chunk = (try? plainInput.read(upToCount: Self.chunkSize)) ?? Data()
                counter.add(Int64(chunk.count))
            } else if let sourceOutput {
                chunk = sourceOutput.read(upTo: Self.chunkSize)
                if file.format == .zip { counter.add(Int64(chunk.count)) }
            } else {
                chunk = Data()
            }
            if chunk.isEmpty { break }
            bytesRead += Int64(chunk.count)
            let filtered: Data
            do {
                filtered = try filter.process(chunk)
            } catch {
                filterError = error
                break
            }
            if !clientInput.writeAll(filtered) {
                clientGone = true
                break
            }
            let now = Date()
            if now.timeIntervalSince(lastReport) >= 0.1 {
                lastReport = now
                progress(DatabaseTransferProgress(done: counter.value, total: total))
            }
        }
        if filterError == nil && !clientGone && !isCancelled {
            do {
                let tail = try filter.finish()
                if !clientInput.writeAll(tail) { clientGone = true }
            } catch {
                filterError = error
            }
        }
        try? plainInput?.close()
        clientInput.closeWrite()
        let stoppedEarly = filterError != nil || clientGone || isCancelled
        if stoppedEarly {
            stop(sourceProcess)
            if filterError != nil || isCancelled { stop(clientProcess) }
        }
        sourceOutput?.closeRead()
        clientProcess.waitUntilExit()
        sourceProcess?.waitUntilExit()
        while let feeder, !feeder.isFinished { Thread.sleep(forTimeInterval: 0.01) }

        if isCancelled { throw DatabaseTransferError.cancelled }
        if let filterError { throw filterError }
        if clientGone || clientProcess.terminationStatus != 0 {
            let output = (try? String(contentsOf: clientLog, encoding: .utf8)) ?? ""
            throw DatabaseTransferError.importFailed(ImportFailure(clientOutput: output))
        }
        if let sourceProcess, sourceProcess.terminationStatus != 0 {
            let output = (try? String(contentsOf: sourceLog, encoding: .utf8)) ?? ""
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DatabaseTransferError.unreadableFile(detail.isEmpty ? "\(sourceName) failed." : detail)
        }
        progress(DatabaseTransferProgress(done: total, total: total))
        return StreamResult(databases: filter.databases, bytesRead: bytesRead)
    }

    /// Runs `command`, which writes `output`, and reports the file's size as
    /// it grows. Used for exports, whose final size is unknown.
    package func run(_ command: Command, writing output: URL, progress: (DatabaseTransferProgress) -> Void) throws {
        let manager = FileManager.default
        let log = manager.temporaryDirectory.appendingPathComponent("camp-export-\(UUID().uuidString).log")
        manager.createFile(atPath: log.path, contents: nil)
        defer { try? manager.removeItem(at: log) }
        let errors = try FileHandle(forWritingTo: log)
        defer { try? errors.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try launch(process)
        while process.isRunning {
            let size = (try? manager.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? 0
            progress(DatabaseTransferProgress(done: size, total: 0))
            Thread.sleep(forTimeInterval: 0.2)
        }
        process.waitUntilExit()
        if isCancelled { throw DatabaseTransferError.cancelled }
        guard process.terminationStatus == 0 else {
            let text = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw DatabaseTransferError.exportFailed(text.isEmpty ? "\(URL(fileURLWithPath: command.executable).lastPathComponent) failed." : text)
        }
    }
}

/// A byte count shared between the feeder thread and the pump.
private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0

    func add(_ count: Int64) {
        lock.lock(); total += count; lock.unlock()
    }

    var value: Int64 {
        lock.lock(); defer { lock.unlock() }
        return total
    }
}

/// A pipe whose ends are close-on-exec, so no other process Camp starts can
/// inherit them and hold them open (which would keep the reader from seeing
/// end of file). Process dup2s the end a child should use onto 0/1/2, which
/// clears the flag on that copy only. Writes return false instead of raising
/// SIGPIPE when the reader has gone.
private final class RawPipe: @unchecked Sendable {
    let readFD: Int32
    let writeFD: Int32
    private let lock = NSLock()
    private var readOpen = true
    private var writeOpen = true

    init() throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            throw StackError.message("Camp could not create a pipe (\(String(cString: strerror(errno)))).")
        }
        readFD = fds[0]
        writeFD = fds[1]
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        if fcntl(writeFD, F_SETNOSIGPIPE, 1) != 0 {
            signal(SIGPIPE, SIG_IGN)
        }
    }

    deinit { closeBoth() }

    func closeRead() {
        lock.lock(); defer { lock.unlock() }
        if readOpen { close(readFD); readOpen = false }
    }

    func closeWrite() {
        lock.lock(); defer { lock.unlock() }
        if writeOpen { close(writeFD); writeOpen = false }
    }

    func closeBoth() {
        closeRead()
        closeWrite()
    }

    /// Writes everything, or returns false if the reader has gone.
    func writeAll(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { buffer -> Bool in
            guard var pointer = buffer.baseAddress else { return true }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(writeFD, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= written
                pointer += written
            }
            return true
        }
    }

    /// Reads what is available, up to `count` bytes; empty at end of file.
    func read(upTo count: Int) -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        while true {
            let got = Darwin.read(readFD, &buffer, count)
            if got < 0 {
                if errno == EINTR { continue }
                return Data()
            }
            return Data(buffer[0..<got])
        }
    }
}

/// Imports and exports databases of the active project's MariaDB.
package struct DatabaseTransfer {
    package let settings: CampSettings
    package let controller: ServiceController
    private let client = MariaDBClient()

    package init(settings: CampSettings, controller: ServiceController = ServiceController()) {
        self.settings = settings
        self.controller = controller
    }

    /// The active project, with its MariaDB started if it was not running.
    @discardableResult
    package func prepare() throws -> CampProject {
        let manager = ProjectManager.shared
        guard let project = manager.getActiveProject(in: manager.load()) else {
            throw StackError.message("There is no active project. Create or switch to a project first.")
        }
        guard project.features.mariadb else {
            throw StackError.message("MariaDB is turned off for “\(project.name)”. Turn it on in Project Settings first.")
        }
        if controller.status(.mariadb, settings: settings) != .running {
            let validated = try settings.validated()
            if !project.isMariaDBInitialized {
                try StackBootstrap().installDatabase(datadir: project.mysqlDataUrl)
            }
            try ConfigWriter().write(settings: validated, project: project)
            try controller.start(.mariadb, settings: validated)
            try StackBootstrap().waitForDatabase(port: validated.mariadbPort)
            _ = try StackBootstrap().ensureDatabasePassword(port: validated.mariadbPort, settings: validated)
        }
        return project
    }

    package func databases() throws -> [String] {
        try client.userDatabases()
    }

    /// Loads `file` into the active project's MariaDB.
    ///
    /// Importing into a database that did not exist creates it, and drops it
    /// again if the import fails, so a retry starts clean.
    package func importDump(
        _ file: DumpFile,
        options: DatabaseImportOptions,
        job: DatabaseTransferJob,
        progress: (DatabaseTransferProgress) -> Void
    ) throws -> DatabaseImportResult {
        let started = Date()
        let entry = try file.entry(named: options.zipEntry)
        let clientPath = try MariaDBClient.clientPath()
        var arguments = [
            "--default-character-set=utf8mb4",
            "--max-allowed-packet=1073741824",
        ]

        switch options.target {
        case .asInFile:
            let result = try client.withDefaultsFile { defaults in
                try job.stream(
                    file,
                    entry: entry,
                    stripDatabaseStatements: false,
                    into: .init(executable: clientPath, arguments: ["--defaults-file=\(defaults.path)"] + arguments),
                    progress: progress
                )
            }
            return DatabaseImportResult(databases: result.databases, duration: Date().timeIntervalSince(started))

        case .database(let name):
            try DatabaseName.validate(name)
            let quoted = MariaDBClient.quoted(name)
            let existing = try client.userDatabases()
            let exists = existing.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
            if exists && options.replaceExisting {
                try client.execute("DROP DATABASE \(quoted)")
            }
            let createdNew = !exists
            if !exists || options.replaceExisting {
                try client.execute("CREATE DATABASE \(quoted) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
            }
            arguments.append("--database=\(name)")
            do {
                _ = try client.withDefaultsFile { defaults in
                    try job.stream(
                        file,
                        entry: entry,
                        stripDatabaseStatements: true,
                        into: .init(executable: clientPath, arguments: ["--defaults-file=\(defaults.path)"] + arguments),
                        progress: progress
                    )
                }
            } catch {
                if createdNew {
                    try? client.execute("DROP DATABASE IF EXISTS \(quoted)")
                } else if case DatabaseTransferError.cancelled = error {
                    throw StackError.message("Import cancelled. “\(name)” may now hold only part of the file.")
                } else {
                    throw StackError.message(
                        error.localizedDescription + "\n“\(name)” may now hold only part of the file."
                    )
                }
                throw error
            }
            return DatabaseImportResult(databases: [name], duration: Date().timeIntervalSince(started))
        }
    }

    /// Dumps `database` to `destination`; a name ending in .gz is compressed.
    /// The file only appears at `destination` once the dump is complete.
    package func export(
        _ database: String,
        to destination: URL,
        job: DatabaseTransferJob,
        progress: (DatabaseTransferProgress) -> Void
    ) throws {
        let manager = FileManager.default
        let dumpPath = try MariaDBClient.dumpPath()
        let folder = destination.deletingLastPathComponent()
        let partial = folder.appendingPathComponent(".\(destination.lastPathComponent).camp-partial.sql")
        defer {
            try? manager.removeItem(at: partial)
            try? manager.removeItem(at: URL(fileURLWithPath: partial.path + ".gz"))
        }
        try client.withDefaultsFile { defaults in
            try job.run(
                .init(executable: dumpPath, arguments: Self.exportArguments(defaults: defaults, database: database, resultFile: partial)),
                writing: partial,
                progress: progress
            )
        }
        var finished = partial
        if destination.pathExtension.lowercased() == "gz" {
            let gzip = Shell.run(executable: DumpFile.gzip, arguments: ["-n", "-f", partial.path], timeout: 3600)
            guard gzip.status == 0 else { throw DatabaseTransferError.exportFailed(gzip.combined) }
            finished = URL(fileURLWithPath: partial.path + ".gz")
        }
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: finished)
        } else {
            try manager.moveItem(at: finished, to: destination)
        }
    }

    /// A dump that phpMyAdmin, Camp and a plain `mariadb < file` can all load:
    /// it creates and selects the database, then its tables, views, routines
    /// and triggers, in utf8mb4.
    package static func exportArguments(defaults: URL, database: String, resultFile: URL) -> [String] {
        [
            "--defaults-file=\(defaults.path)",
            "--default-character-set=utf8mb4",
            "--single-transaction",
            "--routines", "--events", "--triggers",
            "--hex-blob",
            "--result-file=\(resultFile.path)",
            "--databases", database,
        ]
    }

    /// A file name for an export made now: `shop-2026-12-09-1603.sql`.
    package static func exportFileName(database: String, date: Date = Date(), compressed: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "\(database)-\(formatter.string(from: date)).sql" + (compressed ? ".gz" : "")
    }
}
