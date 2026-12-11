import Foundation
import Testing
@testable import CampCore

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("camp-share-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct ShareSettingsTests {
    @Test func offByDefault() {
        #expect(!ShareSettings.standard.enabled)
        let defaults = UserDefaults(suiteName: "camp-share-tests-\(UUID().uuidString)")!
        #expect(!ShareSettings.load(from: defaults).enabled)
    }

    @Test func roundTripsAndToleratesMissingKeys() throws {
        let defaults = UserDefaults(suiteName: "camp-share-tests-\(UUID().uuidString)")!
        var settings = ShareSettings.standard
        settings.enabled = true
        settings.port = 9000
        settings.save(to: defaults)
        #expect(ShareSettings.load(from: defaults) == settings)

        let partial = try JSONDecoder().decode(ShareSettings.self, from: Data(#"{"port": 9100}"#.utf8))
        #expect(partial.port == 9100)
        #expect(!partial.enabled)
    }

    @Test func rejectsPortsCampAlreadyUses() {
        var settings = ShareSettings.standard
        settings.port = CampSettings.standard.apachePort
        #expect(throws: (any Error).self) { try settings.validated(against: .standard) }
        settings.port = 80
        #expect(throws: (any Error).self) { try settings.validated(against: .standard) }
        settings.port = 8765
        #expect(throws: Never.self) { try settings.validated(against: .standard) }
    }

    @Test func doesNotTouchCampSettings() {
        // Camp Share lives under its own key, so older settings still decode.
        #expect(ShareSettings.storageKey != CampSettings.storageKey)
    }
}

@Suite struct HTTPParsingTests {
    @Test func parsesRequestHead() throws {
        let raw = "PUT /drop/upload?name=My%20Photo%2B1.jpg HTTP/1.1\r\nHost: x\r\nContent-Length: 12\r\nCookie: a=b; camp_share=KEY\r\nX-Camp-Share: 1\r\n\r\nbody"
        let data = Data(raw.utf8)
        let end = try #require(HTTPRequestHead.headerEnd(in: data))
        let head = try #require(HTTPRequestHead.parse(data.prefix(end)))
        #expect(head.method == "PUT")
        #expect(head.path == "/drop/upload")
        #expect(head.query["name"] == "My Photo+1.jpg")
        #expect(head.contentLength == 12)
        #expect(head.cookie(named: "camp_share") == "KEY")
        #expect(head.headers["x-camp-share"] == "1")
        #expect(String(decoding: data.dropFirst(end), as: UTF8.self) == "body")
    }

    @Test func rejectsMalformedRequests() {
        #expect(HTTPRequestHead.parse(Data("GARBAGE\r\n\r\n".utf8)) == nil)
        #expect(HTTPRequestHead.parse(Data("GET nopath HTTP/1.1\r\n\r\n".utf8)) == nil)
        #expect(HTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nNoColon\r\n\r\n".utf8)) == nil)
        #expect(HTTPRequestHead.headerEnd(in: Data("GET / HTTP/1.1\r\n".utf8)) == nil)
    }

    @Test func flagsBadLengthsAndChunking() throws {
        let bad = try #require(HTTPRequestHead.parse(Data("PUT / HTTP/1.1\r\nContent-Length: -5\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)))
        #expect(bad.contentLength == -1)
        #expect(bad.isChunked)
    }

    @Test func decodesForms() {
        #expect(FormEncoding.decode("password=two+words%21&x=") == ["password": "two words!", "x": ""])
    }

    @Test func escapesHTML() {
        #expect(HTML.escape("<a href=\"x\">'&'</a>") == "&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;")
    }

    @Test func attachmentHeaderIsSafe() {
        let header = HTTPResponse.attachment(filename: "zdjęcie \"1\".jpg")
        #expect(header.hasPrefix("attachment; filename=\""))
        #expect(!header.contains("\r") && !header.contains("\n"))
        #expect(header.contains("filename*=UTF-8''"))
    }
}

@Suite struct ShareFileNameTests {
    @Test func stripsFoldersAndHiddenPrefixes() {
        #expect(ShareFileNames.sanitize("../../etc/passwd") == "passwd")
        #expect(ShareFileNames.sanitize("C:\\Users\\me\\photo.jpg") == "photo.jpg")
        #expect(ShareFileNames.sanitize(".bashrc") == "bashrc")
        #expect(ShareFileNames.sanitize("a\u{0}b\nc.txt") == "abc.txt")
        #expect(ShareFileNames.sanitize("..") == nil)
        #expect(ShareFileNames.sanitize("   ") == nil)
        #expect(ShareFileNames.sanitize(String(repeating: "x", count: 500))!.utf8.count <= 200)
    }

    @Test func picksUniqueNames() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ShareFileNames.uniqueURL(for: "a.txt", in: folder).lastPathComponent == "a.txt")
        FileManager.default.createFile(atPath: folder.appendingPathComponent("a.txt").path, contents: Data())
        #expect(ShareFileNames.uniqueURL(for: "a.txt", in: folder).lastPathComponent == "a 2.txt")
        FileManager.default.createFile(atPath: folder.appendingPathComponent("a 2.txt").path, contents: Data())
        #expect(ShareFileNames.uniqueURL(for: "a.txt", in: folder).lastPathComponent == "a 3.txt")
    }

    @Test func listingSkipsLinksFoldersAndHiddenFiles() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = FileManager.default
        manager.createFile(atPath: folder.appendingPathComponent("visible.txt").path, contents: Data("hi".utf8))
        manager.createFile(atPath: folder.appendingPathComponent(".hidden").path, contents: Data())
        try manager.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try manager.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "/etc/hosts")
        let names = ShareFileNames.listing(of: folder).map(\.name)
        #expect(names == ["visible.txt"])
        #expect(ShareFileNames.regularFile(named: "link", in: folder) == nil)
        #expect(ShareFileNames.regularFile(named: "../visible.txt", in: folder) == nil)
    }
}

@Suite struct LANAddressTests {
    @Test func classifiesIPv4() {
        #expect(LANAddress.isPrivate(ipv4: [192, 168, 1, 20]))
        #expect(LANAddress.isPrivate(ipv4: [10, 0, 0, 1]))
        #expect(LANAddress.isPrivate(ipv4: [172, 20, 0, 1]))
        #expect(!LANAddress.isPrivate(ipv4: [172, 32, 0, 1]))
        #expect(!LANAddress.isPrivate(ipv4: [8, 8, 8, 8]))
        #expect(LANAddress.isAllowedPeer([127, 0, 0, 1]))
        #expect(!LANAddress.isAllowedPeer([1, 1, 1, 1]))
    }

    @Test func classifiesIPv6() {
        var mapped = [UInt8](repeating: 0, count: 16)
        mapped[10] = 0xff; mapped[11] = 0xff
        mapped[12] = 192; mapped[13] = 168; mapped[14] = 0; mapped[15] = 9
        #expect(LANAddress.isAllowedPeer(mapped))
        mapped[12] = 8; mapped[13] = 8
        #expect(!LANAddress.isAllowedPeer(mapped))

        var linkLocal = [UInt8](repeating: 0, count: 16)
        linkLocal[0] = 0xfe; linkLocal[1] = 0x80
        #expect(LANAddress.isAllowedPeer(linkLocal))

        var global = [UInt8](repeating: 0, count: 16)
        global[0] = 0x20; global[1] = 0x01
        #expect(!LANAddress.isAllowedPeer(global))
    }

    @Test func parsesAndPrefersInterfaces() {
        #expect(LANAddress.parseIPv4("192.168.1.2") == [192, 168, 1, 2])
        #expect(LANAddress.parseIPv4("192.168.1") == nil)
        #expect(LANAddress.parseIPv4("192.168.01.2") == nil)
        let sorted = LANAddress.sortedByPreference([
            .init(name: "bridge100", address: "192.168.64.1"),
            .init(name: "en0", address: "169.254.3.3"),
            .init(name: "en1", address: "192.168.1.5"),
        ])
        #expect(sorted.first?.address == "192.168.1.5")
        #expect(sorted.last?.address == "169.254.3.3")
        for interface in LANAddress.current() {
            #expect(LANAddress.parseIPv4(interface.address).map { LANAddress.isPrivate(ipv4: $0) } == true)
        }
    }
}

@Suite struct ShareLinkTests {
    private func makeStore() throws -> (ShareLinkStore, URL) {
        let folder = try temporaryFolder()
        let store = ShareLinkStore(
            file: folder.appendingPathComponent("conf/share-links.json"),
            zipFolder: folder.appendingPathComponent("zips", isDirectory: true)
        )
        return (store, folder)
    }

    @Test func passwordsAreHashedAndChecked() throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("report.pdf")
        try Data("pdf".utf8).write(to: file)
        let link = try store.create(for: file, expiry: .oneHour, maxDownloads: nil, password: "hunter2")
        #expect(link.requiresPassword)
        #expect(link.passwordHash != "hunter2")
        #expect(link.checkPassword("hunter2"))
        #expect(!link.checkPassword("hunter3"))
        #expect(!link.checkPassword(""))

        let saved = try String(contentsOf: store.file, encoding: .utf8)
        #expect(!saved.contains("hunter2"))
        let permissions = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }

    @Test func tokensAreLongAndDistinct() throws {
        let a = try ShareLink.makeToken()
        let b = try ShareLink.makeToken()
        #expect(a.count == 32)
        #expect(a != b)
    }

    @Test func downloadLimitIsEnforced() throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let link = try store.create(for: file, expiry: .oneDay, maxDownloads: 2, password: nil)
        #expect(store.claimDownload(id: link.id) != nil)
        #expect(store.claimDownload(id: link.id) != nil)
        #expect(store.claimDownload(id: link.id) == nil)
        #expect(store.link(id: link.id)?.state() == .usedUp)
        #expect(throws: (any Error).self) {
            try store.create(for: file, expiry: .oneDay, maxDownloads: 0, password: nil)
        }
    }

    @Test func expiryIsEnforcedAndPruned() throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let start = Date()
        let link = try store.create(for: file, expiry: .oneHour, maxDownloads: nil, password: nil, now: start)
        #expect(store.claimDownload(id: link.id, now: start.addingTimeInterval(3599)) != nil)
        #expect(store.claimDownload(id: link.id, now: start.addingTimeInterval(3601)) == nil)
        #expect(store.pruneInactive(now: start.addingTimeInterval(3601)) == 1)
        #expect(store.all.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path), "Pruning must never delete a file Camp did not make")
    }

    @Test func wrongPasswordsLockTheLink() throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let link = try store.create(for: file, expiry: .oneDay, maxDownloads: nil, password: "pw")
        for _ in 1..<ShareLink.maxPasswordAttempts {
            #expect(!store.recordFailedPassword(id: link.id))
        }
        #expect(store.recordFailedPassword(id: link.id))
        #expect(store.claimDownload(id: link.id) == nil)
    }

    @Test func foldersAreZippedAndCleanedUp() throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let site = folder.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try Data("<?php echo 1;".utf8).write(to: site.appendingPathComponent("index.php"))
        let link = try store.create(for: site, expiry: .oneDay, maxDownloads: nil, password: nil)
        #expect(link.name == "site.zip")
        #expect(link.ownsFile)
        #expect(FileManager.default.fileExists(atPath: link.path))
        try store.remove(id: link.id)
        #expect(!FileManager.default.fileExists(atPath: link.path))
        #expect(FileManager.default.fileExists(atPath: site.path))
    }

    @Test func linksSurviveReload() throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let link = try store.create(for: file, expiry: .oneDay, maxDownloads: 3, password: nil)
        _ = store.claimDownload(id: link.id)
        let reloaded = ShareLinkStore(file: store.file, zipFolder: store.zipFolder)
        #expect(reloaded.link(id: link.id)?.downloads == 1)
        #expect(reloaded.link(id: link.id)?.maxDownloads == 3)
    }
}
