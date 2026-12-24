import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// bd 92bz.13: a stored login belongs to one server (host + web port) and
/// must not be sent to another one.
struct LoginCarryTests {

    private func carry(to host: String, _ port: Int) -> SettingsManager.LoginCarry {
        SettingsManager.loginCarry(savedHost: "nas.local", savedWebPort: 9000, newHost: host, newWebPort: port)
    }

    @Test func sameServerKeepsTheLogin() {
        #expect(carry(to: "nas.local", 9000) == .keep)
    }

    @Test func differentHostForgetsTheLogin() {
        #expect(carry(to: "192.168.1.8", 9000) == .forget)
    }

    @Test func differentWebPortForgetsTheLogin() {
        #expect(carry(to: "nas.local", 9010) == .forget)
    }

    @Test func hostCaseAndSpacesAreTheSameServer() {
        #expect(carry(to: "NAS.Local", 9000) == .keep)
        #expect(carry(to: " nas.local ", 9000) == .keep)
    }

    @Test func firstServerAfterResetForgetsALeftoverLogin() {
        // No saved server (fresh install, the Keychain survived a reinstall).
        #expect(SettingsManager.loginCarry(savedHost: "", savedWebPort: 9000,
                                           newHost: "nas.local", newWebPort: 9000) == .forget)
    }

    /// GH #146: empty fields after a locked launch, same server: the edit
    /// keeps the login and the save leaves the Keychain item alone.
    @Test func unreadableKeychainOnTheSameServerIsLeftAlone() {
        #expect(carry(to: "nas.local", 9000) == .keep)
        #expect(SettingsManager.credentialWrite(username: "", unreadable: true) == .keep)
    }
}

/// bd 92bz.13: the Keychain login is bound to the server it was saved for
/// (the endpoint is stored on the Keychain item).
struct StoredLoginBindingTests {

    private func use(_ endpoint: String?, host: String = "nas.local", port: Int = 9000,
                     pending: Bool = false) -> SettingsManager.StoredLoginUse {
        SettingsManager.storedLoginUse(itemEndpoint: endpoint, host: host, webPort: port, discardPending: pending)
    }

    @Test func loginSavedForThisServerIsUsed() {
        #expect(use("nas.local:9000", host: "NAS.local ") == .use)
    }

    @Test func loginSavedForAnotherServerIsDiscarded() {
        #expect(use("nas.local:9000", host: "192.168.1.8") == .discard)
        #expect(use("nas.local:9000", port: 9010) == .discard)
    }

    /// Upgrade, or an item rewritten by an older build: no endpoint on it.
    @Test func loginWithoutAnEndpointIsAdopted() {
        #expect(use(nil) == .adopt)
    }

    /// A slot without a saved host has no login: whatever the Keychain
    /// holds for it is an orphan (reinstall), with or without an endpoint.
    @Test func slotWithoutAHostNeverGetsALogin() {
        #expect(use(nil, host: "") == .discard)
        #expect(use(nil, host: "  ") == .discard)
        #expect(use(":9000", host: "") == .discard)
        #expect(use("nas.local:9000", host: "") == .discard)
    }

    /// An item whose delete failed is not used, also when it has no
    /// endpoint or is for the server saved now.
    @Test func loginWithAPendingDeleteIsDiscarded() {
        #expect(use(nil, pending: true) == .discard)
        #expect(use("nas.local:9000", pending: true) == .discard)
    }
}

/// bd 92bz.13: discovery accepted any HTTP reply as an LMS server.
struct ServerValidationTests {

    private func classify(_ status: Int?, _ body: String?) -> ServerDiscoveryManager.ServerValidation {
        ServerDiscoveryManager.classifyValidation(statusCode: status, data: body.map { Data($0.utf8) })
    }

    @Test func versionReplyIsLMS() {
        #expect(classify(200, #"{"id":1,"method":"slim.request","params":["",["version","?"]],"result":{"_version":"9.0.2"}}"#) == .lms)
    }

    @Test func unauthorizedIsAnLMSThatNeedsSignIn() {
        #expect(classify(401, "<html>401 Authorization Required</html>") == .needsSignIn)
        #expect(classify(401, nil) == .needsSignIn)
    }

    @Test func otherWebServersAreNotLMS() {
        #expect(classify(200, "<html>It works!</html>") == .notLMS)
        #expect(classify(200, #"{"status":"ok"}"#) == .notLMS)
        #expect(classify(200, #"{"result":{}}"#) == .notLMS)
        #expect(classify(200, nil) == .notLMS)
    }

    @Test func errorStatusesAreNotLMS() {
        let reply = #"{"result":{"_version":"9.0.2"}}"#
        #expect(classify(404, reply) == .notLMS)
        #expect(classify(500, reply) == .notLMS)
        #expect(classify(302, reply) == .notLMS)
        #expect(classify(403, reply) == .notLMS)
    }

    @Test func noReplyIsNotLMS() {
        #expect(classify(nil, nil) == .notLMS)
    }
}
