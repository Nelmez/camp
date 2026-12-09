import Foundation
import Testing
@testable import CampCore

/// Runs the real server on 127.0.0.1 (tests only; the app binds a LAN address).
@Suite(.serialized) struct ShareServerTests {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    private struct Harness {
        let server: ShareServer
        let store: ShareLinkStore
        let folder: URL
        let drop: URL
        let base: URL
        let session: URLSession

        func request(_ path: String, method: String = "GET", cookie: String? = nil,
                     headers: [String: String] = [:], body: Data? = nil) async throws -> (Int, Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: base.absoluteString + path)!)
            request.httpMethod = method
            request.httpBody = body
            request.httpShouldHandleCookies = false
            if let cookie { request.setValue("\(ShareServer.cookieName)=\(cookie)", forHTTPHeaderField: "Cookie") }
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await session.data(for: request, delegate: NoRedirects())
            let http = response as! HTTPURLResponse
            return (http.statusCode, data, http)
        }

        func stop() {
            server.stop()
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func start() throws -> Harness {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("camp-share-server-\(UUID().uuidString)", isDirectory: true)
        let drop = folder.appendingPathComponent("drop", isDirectory: true)
        let store = ShareLinkStore(
            file: folder.appendingPathComponent("links.json"),
            zipFolder: folder.appendingPathComponent("zips", isDirectory: true)
        )
        let server = ShareServer(store: store)
        var lastStatus = ShareServer.Status.stopped
        for _ in 0..<5 {
            let port = Int.random(in: 20000...60000)
            try server.start(.init(host: "127.0.0.1", port: port, dropFolder: drop, displayName: "Test Mac"))
            lastStatus = server.waitUntilStarted()
            if lastStatus == .running { break }
            server.stop()
        }
        guard lastStatus == .running, let base = server.baseURL else {
            throw StackError.message("Share server did not start: \(lastStatus)")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        return Harness(server: server, store: store, folder: folder, drop: drop, base: base,
                       session: URLSession(configuration: configuration))
    }

    @Test func refusesToBindPublicAddresses() {
        let server = ShareServer(store: ShareLinkStore(file: URL(fileURLWithPath: "/tmp/unused.json")))
        #expect(throws: (any Error).self) {
            try server.start(.init(host: "0.0.0.0", port: 8765, dropFolder: URL(fileURLWithPath: "/tmp"), displayName: "x"))
        }
        #expect(throws: (any Error).self) {
            try server.start(.init(host: "8.8.8.8", port: 8765, dropFolder: URL(fileURLWithPath: "/tmp"), displayName: "x"))
        }
        #expect(server.status == .stopped)
    }

    @Test func dropFolderNeedsTheKey() async throws {
        let h = try start()
        defer { h.stop() }

        #expect(try await h.request("/drop").0 == 403)
        #expect(try await h.request("/drop?k=wrong").0 == 403)
        #expect(try await h.request("/drop", cookie: "wrong").0 == 403)

        let dropURL = try #require(h.server.dropURL)
        let key = try #require(URLComponents(url: dropURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        let (status, _, response) = try await h.request("/drop?k=\(key)")
        #expect(status == 303)
        let cookie = try #require(response.value(forHTTPHeaderField: "Set-Cookie"))
        #expect(cookie.contains("HttpOnly"))
        #expect(cookie.contains("SameSite=Strict"))

        let (pageStatus, page, pageResponse) = try await h.request("/drop", cookie: key)
        #expect(pageStatus == 200)
        #expect(String(decoding: page, as: UTF8.self).contains("Test Mac"))
        #expect(pageResponse.value(forHTTPHeaderField: "Content-Security-Policy") != nil)
    }

    @Test func uploadsLandInTheDropFolderAndDownloadBack() async throws {
        let h = try start()
        defer { h.stop() }
        let dropURL = try #require(h.server.dropURL)
        let key = try #require(URLComponents(url: dropURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        let payload = Data((0..<700_000).map { UInt8($0 % 251) })

        let name = "../../escape.bin".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let (status, body, _) = try await h.request("/drop/upload?name=\(name)", method: "PUT", cookie: key,
                                                    headers: ["X-Camp-Share": "1"], body: payload)
        #expect(status == 201)
        #expect(String(decoding: body, as: UTF8.self) == "escape.bin")
        #expect(try Data(contentsOf: h.drop.appendingPathComponent("escape.bin")) == payload)
        #expect(!FileManager.default.fileExists(atPath: h.folder.deletingLastPathComponent().appendingPathComponent("escape.bin").path))

        let second = try await h.request("/drop/upload?name=escape.bin", method: "PUT", cookie: key,
                                         headers: ["X-Camp-Share": "1"], body: Data("x".utf8))
        #expect(String(decoding: second.1, as: UTF8.self) == "escape 2.bin")

        let (getStatus, downloaded, response) = try await h.request("/drop/files/escape.bin", cookie: key)
        #expect(getStatus == 200)
        #expect(downloaded == payload)
        #expect(response.value(forHTTPHeaderField: "Content-Disposition")?.hasPrefix("attachment") == true)
        #expect(try await h.request("/drop/files/escape.bin").0 == 403)
        #expect(try await h.request("/drop/files/..%2Flinks.json", cookie: key).0 == 404)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: h.drop.path).filter { $0.hasSuffix(".part") }
        #expect(leftovers.isEmpty)
    }

    @Test func refusedUploadsAreAnsweredAndNotSaved() async throws {
        let h = try start()
        defer { h.stop() }
        let dropURL = try #require(h.server.dropURL)
        let key = try #require(URLComponents(url: dropURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        let payload = Data(repeating: 7, count: 700_000)

        // Missing the custom header (what a cross-site form would send) is refused.
        #expect(try await h.request("/drop/upload?name=a.bin", method: "PUT", cookie: key, body: payload).0 == 403)
        // So is a request without the cookie.
        #expect(try await h.request("/drop/upload?name=a.bin", method: "PUT", headers: ["X-Camp-Share": "1"], body: payload).0 == 403)
        // And a name that sanitizes to nothing.
        #expect(try await h.request("/drop/upload?name=..", method: "PUT", cookie: key, headers: ["X-Camp-Share": "1"], body: payload).0 == 400)
        #expect(ShareFileNames.listing(of: h.drop).isEmpty)
    }

    @Test func shareLinksHonourPasswordAndLimit() async throws {
        let h = try start()
        defer { h.stop() }
        let file = h.folder.appendingPathComponent("notes.txt")
        try Data("camp notes".utf8).write(to: file)
        let link = try h.store.create(for: file, expiry: .oneHour, maxDownloads: 1, password: "s3cret")

        // Opening the page (what a chat app's link preview does) does not use the download.
        let page = try await h.request("/s/\(link.id)")
        #expect(page.0 == 200)
        #expect(String(decoding: page.1, as: UTF8.self).contains("notes.txt"))
        #expect(h.store.link(id: link.id)?.downloads == 0)

        let form = ["Content-Type": "application/x-www-form-urlencoded"]
        #expect(try await h.request("/s/\(link.id)/download", method: "GET").0 == 404)
        #expect(try await h.request("/s/\(link.id)/download", method: "POST", headers: form, body: Data("password=nope".utf8)).0 == 403)
        let ok = try await h.request("/s/\(link.id)/download", method: "POST", headers: form, body: Data("password=s3cret".utf8))
        #expect(ok.0 == 200)
        #expect(ok.1 == Data("camp notes".utf8))
        #expect(try await h.request("/s/\(link.id)/download", method: "POST", headers: form, body: Data("password=s3cret".utf8)).0 == 410)
        #expect(try await h.request("/s/\(link.id)").0 == 410)
        #expect(try await h.request("/s/not-a-token").0 == 410)
    }

    @Test func stopClosesTheListener() async throws {
        let h = try start()
        let base = h.base
        h.stop()
        #expect(h.server.status == .stopped)
        #expect(h.server.baseURL == nil)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: configuration)
        await #expect(throws: (any Error).self) {
            _ = try await session.data(from: base.appendingPathComponent("drop"))
        }
    }
}
