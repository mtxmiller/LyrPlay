import Testing
import XCTest
import Foundation
import Security
@testable import LMS_StreamTest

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

/// bd 92bz.13: the login fields of the server editors (Server Config,
/// Backup Server, onboarding) follow the address in the form.
struct ServerLoginFieldsTests {

    private let saved = ServerLoginFields(username: "eric", password: "old-secret")

    private func change(_ fields: ServerLoginFields, _ stash: ServerLoginFields?, to host: String, _ port: Int = 9000,
                        savedHost: String = "nas.local") -> (fields: ServerLoginFields, stash: ServerLoginFields?) {
        ServerLoginFields.endpointChanged(fields: fields, stash: stash, savedHost: savedHost, savedWebPort: 9000,
                                          host: host, webPort: port)
    }

    @Test func sameServerLeavesTheFields() {
        let next = change(saved, nil, to: "NAS.local")
        #expect(next.fields == saved)
        #expect(next.stash == nil)
    }

    @Test func differentHostEmptiesTheFields() {
        let next = change(saved, nil, to: "192.168.1.8")
        #expect(next.fields == ServerLoginFields())
        #expect(next.stash == saved)
    }

    @Test func differentWebPortEmptiesTheFields() {
        let next = change(saved, nil, to: "nas.local", 9010)
        #expect(next.fields.isEmpty)
        #expect(next.stash == saved)
    }

    /// Test Connection and Save use the fields: after the address changed
    /// there is no old password in them to send.
    @Test func aUsernameTypedForTheNewServerDoesNotInheritThePassword() {
        var next = change(saved, nil, to: "192.168.1.8")
        next.fields.username = "eric"
        next = change(next.fields, next.stash, to: "192.168.1.80")   // still typing the address
        #expect(next.fields == ServerLoginFields(username: "eric", password: ""))
    }

    /// The same login typed again for the new server is the user's choice.
    @Test func theSameLoginTypedAgainIsKept() {
        var next = change(saved, nil, to: "192.168.1.8")
        next.fields = saved
        next = change(next.fields, next.stash, to: "192.168.1.80")
        #expect(next.fields == saved)
    }

    @Test func backToTheSavedServerRestoresTheLogin() {
        var next = change(saved, nil, to: "nas.loca")
        #expect(next.fields.isEmpty)
        next = change(next.fields, next.stash, to: "nas.local")
        #expect(next.fields == saved)
        #expect(next.stash == nil)
    }

    @Test func backToTheSavedServerKeepsWhatTheUserTyped() {
        var next = change(saved, nil, to: "192.168.1.8")
        next.fields = ServerLoginFields(username: "other", password: "new")
        next = change(next.fields, next.stash, to: "nas.local")
        #expect(next.fields == ServerLoginFields(username: "other", password: "new"))
        #expect(next.stash == nil)
    }

    /// The fields are emptied once: typing more of the new address does not
    /// empty what the user entered meanwhile.
    @Test func fieldsAreEmptiedOnlyOnce() {
        var next = change(saved, nil, to: "1")
        next.fields = ServerLoginFields(username: "new", password: "pw")
        next = change(next.fields, next.stash, to: "19")
        #expect(next.fields == ServerLoginFields(username: "new", password: "pw"))
        #expect(next.stash == saved)
    }

    @Test func withoutASavedServerNothingIsEmptied() {
        let typed = ServerLoginFields(username: "new", password: "pw")
        let next = change(typed, nil, to: "nas.local", savedHost: "")
        #expect(next.fields == typed)
        #expect(next.stash == nil)
    }
}

/// A Keychain under its own service name, so these tests never touch the
/// app's real logins. Can fail deletes and reads like a locked phone.
private final class TestKeychain: KeychainManager {
    var failDeletes = false
    var unreadable = false

    init() { super.init(service: "LyrPlay-LMS-Auth-UnitTests") }

    @discardableResult
    override func delete(for serverKey: ServerKey) -> Bool {
        failDeletes ? false : super.delete(for: serverKey)
    }

    override func loadResult(for serverKey: ServerKey) -> LoadResult {
        unreadable ? .unavailable(errSecInteractionNotAllowed) : super.loadResult(for: serverKey)
    }
}

/// Runs on the shared SettingsManager with a test Keychain. The app's
/// defaults and in-memory settings are put back afterwards; the app's real
/// Keychain items are never written (asserted in tearDown).
final class LoginCarryKeychainTests: XCTestCase {

    private struct Snapshot {
        let host: String, webPort: Int, slimPort: Int, https: Bool, selfSigned: Bool
        let username: String, password: String
        let backupHost: String, backupWebPort: Int, backupSlimPort: Int
        let backupUsername: String, backupPassword: String
        let active: SettingsManager.ServerType, timeout: TimeInterval
    }

    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private let settings = SettingsManager.shared
    private let keychain = TestKeychain()
    private var savedDefaults: [String: Any]?
    private var snapshot: Snapshot?
    private var realPrimary: (username: String, password: String)?
    private var realBackup: (username: String, password: String)?

    private let serverA = "192.0.2.10"   // documentation addresses
    private let serverB = "192.0.2.11"

    override func setUp() {
        super.setUp()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        realPrimary = KeychainManager.shared.load(for: .primary)
        realBackup = KeychainManager.shared.load(for: .backup)
        snapshot = Snapshot(
            host: settings.serverHost, webPort: settings.serverWebPort, slimPort: settings.serverSlimProtoPort,
            https: settings.serverWebUseHTTPS, selfSigned: settings.serverAllowSelfSignedCert,
            username: settings.serverUsername, password: settings.serverPassword,
            backupHost: settings.backupServerHost, backupWebPort: settings.backupServerWebPort,
            backupSlimPort: settings.backupServerSlimProtoPort,
            backupUsername: settings.backupServerUsername, backupPassword: settings.backupServerPassword,
            active: settings.currentActiveServer, timeout: settings.connectionTimeout)

        keychain.delete(for: .primary)
        keychain.delete(for: .backup)
        settings.keychain = keychain

        settings.currentActiveServer = .primary
        settings.serverHost = serverA
        settings.serverWebPort = 9000
        settings.serverSlimProtoPort = 3483
        settings.serverWebUseHTTPS = false
        settings.serverAllowSelfSignedCert = false
        settings.serverUsername = "carry-test-user"
        settings.serverPassword = "carry-test-pass"
        settings.backupServerHost = "192.0.2.20"
        settings.backupServerWebPort = 9002
        settings.backupServerSlimProtoPort = 3484
        settings.backupServerUsername = "carry-test-backup-user"
        settings.backupServerPassword = "carry-test-backup-pass"
        settings.saveSettings()
    }

    override func tearDown() {
        // Clear the unreadable flags and the test items while still on the
        // test Keychain, then put the app's state back.
        keychain.failDeletes = false
        keychain.unreadable = false
        keychain.delete(for: .primary)
        keychain.delete(for: .backup)
        settings.loadStoredLogins()
        settings.keychain = KeychainManager.shared

        if let snapshot {
            settings.serverHost = snapshot.host
            settings.serverWebPort = snapshot.webPort
            settings.serverSlimProtoPort = snapshot.slimPort
            settings.serverWebUseHTTPS = snapshot.https
            settings.serverAllowSelfSignedCert = snapshot.selfSigned
            settings.serverUsername = snapshot.username
            settings.serverPassword = snapshot.password
            settings.backupServerHost = snapshot.backupHost
            settings.backupServerWebPort = snapshot.backupWebPort
            settings.backupServerSlimProtoPort = snapshot.backupSlimPort
            settings.backupServerUsername = snapshot.backupUsername
            settings.backupServerPassword = snapshot.backupPassword
            settings.currentActiveServer = snapshot.active
            settings.connectionTimeout = snapshot.timeout
        }
        if let savedDefaults {
            UserDefaults.standard.setPersistentDomain(savedDefaults, forName: bundleID)
        }

        let primaryNow = KeychainManager.shared.load(for: .primary)
        let backupNow = KeychainManager.shared.load(for: .backup)
        XCTAssertEqual(primaryNow?.username, realPrimary?.username, "the app's real primary login must be untouched")
        XCTAssertEqual(primaryNow?.password, realPrimary?.password)
        XCTAssertEqual(backupNow?.username, realBackup?.username, "the app's real backup login must be untouched")
        XCTAssertEqual(backupNow?.password, realBackup?.password)
        super.tearDown()
    }

    // MARK: Discovery selection

    func testPickingAnotherServerRemovesThePrimaryLoginAndHTTPS() {
        settings.serverWebUseHTTPS = true
        settings.serverAllowSelfSignedCert = true
        settings.saveSettings()
        XCTAssertNotNil(keychain.load(for: .primary), "precondition: primary login saved")

        settings.selectDiscoveredServer(host: serverB, webPort: 9000)

        XCTAssertEqual(settings.serverHost, serverB)
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertEqual(settings.serverPassword, "")
        XCTAssertNil(keychain.load(for: .primary))
        XCTAssertFalse(settings.serverWebUseHTTPS)
        XCTAssertFalse(settings.serverAllowSelfSignedCert)
        XCTAssertEqual(keychain.load(for: .backup)?.username, "carry-test-backup-user")
    }

    func testAnotherWebPortOnTheSameHostRemovesTheLogin() {
        settings.selectDiscoveredServer(host: serverA, webPort: 9010)

        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    func testPickingTheSameServerAgainKeepsTheLoginAndHTTPS() {
        settings.serverWebUseHTTPS = true
        settings.saveSettings()

        settings.selectDiscoveredServer(host: serverA, webPort: 9000)

        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(keychain.load(for: .primary)?.password, "carry-test-pass")
        XCTAssertTrue(settings.serverWebUseHTTPS)
    }

    func testMovingTheBackupServerRemovesTheBackupLoginOnly() {
        settings.applyLoginCarry(for: .backup, newHost: "192.0.2.21", newWebPort: 9002)
        settings.backupServerHost = "192.0.2.21"
        settings.saveSettings()

        XCTAssertNil(keychain.load(for: .backup))
        XCTAssertEqual(keychain.load(for: .primary)?.username, "carry-test-user")
    }

    // MARK: Advanced Settings

    /// Advanced showed the ACTIVE server's ports and saved them to the
    /// primary. With the backup active, a timeout-only edit must leave the
    /// primary's address, ports and login as they are.
    func testAdvancedTimeoutOnlySaveWithBackupActiveLeavesThePrimaryAlone() {
        settings.currentActiveServer = .backup
        XCTAssertNotEqual(settings.activeServerWebPort, settings.serverWebPort, "precondition: different ports")

        // What AdvancedConfigView loads and saves back unchanged.
        let shownWebPort = settings.serverWebPort
        let shownSlimPort = settings.serverSlimProtoPort
        settings.saveAdvancedSettings(webPort: shownWebPort, slimProtoPort: shownSlimPort, connectionTimeout: 20)

        XCTAssertEqual(settings.connectionTimeout, 20)
        XCTAssertEqual(settings.serverHost, serverA)
        XCTAssertEqual(settings.serverWebPort, 9000)
        XCTAssertEqual(settings.serverSlimProtoPort, 3483)
        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(keychain.load(for: .primary)?.password, "carry-test-pass")
        XCTAssertEqual(settings.backupServerWebPort, 9002)
    }

    func testAdvancedWebPortChangeForgetsThePrimaryLogin() {
        settings.saveAdvancedSettings(webPort: 9010, slimProtoPort: 3483, connectionTimeout: 10)

        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    // MARK: Login bound to its server

    /// The Keychain delete fails when the server changes: after a relaunch
    /// the leftover item must not become the new server's login.
    func testFailedDeleteThenRelaunchDoesNotGiveTheOldLoginToTheNewServer() {
        keychain.failDeletes = true
        settings.selectDiscoveredServer(host: serverB, webPort: 9000)
        XCTAssertNotNil(keychain.load(for: .primary), "precondition: the old item is still in the Keychain")

        settings.loadStoredLogins()   // relaunch, deletes still failing
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertEqual(settings.serverPassword, "")

        keychain.failDeletes = false
        settings.loadStoredLogins()   // next relaunch removes the leftover
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    /// A host that changed without going through the editors (launch
    /// argument, `defaults write`) does not get the stored login either.
    func testHostChangedOutsideTheEditorsDoesNotGetTheStoredLogin() {
        settings.serverHost = serverB

        settings.loadStoredLogins()

        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    /// Upgrade from a version without the endpoint record: the login stays.
    func testUpgradeWithAnExistingLoginKeepsIt() {
        UserDefaults.standard.removeObject(forKey: "ServerLoginEndpoint")
        UserDefaults.standard.removeObject(forKey: "BackupServerLoginEndpoint")

        settings.loadStoredLogins()

        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(settings.serverPassword, "carry-test-pass")
        XCTAssertEqual(settings.backupServerUsername, "carry-test-backup-user")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "ServerLoginEndpoint"), "\(serverA):9000")

        settings.loadStoredLogins()   // and at every later launch
        XCTAssertEqual(settings.serverUsername, "carry-test-user")
    }

    /// GH #146: a locked launch can't read the login. A save on the same
    /// server leaves the item alone and it is read after unlock.
    func testUnreadableKeychainOnTheSameServerKeepsTheLogin() {
        keychain.unreadable = true
        settings.loadStoredLogins()
        XCTAssertEqual(settings.serverUsername, "")

        settings.saveSettings()
        settings.selectDiscoveredServer(host: serverA, webPort: 9000)   // same server again

        keychain.unreadable = false
        XCTAssertEqual(keychain.load(for: .primary)?.password, "carry-test-pass")
        settings.reloadUnreadableCredentials()
        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(settings.serverPassword, "carry-test-pass")
    }

    /// A locked launch, then a different server: the unread item belongs to
    /// the old server and is not adopted after unlock.
    func testUnreadableKeychainThenAnotherServerDoesNotAdoptTheOldLogin() {
        keychain.unreadable = true
        keychain.failDeletes = true   // a locked Keychain may refuse the delete too
        settings.loadStoredLogins()

        settings.selectDiscoveredServer(host: serverB, webPort: 9000)

        keychain.unreadable = false
        keychain.failDeletes = false
        settings.reloadUnreadableCredentials()
        XCTAssertEqual(settings.serverUsername, "")
        settings.loadStoredLogins()   // relaunch
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }
}
