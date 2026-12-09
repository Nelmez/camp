import Foundation
import Testing
@testable import CampCore

/// A fresh folder per test, removed afterwards.
private final class TempFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("camp-snapshot-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func write(_ text: String, to relative: String) throws {
        let file = url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOf: url.appendingPathComponent(relative), encoding: .utf8)
    }
}

@Suite struct SnapshotStoreTests {
    private func save(_ store: SnapshotStore, id: String, project: String, at date: Date, label: String = "") throws -> ProjectSnapshot {
        let partial = try store.makePartialFolder(id: id, projectId: project)
        try "data".write(to: partial.appendingPathComponent(ProjectSnapshot.filesArchiveName), atomically: true, encoding: .utf8)
        let snapshot = ProjectSnapshot(id: id, projectId: project, label: label, createdAt: date, database: .dump, databases: ["shop"])
        return try store.commit(snapshot, from: partial)
    }

    @Test func listIsEmptyWithoutFolder() throws {
        let temp = try TempFolder()
        #expect(SnapshotStore(root: temp.url).list(projectId: "blog").isEmpty)
    }

    @Test func commitListsNewestFirstAndSkipsUnfinished() throws {
        let temp = try TempFolder()
        let store = SnapshotStore(root: temp.url)
        let older = try save(store, id: "20261201-100000", project: "blog", at: Date(timeIntervalSince1970: 1_000))
        let newer = try save(store, id: "20261202-100000", project: "blog", at: Date(timeIntervalSince1970: 2_000), label: "Before update")
        _ = try store.makePartialFolder(id: "20261203-100000", projectId: "blog")
        try FileManager.default.createDirectory(
            at: store.folder(forProject: "blog").appendingPathComponent("not-a-snapshot"),
            withIntermediateDirectories: true
        )
        _ = try save(store, id: "20261204-100000", project: "shop", at: Date(timeIntervalSince1970: 3_000))

        let listed = store.list(projectId: "blog")
        #expect(listed.map(\.id) == [newer.id, older.id])
        #expect(listed.first?.label == "Before update")
        #expect(listed.first?.databases == ["shop"])
        #expect(listed.first?.createdAt == Date(timeIntervalSince1970: 2_000))
        #expect(older.sizeBytes == 4)
    }

    @Test func findMatchesIdIgnoringCaseAndLatest() throws {
        let temp = try TempFolder()
        let store = SnapshotStore(root: temp.url)
        _ = try save(store, id: "20261201-100000", project: "blog", at: Date(timeIntervalSince1970: 1_000))
        _ = try save(store, id: "20261202-100000-b", project: "blog", at: Date(timeIntervalSince1970: 2_000))
        #expect(try store.find("20261201-100000", projectId: "blog").id == "20261201-100000")
        #expect(try store.find("20261202-100000-B", projectId: "blog").id == "20261202-100000-b")
        #expect(try store.find("latest", projectId: "blog").id == "20261202-100000-b")
        #expect(throws: StackError.self) { try store.find("nope", projectId: "blog") }
        #expect(throws: StackError.self) { try store.find("../shop", projectId: "blog") }
    }

    @Test func newIdUsesLocalTimeAndAvoidsCollisions() throws {
        let temp = try TempFolder()
        let store = SnapshotStore(root: temp.url)
        var components = DateComponents()
        components.year = 2026; components.month = 12; components.day = 9
        components.hour = 16; components.minute = 5; components.second = 7
        let date = try #require(Calendar.current.date(from: components))
        #expect(store.newId(at: date, projectId: "blog") == "20261209-160507")
        _ = try save(store, id: "20261209-160507", project: "blog", at: date)
        #expect(store.newId(at: date, projectId: "blog") == "20261209-160507-2")
        _ = try store.makePartialFolder(id: "20261209-160507-2", projectId: "blog")
        #expect(store.newId(at: date, projectId: "blog") == "20261209-160507-3")
    }

    @Test func deleteRemovesFolder() throws {
        let temp = try TempFolder()
        let store = SnapshotStore(root: temp.url)
        let snapshot = try save(store, id: "20261201-100000", project: "blog", at: Date())
        try store.delete(snapshot)
        #expect(store.list(projectId: "blog").isEmpty)
        #expect(throws: StackError.self) { try store.delete(snapshot) }
    }

    @Test func removePartialFoldersKeepsFinishedSnapshots() throws {
        let temp = try TempFolder()
        let store = SnapshotStore(root: temp.url)
        _ = try save(store, id: "20261201-100000", project: "blog", at: Date())
        let partial = try store.makePartialFolder(id: "20261201-110000", projectId: "blog")
        store.removePartialFolders(projectId: "blog")
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(store.list(projectId: "blog").count == 1)
    }

    @Test func manifestRoundTrips() throws {
        let snapshot = ProjectSnapshot(
            id: "20261209-160507", projectId: "blog", label: "x",
            createdAt: Date(timeIntervalSince1970: 1_765_296_307),
            kind: .automatic, database: .dataFolder, sizeBytes: 42
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(ProjectSnapshot.self, from: encoder.encode(snapshot)) == snapshot)
    }

    @Test func summaries() {
        #expect(ProjectSnapshot(id: "a", projectId: "p").contentSummary == "Files only")
        #expect(ProjectSnapshot(id: "a", projectId: "p", database: .dataFolder).contentSummary == "Files + database")
        #expect(ProjectSnapshot(id: "a", projectId: "p", database: .dump).contentSummary == "Files + database (empty)")
        #expect(ProjectSnapshot(id: "a", projectId: "p", database: .dump, databases: ["a"]).contentSummary == "Files + 1 database")
        #expect(ProjectSnapshot(id: "a", projectId: "p", database: .dump, databases: ["a", "b"]).contentSummary == "Files + 2 databases")
        #expect(ProjectSnapshot(id: "a", projectId: "p", label: "Mine").title == "Mine")
        #expect(!ProjectSnapshot(id: "a", projectId: "p").title.isEmpty)
    }
}

@Suite struct SnapshotArchiveTests {
    @Test func packAndUnpackRestoresExactContents() throws {
        let temp = try TempFolder()
        try temp.write("<?php echo 1;", to: "project/htdocs/index.php")
        try temp.write("body {}", to: "project/htdocs/wp content/style.css")
        let htdocs = temp.url.appendingPathComponent("project/htdocs")
        let archive = temp.url.appendingPathComponent("files.tar.gz")
        try SnapshotArchive.pack(htdocs, into: archive)

        // Change, add and remove files after the snapshot.
        try temp.write("<?php echo 2;", to: "project/htdocs/index.php")
        try temp.write("new", to: "project/htdocs/added.txt")
        try FileManager.default.removeItem(at: htdocs.appendingPathComponent("wp content"))

        try SnapshotArchive.unpack(archive, replacing: htdocs)
        #expect(temp.read("project/htdocs/index.php") == "<?php echo 1;")
        #expect(temp.read("project/htdocs/wp content/style.css") == "body {}")
        #expect(temp.read("project/htdocs/added.txt") == nil)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: temp.url.appendingPathComponent("project").path)
        #expect(leftovers == ["htdocs"])
    }

    @Test func unpackRecreatesMissingFolder() throws {
        let temp = try TempFolder()
        try temp.write("hi", to: "src/a.txt")
        let archive = temp.url.appendingPathComponent("a.tar.gz")
        try SnapshotArchive.pack(temp.url.appendingPathComponent("src"), into: archive)
        try SnapshotArchive.unpack(archive, replacing: temp.url.appendingPathComponent("dst"))
        #expect(temp.read("dst/a.txt") == "hi")
    }

    @Test func badArchiveLeavesFolderUntouched() throws {
        let temp = try TempFolder()
        try temp.write("keep me", to: "project/htdocs/index.html")
        try temp.write("not a tarball", to: "broken.tar.gz")
        let htdocs = temp.url.appendingPathComponent("project/htdocs")
        #expect(throws: StackError.self) {
            try SnapshotArchive.unpack(temp.url.appendingPathComponent("broken.tar.gz"), replacing: htdocs)
        }
        #expect(temp.read("project/htdocs/index.html") == "keep me")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: temp.url.appendingPathComponent("project").path)
        #expect(leftovers == ["htdocs"])
    }

    @Test func packingMissingFolderFails() throws {
        let temp = try TempFolder()
        #expect(throws: StackError.self) {
            try SnapshotArchive.pack(temp.url.appendingPathComponent("missing"), into: temp.url.appendingPathComponent("x.tar.gz"))
        }
    }
}

@Suite struct SnapshotPolicyTests {
    @Test func captureDependsOnServerState() {
        #expect(SnapshotPolicy.capture(hasMariaDB: false, databaseInitialized: true, isActive: true, serverRunning: true) == .notIncluded)
        #expect(SnapshotPolicy.capture(hasMariaDB: true, databaseInitialized: false, isActive: true, serverRunning: true) == .notIncluded)
        #expect(SnapshotPolicy.capture(hasMariaDB: true, databaseInitialized: true, isActive: true, serverRunning: true) == .dump)
        #expect(SnapshotPolicy.capture(hasMariaDB: true, databaseInitialized: true, isActive: true, serverRunning: false) == .dataFolder)
        // Another project's server may be running; this project's files are idle.
        #expect(SnapshotPolicy.capture(hasMariaDB: true, databaseInitialized: true, isActive: false, serverRunning: true) == .dataFolder)
    }

    private func plan(_ database: ProjectSnapshot.DatabaseCapture, hasMariaDB: Bool = true, isActive: Bool, running: Bool) throws -> SnapshotRestorePlan {
        try SnapshotPolicy.restorePlan(
            for: ProjectSnapshot(id: "s", projectId: "p", database: database, databases: ["shop"]),
            projectName: "Shop",
            hasMariaDB: hasMariaDB,
            isActive: isActive,
            serverRunning: running
        )
    }

    @Test func restorePlans() throws {
        #expect(try plan(.notIncluded, hasMariaDB: false, isActive: false, running: false) == .filesOnly)
        #expect(try plan(.notIncluded, isActive: true, running: true) == .filesOnly)
        #expect(try plan(.dump, isActive: true, running: true) == .loadDump(startServer: false))
        #expect(try plan(.dump, isActive: true, running: false) == .loadDump(startServer: true))
        #expect(try plan(.dataFolder, isActive: true, running: true) == .replaceDataFolder(restartServer: true))
        #expect(try plan(.dataFolder, isActive: true, running: false) == .replaceDataFolder(restartServer: false))
        #expect(try plan(.dataFolder, isActive: false, running: true) == .replaceDataFolder(restartServer: false))
    }

    @Test func restoreRefusesWhatItCannotDo() {
        #expect(throws: StackError.self) { try plan(.dump, isActive: false, running: true) }
        #expect(throws: StackError.self) { try plan(.dump, hasMariaDB: false, isActive: true, running: true) }
        #expect(throws: StackError.self) { try plan(.dataFolder, hasMariaDB: false, isActive: true, running: false) }
    }
}

@Suite struct SnapshotDatabaseTests {
    @Test func userDatabasesSkipSystemSchemas() {
        let output = "information_schema\nmysql\nperformance_schema\nsys\nwordpress\nShop\n\n"
        #expect(SnapshotDatabase.userDatabases(in: output) == ["Shop", "wordpress"])
    }

    @Test func identifiersAreQuoted() {
        #expect(SnapshotDatabase.quoted("shop") == "`shop`")
        #expect(SnapshotDatabase.quoted("we`ird") == "`we``ird`")
    }
}
