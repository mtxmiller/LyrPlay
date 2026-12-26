import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// bd dtz: sign-in for LMS servers with password protection on.
/// Serialized: the tests below set a server and login on the shared
/// SettingsManager (not saved) and put the old values back.
@MainActor   // settings are published to the running app's views
@Suite(.serialized)
struct ServerSignInTests {

    @Test func needsSignIn_onlyFor401() {
        #expect(ServerSetup.needsSignIn(.webPortFailure("HTTP Error 401")))
        #expect(!ServerSetup.needsSignIn(.webPortFailure("HTTP Error 404")))
        #expect(!ServerSetup.needsSignIn(.webPortFailure("HTTP connection failed: timed out")))
        #expect(!ServerSetup.needsSignIn(.slimProtoPortFailure("refused")))
        #expect(!ServerSetup.needsSignIn(.success))
        #expect(!ServerSetup.needsSignIn(.timeout))
    }

    /// bd 7e4/8ch: the login never goes in an artwork URL, even when one is saved.
    @Test func artworkURL_hasNoCredentials() throws {
        try withLogin {
            let url = try #require(LMSArtworkURL.cover(coverID: "abc", fallbackID: nil, settings: .shared))
            #expect(url.user == nil)
            #expect(url.password == nil)
        }
    }

    /// With HTTPS set for the server every artwork URL is https, so the
    /// request carries the login and uses the server's certificate rule.
    @Test func artworkURLs_followTheServerScheme() throws {
        try withLogin {
            let settings = SettingsManager.shared
            func urls() -> [URL?] {
                [LMSArtworkURL.cover(coverID: "abc", fallbackID: nil, settings: settings),
                 LMSArtworkURL.materialPlaylist(name: "Road trip", settings: settings),
                 LMSArtworkURL.maiArtist(id: "12", settings: settings),
                 LMSArtworkURL.favoriteIcon("/imageproxy/https%3A%2F%2Fexample.com%2Fa.png/image.png", settings: settings)]
            }
            #expect(urls().map { $0?.absoluteString } == [
                "http://192.0.2.10:9002/music/abc/cover_200x200_o.jpg",
                "http://192.0.2.10:9002/material/playlists/Road%20trip",
                "http://192.0.2.10:9002/imageproxy/mai/artist/12/image_200x200_o.png",
                "http://192.0.2.10:9002/imageproxy/https%3A%2F%2Fexample.com%2Fa.png/image.png"])
            settings.serverWebUseHTTPS = true
            for url in urls() {
                let url = try #require(url)
                #expect(url.scheme == "https")
                #expect(url.host == "192.0.2.10")
                #expect(url.port == 9002)
                #expect(ArtworkRequest(url: url).request.value(forHTTPHeaderField: "Authorization") != nil)
            }
        }
    }

    /// The login header goes to the active LMS server only, read from the
    /// shared settings (bd 92bz.1: scheme, host and port must all match).
    @Test func artworkRequest_authorizationOnlyForActiveServer() throws {
        try withLogin {
            func auth(_ string: String) throws -> String? {
                let request = ArtworkRequest(url: try #require(URL(string: string))).request
                #expect(request.url?.user == nil)
                return request.value(forHTTPHeaderField: "Authorization")
            }
            try #expect(auth("http://192.0.2.10:9002/music/abc/cover.jpg") != nil)
            try #expect(auth("http://192.0.2.10:9000/music/abc/cover.jpg") == nil)
            try #expect(auth("https://192.0.2.10:9002/music/abc/cover.jpg") == nil)
            try #expect(auth("https://images.example.com/cover.jpg") == nil)
        }
    }

    /// Two servers on one address (lms + lms-demo): the saved login belongs
    /// to one host + port only.
    @Test func savedLogin_matchesHostAndPort() {
        withLogin {
            let settings = SettingsManager.shared
            #expect(ServerSetup.savedLogin(for: "192.0.2.10", port: 9002, settings: settings).username == "tester")
            #expect(ServerSetup.savedLogin(for: "192.0.2.10", port: 9000, settings: settings).username.isEmpty)
            #expect(ServerSetup.savedLogin(for: "192.0.2.11", port: 9002, settings: settings).username.isEmpty)
        }
    }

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

    /// Sets a test server (192.0.2.10:9002, a documentation address) and
    /// login on the shared settings for `body`, then restores the old values.
    private func withLogin<T>(_ body: () throws -> T) rethrows -> T {
        let settings = SettingsManager.shared
        let saved = (settings.currentActiveServer, settings.serverHost, settings.serverWebPort,
                     settings.serverUsername, settings.serverPassword, settings.serverWebUseHTTPS)
        defer {
            settings.currentActiveServer = saved.0
            settings.serverHost = saved.1
            settings.serverWebPort = saved.2
            settings.serverUsername = saved.3
            settings.serverPassword = saved.4
            settings.serverWebUseHTTPS = saved.5
        }
        settings.currentActiveServer = .primary
        settings.serverHost = "192.0.2.10"
        settings.serverWebPort = 9002
        settings.serverWebUseHTTPS = false
        settings.serverUsername = "tester"
        settings.serverPassword = "secret"
        return try body()
    }
}
