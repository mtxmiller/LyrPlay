import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// bd dtz: sign-in for LMS servers with password protection on.
/// Serialized: the tests below set a server and login on the shared
/// SettingsManager (not saved) and put the old values back.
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
