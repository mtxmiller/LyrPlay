import Testing
import XCTest
import Foundation
@testable import LMS_StreamTest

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

/// Runs on the shared SettingsManager (the app's real settings in the test
/// host), like ResetClearsLoginTests: everything is put back afterwards.
final class LoginCarryKeychainTests: XCTestCase {

    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var savedPrimary: (username: String, password: String)?
    private var savedBackup: (username: String, password: String)?
    private var savedAddress: (String, Int, String, Int) = ("", 9000, "", 9000)

    override func setUp() {
        super.setUp()
        let settings = SettingsManager.shared
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        savedPrimary = KeychainManager.shared.load(for: .primary)
        savedBackup = KeychainManager.shared.load(for: .backup)
        savedAddress = (settings.serverHost, settings.serverWebPort, settings.backupServerHost, settings.backupServerWebPort)

        settings.serverHost = "192.0.2.10"   // documentation address
        settings.serverWebPort = 9000
        settings.serverUsername = "carry-test-user"
        settings.serverPassword = "carry-test-pass"
        settings.backupServerHost = "192.0.2.20"
        settings.backupServerWebPort = 9000
        settings.backupServerUsername = "carry-test-backup-user"
        settings.backupServerPassword = "carry-test-backup-pass"
        settings.saveSettings()
    }

    override func tearDown() {
        let settings = SettingsManager.shared
        (settings.serverHost, settings.serverWebPort, settings.backupServerHost, settings.backupServerWebPort) = savedAddress
        settings.serverUsername = savedPrimary?.username ?? ""
        settings.serverPassword = savedPrimary?.password ?? ""
        settings.backupServerUsername = savedBackup?.username ?? ""
        settings.backupServerPassword = savedBackup?.password ?? ""
        if let savedDefaults {
            UserDefaults.standard.setPersistentDomain(savedDefaults, forName: bundleID)
        }
        for (key, saved) in [(KeychainManager.ServerKey.primary, savedPrimary), (.backup, savedBackup)] {
            if let saved {
                _ = KeychainManager.shared.save(username: saved.username, password: saved.password, for: key)
            } else {
                _ = KeychainManager.shared.delete(for: key)
            }
        }
        super.tearDown()
    }

    /// What ServerDiscoverySettingsView.selectServer does.
    private func selectDiscovered(host: String, port: Int) {
        let settings = SettingsManager.shared
        settings.applyLoginCarry(for: .primary, newHost: host, newWebPort: port)
        settings.serverHost = host
        settings.serverWebPort = port
        settings.saveSettings()
    }

    func testPickingAnotherServerRemovesThePrimaryLoginOnly() {
        XCTAssertNotNil(KeychainManager.shared.load(for: .primary), "precondition: primary login saved")

        selectDiscovered(host: "192.0.2.11", port: 9000)

        XCTAssertEqual(SettingsManager.shared.serverUsername, "")
        XCTAssertEqual(SettingsManager.shared.serverPassword, "")
        XCTAssertNil(KeychainManager.shared.load(for: .primary))
        XCTAssertEqual(KeychainManager.shared.load(for: .backup)?.username, "carry-test-backup-user")
    }

    func testAnotherWebPortOnTheSameHostRemovesTheLogin() {
        selectDiscovered(host: "192.0.2.10", port: 9010)

        XCTAssertNil(KeychainManager.shared.load(for: .primary))
    }

    func testPickingTheSameServerAgainKeepsTheLogin() {
        selectDiscovered(host: "192.0.2.10", port: 9000)

        XCTAssertEqual(SettingsManager.shared.serverUsername, "carry-test-user")
        XCTAssertEqual(KeychainManager.shared.load(for: .primary)?.password, "carry-test-pass")
    }

    func testMovingTheBackupServerRemovesTheBackupLoginOnly() {
        let settings = SettingsManager.shared
        settings.applyLoginCarry(for: .backup, newHost: "192.0.2.21", newWebPort: 9000)
        settings.backupServerHost = "192.0.2.21"
        settings.saveSettings()

        XCTAssertNil(KeychainManager.shared.load(for: .backup))
        XCTAssertEqual(KeychainManager.shared.load(for: .primary)?.username, "carry-test-user")
    }
}
