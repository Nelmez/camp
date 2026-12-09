import Foundation
import Testing
@testable import CampCore

@Suite struct DumpStatementTests {
    @Test func recognisesDumpDatabaseStatements() {
        #expect(DumpStatement.classify("CREATE DATABASE IF NOT EXISTS `shop` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;") == .createDatabase("shop"))
        #expect(DumpStatement.classify("CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;") == .createDatabase("shop"))
        #expect(DumpStatement.classify("create database school;") == .createDatabase("school"))
        #expect(DumpStatement.classify("CREATE SCHEMA `a``b`;") == .createDatabase("a`b"))
        #expect(DumpStatement.classify("/*!40000 DROP DATABASE IF EXISTS `shop`*/;") == .dropDatabase("shop"))
        #expect(DumpStatement.classify("DROP DATABASE shop;") == .dropDatabase("shop"))
        #expect(DumpStatement.classify("USE `shop`;") == .use("shop"))
        #expect(DumpStatement.classify("  use shop;\r") == .use("shop"))
        #expect(DumpStatement.classify("\u{FEFF}USE `sklep`;") == .use("sklep"))
    }

    @Test func leavesOtherLinesAlone() {
        #expect(DumpStatement.classify("CREATE TABLE `users` (") == nil)
        #expect(DumpStatement.classify("USER `x`;") == nil)
        #expect(DumpStatement.classify("USERS") == nil)
        #expect(DumpStatement.classify("INSERT INTO `t` VALUES ('USE `x`;');") == nil)
        #expect(DumpStatement.classify("-- USE `shop`;") == nil)
        #expect(DumpStatement.classify("DROP TABLE IF EXISTS `users`;") == nil)
        #expect(DumpStatement.classify("  `use` int(11) NOT NULL,") == nil)
        #expect(DumpStatement.classify("") == nil)
    }
}

@Suite struct DumpStatementFilterTests {
    static let mysqldump = """
        -- MariaDB dump 10.19
        /*!40101 SET NAMES utf8mb4 */;
        /*!40000 DROP DATABASE IF EXISTS `shop`*/;
        CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;
        USE `shop`;
        CREATE TABLE `products` (
          `id` int(11) NOT NULL,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
        INSERT INTO `products` VALUES (1),(2);

        """

    static func run(_ text: String, strip: Bool, chunkSize: Int = 1 << 20) throws -> (String, [String]) {
        var filter = DumpStatementFilter(stripDatabaseStatements: strip)
        let data = Data(text.utf8)
        var output = Data()
        var index = 0
        while index < data.count {
            let end = min(index + chunkSize, data.count)
            output.append(try filter.process(data.subdata(in: index..<end)))
            index = end
        }
        output.append(try filter.finish())
        return (String(decoding: output, as: UTF8.self), filter.databases)
    }

    @Test func blanksDatabaseLinesAndKeepsLineNumbers() throws {
        let (output, databases) = try Self.run(Self.mysqldump, strip: true)
        let inLines = Self.mysqldump.components(separatedBy: "\n")
        let outLines = output.components(separatedBy: "\n")
        #expect(outLines.count == inLines.count)
        #expect(outLines[2] == "")
        #expect(outLines[3] == "")
        #expect(outLines[4] == "")
        #expect(outLines[5] == inLines[5])
        #expect(outLines[9] == "INSERT INTO `products` VALUES (1),(2);")
        #expect(!output.contains("DATABASE"))
        #expect(!output.contains("USE `shop`"))
        #expect(databases == ["shop"])
    }

    @Test func passesEverythingThroughWhenNotStripping() throws {
        let (output, databases) = try Self.run(Self.mysqldump, strip: false)
        #expect(output == Self.mysqldump)
        #expect(databases == ["shop"])
    }

    @Test func sameResultWhateverTheChunkSize() throws {
        let (whole, _) = try Self.run(Self.mysqldump, strip: true)
        for size in [1, 2, 3, 7, 64] {
            let (chunked, _) = try Self.run(Self.mysqldump, strip: true, chunkSize: size)
            #expect(chunked == whole, "chunk size \(size)")
        }
    }

    @Test func removesByteOrderMarkAndHandlesCRLF() throws {
        let text = "\u{FEFF}CREATE DATABASE IF NOT EXISTS `sklep`;\r\nUSE `sklep`;\r\nCREATE TABLE t (id int);\r\n"
        let (output, databases) = try Self.run(text, strip: true)
        #expect(output == "\n\nCREATE TABLE t (id int);\r\n")
        #expect(databases == ["sklep"])
        let (kept, _) = try Self.run(text, strip: false)
        #expect(kept == "CREATE DATABASE IF NOT EXISTS `sklep`;\r\nUSE `sklep`;\r\nCREATE TABLE t (id int);\r\n")
    }

    @Test func dropsMultiLineDatabaseStatements() throws {
        let text = "CREATE DATABASE `shop`\n  DEFAULT CHARACTER SET utf8mb4;\nCREATE TABLE t (id int);\n"
        let (output, _) = try Self.run(text, strip: true)
        #expect(output == "\n\nCREATE TABLE t (id int);\n")
    }

    @Test func keepsLastLineWithoutNewline() throws {
        let (output, _) = try Self.run("USE `a`;\nSELECT 1;", strip: true)
        #expect(output == "\nSELECT 1;")
    }

    @Test func streamsLongLinesUntouched() throws {
        let values = (0..<5000).map { "(\($0),'USE `x`; CREATE DATABASE y;')" }.joined(separator: ",")
        let line = "INSERT INTO `t` VALUES \(values);"
        #expect(line.utf8.count > DumpStatementFilter.classifyLimit)
        let text = "USE `a`;\n\(line)\nUSE `a`;\n"
        for size in [100, 4096, 1 << 20] {
            let (output, _) = try Self.run(text, strip: true, chunkSize: size)
            #expect(output == "\n\(line)\n\n")
        }
    }

    @Test func refusesToMergeSeveralDatabasesIntoOne() throws {
        let text = "CREATE DATABASE `a`;\nUSE `a`;\nCREATE TABLE t (id int);\nCREATE DATABASE `b`;\nUSE `b`;\n"
        #expect(throws: DumpFilterError.multipleDatabases(["a", "b"])) {
            _ = try Self.run(text, strip: true)
        }
        let (_, databases) = try Self.run(text, strip: false)
        #expect(databases == ["a", "b"])
    }

    @Test func sameDatabaseInAnyCaseIsOneDatabase() throws {
        let (_, databases) = try Self.run("CREATE DATABASE `Shop`;\nUSE `shop`;\n", strip: true)
        #expect(databases == ["Shop"])
    }
}

@Suite struct DumpFileTests {
    @Test func detectsFormatFromContent() {
        #expect(DumpFormat.detect(head: Data([0x1F, 0x8B, 0x08, 0x00])) == .gzip)
        #expect(DumpFormat.detect(head: Data([0x50, 0x4B, 0x03, 0x04, 0x14])) == .zip)
        #expect(DumpFormat.detect(head: Data("-- dump\nSELECT 1;".utf8)) == .plain)
        #expect(DumpFormat.detect(head: Data("BZh91AY&SY".utf8)) == .unsupported)
        #expect(DumpFormat.detect(head: Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04])) == .unsupported)
    }

    @Test func readsZipListings() {
        let listing = """
        Archive:  homework.zip
          Length      Date    Time    Name
        ---------  ---------- -----   ----
                0  12-09-2026 16:03   homework/
             2048  12-09-2026 16:03   homework/sklep internetowy.sql
              120  12-09-2026 16:03   homework/readme.txt
              512  12-09-2026 16:03   __MACOSX/homework/._sklep internetowy.sql
              300  12-09-2026 16:04   data.SQL
        ---------                     -------
             2980                     5 files
        """
        #expect(ZipEntry.sqlEntries(inListing: listing) == [
            ZipEntry(name: "homework/sklep internetowy.sql", size: 2048),
            ZipEntry(name: "data.SQL", size: 300),
        ])
    }

    @Test func escapesUnzipWildcards() {
        #expect(ZipEntry.unzipPattern("db[1]*.sql") == #"db\[1\]\*.sql"#)
        #expect(ZipEntry.unzipPattern("plain.sql") == "plain.sql")
    }

    @Test func previewFindsDatabaseAndSuggestsName() {
        let preview = DumpPreview(head: Data(DumpStatementFilterTests.mysqldump.utf8), fileName: "anything.sql")
        #expect(preview.databases == ["shop"])
        #expect(preview.suggestedName == "shop")
        #expect(preview.looksLikeUTF8)

        let plain = DumpPreview(head: Data("CREATE TABLE t (id int);\n".utf8), fileName: "Zadanie 3 - Sklep.sql.gz")
        #expect(plain.databases.isEmpty)
        #expect(plain.suggestedName == "zadanie_3_sklep")

        var latin2 = Data("INSERT INTO t VALUES ('".utf8)
        latin2.append(0xB1) // "ą" in ISO-8859-2
        latin2.append(contentsOf: Array("');\n".utf8))
        #expect(!DumpPreview(head: latin2, fileName: "x.sql").looksLikeUTF8)
    }

    @Test func opensFilesAndRejectsOthers() throws {
        let folder = try TemporaryFolder()
        let sql = folder.url.appendingPathComponent("dump.sql")
        try Data("SELECT 1;\n".utf8).write(to: sql)
        let file = try DumpFile.open(sql)
        #expect(file.format == .plain)
        #expect(file.size == 10)

        let empty = folder.url.appendingPathComponent("empty.sql")
        try Data().write(to: empty)
        #expect(throws: (any Error).self) { try DumpFile.open(empty) }
        #expect(throws: (any Error).self) { try DumpFile.open(folder.url) }
        #expect(throws: (any Error).self) { try DumpFile.open(folder.url.appendingPathComponent("missing.sql")) }
    }
}

@Suite struct DatabaseNameTests {
    @Test func acceptsOrdinaryNames() throws {
        try DatabaseName.validate("shop")
        try DatabaseName.validate("sklep_internetowy")
        try DatabaseName.validate("Zadanie-3")
        try DatabaseName.validate(String(repeating: "a", count: 64))
    }

    @Test func rejectsBadNames() {
        for name in ["", " ", " shop", "shop ", "a/b", "a.b", "a\\b", "mysql", "INFORMATION_SCHEMA", String(repeating: "a", count: 65), "a\u{0}b"] {
            #expect(throws: (any Error).self, "\(name.debugDescription)") { try DatabaseName.validate(name) }
        }
    }

    @Test func suggestsNamesFromFiles() {
        #expect(DatabaseName.suggestion(fromFileName: "shop.sql") == "shop")
        #expect(DatabaseName.suggestion(fromFileName: "Sklep Internetowy (2).sql.gz") == "sklep_internetowy_2")
        #expect(DatabaseName.suggestion(fromFileName: "Baza_Ćwiczeń_ŁÓDŹ.zip") == "baza_cwiczen_lodz")
        #expect(DatabaseName.suggestion(fromFileName: "2024.sql") == "db_2024")
        #expect(DatabaseName.suggestion(fromFileName: "---.sql") == "imported")
        #expect(DatabaseName.suggestion(fromFileName: "/Users/me/Downloads/biblioteka.SQL") == "biblioteka")
    }
}

@Suite struct ImportFailureTests {
    @Test func readsMariaDBErrors() {
        let failure = ImportFailure(clientOutput: "ERROR 1050 (42S01) at line 22: Table 'users' already exists\n")
        #expect(failure.code == 1050)
        #expect(failure.line == 22)
        #expect(failure.message == "Table 'users' already exists")
        #expect(failure.hint != nil)
        #expect(failure.description.hasPrefix("Import stopped at line 22 of the file: Table 'users' already exists"))
    }

    @Test func readsErrorsWithoutLineNumbers() {
        let failure = ImportFailure(clientOutput: "mariadb: [Warning] something\nERROR 2002 (HY000): Can't connect to local server through socket '/tmp/x.sock' (2)\n")
        #expect(failure.code == 2002)
        #expect(failure.line == nil)
        #expect(failure.description.hasPrefix("Import failed: Can't connect"))
    }

    @Test func keepsUnknownOutput() {
        #expect(ImportFailure(clientOutput: "Killed: 9").message == "Killed: 9")
        #expect(ImportFailure(clientOutput: "").message.isEmpty == false)
    }
}

/// Runs the real streaming pipeline, with a shell script as the client.
@Suite struct DatabaseTransferJobTests {
    static func catInto(_ output: URL) -> DatabaseTransferJob.Command {
        .init(executable: "/bin/sh", arguments: ["-c", #"cat > "$1""#, "client", output.path])
    }

    @Test func streamsPlainFiles() throws {
        let folder = try TemporaryFolder()
        let input = folder.url.appendingPathComponent("dump.sql")
        try Data(DumpStatementFilterTests.mysqldump.utf8).write(to: input)
        let output = folder.url.appendingPathComponent("out.sql")
        var last: DatabaseTransferProgress?
        let result = try DatabaseTransferJob().stream(
            try DumpFile.open(input), entry: nil, stripDatabaseStatements: true, into: Self.catInto(output)
        ) { last = $0 }
        let (expected, _) = try DumpStatementFilterTests.run(DumpStatementFilterTests.mysqldump, strip: true)
        #expect(try String(contentsOf: output, encoding: .utf8) == expected)
        #expect(result.databases == ["shop"])
        #expect(last?.fraction == 1)
    }

    @Test func streamsGzipFiles() throws {
        let folder = try TemporaryFolder()
        let big = Self.bigDump()
        let input = folder.url.appendingPathComponent("dump.sql")
        try Data(big.utf8).write(to: input)
        #expect(Shell.run(executable: "/usr/bin/gzip", arguments: ["-f", input.path]).status == 0)
        let gz = folder.url.appendingPathComponent("dump.sql.gz")
        let file = try DumpFile.open(gz)
        #expect(file.format == .gzip)
        #expect(file.preview(entry: nil).databases == ["big"])
        let output = folder.url.appendingPathComponent("out.sql")
        let result = try DatabaseTransferJob().stream(
            file, entry: nil, stripDatabaseStatements: false, into: Self.catInto(output)
        ) { _ in }
        #expect(try String(contentsOf: output, encoding: .utf8) == big)
        #expect(result.bytesRead == Int64(big.utf8.count))
    }

    @Test func streamsSQLFromZipFiles() throws {
        let folder = try TemporaryFolder()
        let input = folder.url.appendingPathComponent("homework [v2].sql")
        try Data(DumpStatementFilterTests.mysqldump.utf8).write(to: input)
        let zip = folder.url.appendingPathComponent("homework.zip")
        let ditto = Shell.run(executable: "/usr/bin/ditto", arguments: ["-c", "-k", input.path, zip.path])
        #expect(ditto.status == 0, "\(ditto.combined)")
        let file = try DumpFile.open(zip)
        #expect(file.format == .zip)
        #expect(file.zipEntries.map(\.name) == ["homework [v2].sql"])
        let entry = try file.entry(named: nil)
        #expect(file.preview(entry: entry).suggestedName == "shop")
        let output = folder.url.appendingPathComponent("out.sql")
        try DatabaseTransferJob().stream(
            file, entry: entry, stripDatabaseStatements: false, into: Self.catInto(output)
        ) { _ in }
        #expect(try String(contentsOf: output, encoding: .utf8) == DumpStatementFilterTests.mysqldump)
    }

    @Test func reportsClientErrorsWithoutCrashing() throws {
        let folder = try TemporaryFolder()
        let input = folder.url.appendingPathComponent("dump.sql")
        try Data(Self.bigDump().utf8).write(to: input)
        // Reads a little, fails, and closes its input while Camp is still writing.
        let client = DatabaseTransferJob.Command(executable: "/bin/sh", arguments: [
            "-c", #"head -c 100 >/dev/null; echo "ERROR 1064 (42000) at line 3: You have an error in your SQL syntax" >&2; exit 1"#,
        ])
        #expect(throws: DatabaseTransferError.importFailed(ImportFailure(clientOutput: "ERROR 1064 (42000) at line 3: You have an error in your SQL syntax"))) {
            try DatabaseTransferJob().stream(try DumpFile.open(input), entry: nil, stripDatabaseStatements: false, into: client) { _ in }
        }
    }

    @Test func reportsDamagedArchives() throws {
        let folder = try TemporaryFolder()
        let input = folder.url.appendingPathComponent("dump.sql")
        try Data(Self.bigDump().utf8).write(to: input)
        #expect(Shell.run(executable: "/usr/bin/gzip", arguments: ["-f", input.path]).status == 0)
        let gz = folder.url.appendingPathComponent("dump.sql.gz")
        let whole = try Data(contentsOf: gz)
        try whole.prefix(whole.count / 2).write(to: gz)
        let output = folder.url.appendingPathComponent("out.sql")
        do {
            try DatabaseTransferJob().stream(try DumpFile.open(gz), entry: nil, stripDatabaseStatements: false, into: Self.catInto(output)) { _ in }
            Issue.record("A cut-off .gz file imported without an error.")
        } catch DatabaseTransferError.unreadableFile {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func cancelStopsAStuckClient() throws {
        let folder = try TemporaryFolder()
        let input = folder.url.appendingPathComponent("dump.sql")
        try Data(Self.bigDump().utf8).write(to: input)
        // Never reads, so Camp's writes block until cancel.
        let client = DatabaseTransferJob.Command(executable: "/bin/sh", arguments: ["-c", "exec sleep 60"])
        let job = DatabaseTransferJob()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { job.cancel() }
        let start = Date()
        #expect(throws: DatabaseTransferError.cancelled) {
            try job.stream(try DumpFile.open(input), entry: nil, stripDatabaseStatements: false, into: client) { _ in }
        }
        #expect(Date().timeIntervalSince(start) < 20)
    }

    /// About 6 MB of SQL: larger than the pipe buffers and the read chunk.
    static func bigDump() -> String {
        var text = "CREATE DATABASE IF NOT EXISTS `big`;\nUSE `big`;\nCREATE TABLE t (id int, name varchar(100));\n"
        let row = (0..<1000).map { "(\($0),'row \($0) zażółć gęślą jaźń')" }.joined(separator: ",")
        for _ in 0..<150 {
            text += "INSERT INTO t VALUES \(row);\n"
        }
        return text
    }
}

@Suite struct DatabaseExportTests {
    @Test func exportArgumentsMakeASelfContainedDump() {
        let arguments = DatabaseTransfer.exportArguments(
            defaults: URL(fileURLWithPath: "/tmp/c.cnf"),
            database: "shop",
            resultFile: URL(fileURLWithPath: "/tmp/out.sql")
        )
        #expect(arguments.first == "--defaults-file=/tmp/c.cnf")
        #expect(arguments.contains("--single-transaction"))
        #expect(arguments.contains("--default-character-set=utf8mb4"))
        #expect(arguments.suffix(2) == ["--databases", "shop"])
    }

    @Test func exportFileNames() {
        var components = DateComponents()
        components.year = 2026; components.month = 12; components.day = 9; components.hour = 16; components.minute = 3
        let date = Calendar.current.date(from: components)!
        #expect(DatabaseTransfer.exportFileName(database: "shop", date: date) == "shop-2026-12-09-1603.sql")
        #expect(DatabaseTransfer.exportFileName(database: "shop", date: date, compressed: true) == "shop-2026-12-09-1603.sql.gz")
    }
}

final class TemporaryFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("camp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
