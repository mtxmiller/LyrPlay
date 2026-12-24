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
    /// keeps the login, the save leaves the Keychain item alone, and the
    /// record of which server it belongs to stays.
    @Test func unreadableKeychainOnTheSameServerIsLeftAlone() {
        #expect(carry(to: "nas.local", 9000) == .keep)
        #expect(SettingsManager.credentialWrite(username: "", unreadable: true) == .keep)
        #expect(SettingsManager.loginEndpointRecord(after: .keep, succeeded: true,
                                                    recorded: "nas.local:9000", endpoint: "nas.local:9000") == "nas.local:9000")
        #expect(SettingsManager.storedLoginUse(recordedEndpoint: "nas.local:9000", host: "nas.local", webPort: 9000) == .use)
    }
}

/// bd 92bz.13: the Keychain login is bound to the server it was saved for.
struct StoredLoginBindingTests {

    @Test func loginRecordedForThisServerIsUsed() {
        #expect(SettingsManager.storedLoginUse(recordedEndpoint: "nas.local:9000", host: "NAS.local ", webPort: 9000) == .use)
    }

    @Test func loginRecordedForAnotherServerIsDiscarded() {
        #expect(SettingsManager.storedLoginUse(recordedEndpoint: "nas.local:9000", host: "192.168.1.8", webPort: 9000) == .discard)
        #expect(SettingsManager.storedLoginUse(recordedEndpoint: "nas.local:9000", host: "nas.local", webPort: 9010) == .discard)
    }

    /// Upgrade: a login saved before the record existed is kept.
    @Test func loginWithoutARecordIsAdopted() {
        #expect(SettingsManager.storedLoginUse(recordedEndpoint: nil, host: "nas.local", webPort: 9000) == .adopt)
    }

    @Test func recordFollowsASuccessfulSaveOrDelete() {
        #expect(SettingsManager.loginEndpointRecord(after: .save, succeeded: true, recorded: "a:9000", endpoint: "b:9000") == "b:9000")
        #expect(SettingsManager.loginEndpointRecord(after: .delete, succeeded: true, recorded: "a:9000", endpoint: "b:9000") == nil)
    }

    /// A failed delete leaves the old server's item in the Keychain: the
    /// record still names the old server, so the next launch discards it.
    @Test func failedDeleteKeepsTheOldRecordAndTheItemIsDiscardedAtLaunch() {
        let record = SettingsManager.loginEndpointRecord(after: .delete, succeeded: false, recorded: "a:9000", endpoint: "b:9000")
        #expect(record == "a:9000")
        #expect(SettingsManager.storedLoginUse(recordedEndpoint: record, host: "b", webPort: 9000) == .discard)
    }

    @Test func failedSaveKeepsTheOldRecord() {
        #expect(SettingsManager.loginEndpointRecord(after: .save, succeeded: false, recorded: "a:9000", endpoint: "b:9000") == "a:9000")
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
