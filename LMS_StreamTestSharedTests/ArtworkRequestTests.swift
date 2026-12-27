import Testing
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// bd 92bz.1: the LMS login goes to the active server's own origin only
/// (scheme + host + port), as a header, and does not follow a redirect to
/// another origin.
@Suite(.serialized)
struct ArtworkRequestTests {

    private let server = ArtworkRequest.Server(
        useHTTPS: true, host: "lms.example.com", port: 9002, authHeader: "Basic dGVzdGVyOnNlY3JldA==")

    private func auth(_ string: String) throws -> String? {
        let artwork = ArtworkRequest(url: try #require(URL(string: string)), server: server)
        #expect(artwork.request.url?.user == nil)
        #expect(artwork.request.url?.password == nil)
        return artwork.request.value(forHTTPHeaderField: "Authorization")
    }

    @Test func activeServer_getsLogin() throws {
        #expect(try auth("https://lms.example.com:9002/music/abc/cover.jpg") == server.authHeader)
        #expect(try auth("https://LMS.Example.com:9002/music/abc/cover.jpg") == server.authHeader)
    }

    @Test func otherHost_getsNoLogin() throws {
        #expect(try auth("https://images.example.net:9002/cover.jpg") == nil)
        #expect(try auth("https://lms.example.com.evil.test:9002/cover.jpg") == nil)
    }

    @Test func otherPort_getsNoLogin() throws {
        #expect(try auth("https://lms.example.com:9000/music/abc/cover.jpg") == nil)
        // No port in the URL means the scheme's default, not the server's.
        #expect(try auth("https://lms.example.com/music/abc/cover.jpg") == nil)
    }

    @Test func schemeDowngrade_getsNoLogin() throws {
        #expect(try auth("http://lms.example.com:9002/music/abc/cover.jpg") == nil)
    }

    @Test func defaultPort_matchesURLWithoutPort() throws {
        let onDefault = ArtworkRequest.Server(useHTTPS: true, host: "lms.example.com", port: 443, authHeader: "Basic x")
        let url = try #require(URL(string: "https://lms.example.com/music/abc/cover.jpg"))
        #expect(ArtworkRequest(url: url, server: onDefault).request.value(forHTTPHeaderField: "Authorization") == "Basic x")
    }

    @Test func noLoginSaved_sendsNoHeader() throws {
        let open = ArtworkRequest.Server(useHTTPS: true, host: "lms.example.com", port: 9002, authHeader: nil)
        let url = try #require(URL(string: "https://lms.example.com:9002/music/abc/cover.jpg"))
        #expect(ArtworkRequest(url: url, server: open).request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func timeout_isApplied() throws {
        let url = try #require(URL(string: "https://lms.example.com:9002/music/abc/cover.jpg"))
        #expect(ArtworkRequest(url: url, timeout: 3, server: server).request.timeoutInterval == 3)
    }

    /// A configured IPv6 address is saved with brackets; URL.host has none.
    @Test func ipv6Host_matchesWithBrackets() throws {
        let v6 = ArtworkRequest.Server(useHTTPS: false, host: "[2001:db8::1]", port: 9000, authHeader: "Basic v6")
        func auth(_ string: String) throws -> String? {
            ArtworkRequest(url: try #require(URL(string: string)), server: v6).request.value(forHTTPHeaderField: "Authorization")
        }
        #expect(try auth("http://[2001:db8::1]:9000/music/abc/cover.jpg") == "Basic v6")
        #expect(try auth("http://[2001:DB8::1]:9000/music/abc/cover.jpg") == "Basic v6")
        #expect(try auth("http://[2001:db8::1]:9001/music/abc/cover.jpg") == nil)
        #expect(try auth("http://[2001:db8::2]:9000/music/abc/cover.jpg") == nil)
    }

    /// A saved cover on disk is not on the LMS server.
    @Test func fileURL_getsNoLogin() throws {
        let artwork = ArtworkRequest(url: URL(fileURLWithPath: "/tmp/abc.art"), server: server)
        #expect(artwork.request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(artwork.session === URLSession.shared)
    }

    /// The rule the redirect guard applies to the request URLSession proposes.
    @Test func redirectRule_dropsLoginForAnotherOrigin() throws {
        var proposed = URLRequest(url: try #require(URL(string: "https://cdn.example.net/cover.jpg")))
        proposed.setValue(server.authHeader, forHTTPHeaderField: "Authorization")
        #expect(server.scoped(proposed).value(forHTTPHeaderField: "Authorization") == nil)

        var downgraded = URLRequest(url: try #require(URL(string: "http://lms.example.com:9002/cover.jpg")))
        downgraded.setValue(server.authHeader, forHTTPHeaderField: "Authorization")
        #expect(server.scoped(downgraded).value(forHTTPHeaderField: "Authorization") == nil)

        let sameOrigin = URLRequest(url: try #require(URL(string: "https://lms.example.com:9002/other.jpg")))
        #expect(server.scoped(sameOrigin).value(forHTTPHeaderField: "Authorization") == server.authHeader)
    }

    /// End to end through URLSession: the LMS server redirects a cover to
    /// another host, and the request that reaches that host has no login.
    @Test func redirectToAnotherOrigin_arrivesWithoutLogin() async throws {
        URLProtocol.registerClass(RedirectingProtocol.self)
        defer { URLProtocol.unregisterClass(RedirectingProtocol.self) }
        RedirectingProtocol.reset()

        let plain = ArtworkRequest.Server(
            useHTTPS: false, host: "lms.artwork-test.invalid", port: 9002, authHeader: "Basic dGVzdGVyOnNlY3JldA==")
        let url = try #require(URL(string: "http://lms.artwork-test.invalid:9002/music/abc/cover.jpg"))
        let artwork = ArtworkRequest(url: url, server: plain)

        let data: Data? = await withCheckedContinuation { continuation in
            artwork.dataTask { data, _, _ in continuation.resume(returning: data) }.resume()
        }

        #expect(data == Data("cover".utf8))
        let seen = RedirectingProtocol.seen
        #expect(seen.map(\.host) == ["lms.artwork-test.invalid", "cdn.artwork-test.invalid"])
        #expect(seen.first?.auth == plain.authHeader)
        #expect(seen.last?.auth == nil)
    }

    /// The same, through the async API the tvOS loaders use
    /// (CachedAsyncImage, ControlledPlayer).
    @Test func redirectToAnotherOrigin_asyncAPI_arrivesWithoutLogin() async throws {
        URLProtocol.registerClass(RedirectingProtocol.self)
        defer { URLProtocol.unregisterClass(RedirectingProtocol.self) }
        RedirectingProtocol.reset()

        let plain = ArtworkRequest.Server(
            useHTTPS: false, host: "lms.artwork-test.invalid", port: 9002, authHeader: "Basic dGVzdGVyOnNlY3JldA==")
        let url = try #require(URL(string: "http://lms.artwork-test.invalid:9002/music/abc/cover.jpg"))
        let artwork = ArtworkRequest(url: url, server: plain)

        let (data, _) = try await artwork.session.data(for: artwork.request, delegate: artwork.redirectGuard)

        #expect(data == Data("cover".utf8))
        let seen = RedirectingProtocol.seen
        #expect(seen.map(\.host) == ["lms.artwork-test.invalid", "cdn.artwork-test.invalid"])
        #expect(seen.first?.auth == plain.authHeader)
        #expect(seen.last?.auth == nil)
    }
}

/// Answers the LMS host with a redirect to a second host that still carries
/// the Authorization header (the worst case), and records what each host got.
private final class RedirectingProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var requests: [(host: String, auth: String?)] = []

    static var seen: [(host: String, auth: String?)] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix("artwork-test.invalid") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        Self.lock.lock()
        Self.requests.append((host, request.value(forHTTPHeaderField: "Authorization")))
        Self.lock.unlock()

        if host.hasPrefix("lms."), let target = URL(string: "https://cdn.artwork-test.invalid/cover.jpg"),
           let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                          headerFields: ["Location": target.absoluteString]) {
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("cover".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

#if os(iOS)
/// The parts that read the app's shared settings (set in memory, not saved,
/// and put back). Serialized, and kept apart from the suite above.
@MainActor   // settings are published to the running app's views
@Suite(.serialized)
struct ArtworkRequestSettingsTests {
    /// A request built for one server keeps that server's rule when the app
    /// switches to the backup afterwards; a new snapshot describes the backup.
    @Test func snapshot_keepsItsServerAfterSwitchToBackup() throws {
        try withTwoServers {
            let settings = SettingsManager.shared
            let primaryURL = try #require(URL(string: "http://192.0.2.10:9002/music/abc/cover.jpg"))
            let backupURL = try #require(URL(string: "https://192.0.2.20:9443/music/abc/cover.jpg"))
            let primary = ArtworkRequest.Server(settings: settings)

            settings.currentActiveServer = .backup

            let primaryAuth = SettingsManager.generateAuthHeader(username: "tester", password: "secret")
            #expect(ArtworkRequest(url: primaryURL, server: primary).request.value(forHTTPHeaderField: "Authorization") == primaryAuth)
            #expect(ArtworkRequest(url: backupURL, server: primary).request.value(forHTTPHeaderField: "Authorization") == nil)
            var redirected = URLRequest(url: backupURL)
            redirected.setValue(primaryAuth, forHTTPHeaderField: "Authorization")
            #expect(primary.scoped(redirected).value(forHTTPHeaderField: "Authorization") == nil)

            let backup = ArtworkRequest.Server(settings: settings)
            #expect(backup.useHTTPS)
            #expect(backup.host == "192.0.2.20")
            #expect(backup.port == 9443)
            let backupAuth = SettingsManager.generateAuthHeader(username: "spare", password: "other")
            #expect(ArtworkRequest(url: backupURL).request.value(forHTTPHeaderField: "Authorization") == backupAuth)
            #expect(ArtworkRequest(url: primaryURL).request.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }

    /// Now Playing metadata: the cover URL never carries the login, for the
    /// server's own covers or for an absolute URL on another host.
    @Test func metadataArtworkURL_hasNoCredentials() throws {
        try withTwoServers {
            let settings = SettingsManager.shared
            let external = try #require(SlimProtoCoordinator.artworkURLString(
                from: ["artwork_url": "https://images.example.com/logo.png"], settings: settings))
            #expect(external == "https://images.example.com/logo.png")

            for track in [["coverid": "abc"], ["artwork_url": "/imageproxy/x/image.png"]] {
                let string = try #require(SlimProtoCoordinator.artworkURLString(from: track, settings: settings))
                let url = try #require(URL(string: string))
                #expect(url.user == nil)
                #expect(url.password == nil)
                #expect(url.host == "192.0.2.10")
            }
            #expect(SlimProtoCoordinator.artworkURLString(from: ["coverid": "0"], settings: settings) == nil)
        }
    }

    /// Sets a primary (http 192.0.2.10:9002, tester) and a backup
    /// (https 192.0.2.20:9443, spare) on the shared settings for `body`,
    /// not saved, then puts the old values back.
    private func withTwoServers<T>(_ body: () throws -> T) rethrows -> T {
        let s = SettingsManager.shared
        let saved = (s.currentActiveServer, s.serverHost, s.serverWebPort, s.serverWebUseHTTPS,
                     s.serverUsername, s.serverPassword, s.backupServerHost, s.backupServerWebPort,
                     s.backupServerWebUseHTTPS, s.backupServerUsername, s.backupServerPassword)
        defer {
            (s.currentActiveServer, s.serverHost, s.serverWebPort, s.serverWebUseHTTPS,
             s.serverUsername, s.serverPassword, s.backupServerHost, s.backupServerWebPort,
             s.backupServerWebUseHTTPS, s.backupServerUsername, s.backupServerPassword) = saved
        }
        (s.currentActiveServer, s.serverHost, s.serverWebPort, s.serverWebUseHTTPS,
         s.serverUsername, s.serverPassword) = (.primary, "192.0.2.10", 9002, false, "tester", "secret")
        (s.backupServerHost, s.backupServerWebPort, s.backupServerWebUseHTTPS,
         s.backupServerUsername, s.backupServerPassword) = ("192.0.2.20", 9443, true, "spare", "other")
        return try body()
    }
}
#endif
