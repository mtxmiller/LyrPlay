import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// bd 92bz.13: a stored login belongs to one server (host + web port) and
/// must not be sent to another one.
struct LoginCarryTests {

    private func carry(to host: String, _ port: Int, loginEdited: Bool = false) -> SettingsManager.LoginCarry {
        SettingsManager.loginCarry(savedHost: "nas.local", savedWebPort: 9000,
                                   newHost: host, newWebPort: port, loginEdited: loginEdited)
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

    @Test func aLoginTypedInTheSameEditIsKept() {
        #expect(carry(to: "192.168.1.8", 9000, loginEdited: true) == .keep)
        #expect(carry(to: "nas.local", 9010, loginEdited: true) == .keep)
    }

    @Test func firstServerAfterResetForgetsALeftoverLogin() {
        // No saved server (fresh install, the Keychain survived a reinstall).
        #expect(SettingsManager.loginCarry(savedHost: "", savedWebPort: 9000,
                                           newHost: "nas.local", newWebPort: 9000, loginEdited: false) == .forget)
    }

    /// GH #146: empty fields after a locked launch, same server: the edit
    /// keeps the login, and the save then leaves the Keychain item alone.
    @Test func unreadableKeychainOnTheSameServerIsLeftAlone() {
        #expect(carry(to: "nas.local", 9000) == .keep)
        #expect(SettingsManager.credentialWrite(username: "", unreadable: true) == .keep)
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
