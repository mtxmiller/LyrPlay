import Testing
import XCTest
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

    @Test func anIPv6AddressWithBracketsIsTheSameServer() {
        #expect(SettingsManager.loginCarry(savedHost: "fd00::1", savedWebPort: 9000,
                                           newHost: "[FD00::1]", newWebPort: 9000) == .keep)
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
    @Test func settingsStoreIsUnreadableOnlyBeforeTheFirstUnlock() {
        func unreadable(_ available: Bool, host: Bool, markers: Bool) -> Bool {
            SettingsManager.settingsStoreLooksUnreadable(protectedDataAvailable: available, hasHost: host, hasLaunchMarkers: markers)
        }
        #expect(unreadable(false, host: false, markers: false))    // before the first unlock
        #expect(!unreadable(true, host: false, markers: false))    // fresh install or reinstall, unlocked
        #expect(!unreadable(false, host: true, markers: true))     // locked later (GH #146): defaults read fine
        #expect(!unreadable(false, host: false, markers: true))    // locked later, never configured or reset
        #expect(!unreadable(false, host: true, markers: false))
    }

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

/// A Keychain under its own service name, so these tests never touch the
/// app's real logins. Can fail deletes and reads like a locked Apple TV.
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

/// tvOS saves a picked server through `ServerSetup.commit` (discovery,
/// manual entry, sign-in). Runs on the shared SettingsManager with a test
/// Keychain; the app's defaults and in-memory settings are put back.
@MainActor
final class ServerSetupCommitLoginTests: XCTestCase {

    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private let settings = SettingsManager.shared
    private let keychain = TestKeychain()
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, webPort: Int, slimPort: Int, username: String, password: String)?

    private let serverA = "192.0.2.10"   // documentation addresses
    private let serverB = "192.0.2.11"

    /// Copy of the app's defaults while a test runs, for `setUp` to put back
    /// if the run dies before `tearDown`.
    private let defaultsBackup = FileManager.default.temporaryDirectory
        .appendingPathComponent("ServerSetupCommitLoginTests-defaults.plist")

    override func setUp() async throws {
        if let leftover = NSDictionary(contentsOf: defaultsBackup) as? [String: Any] {
            UserDefaults.standard.setPersistentDomain(leftover, forName: bundleID)
            let defaults = UserDefaults.standard
            settings.serverHost = defaults.string(forKey: "ServerHost") ?? ""
            settings.serverWebPort = defaults.object(forKey: "ServerWebPort") as? Int ?? 9000
            settings.serverSlimProtoPort = defaults.object(forKey: "ServerSlimProtoPort") as? Int ?? 3483
        }
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        ((savedDefaults ?? [:]) as NSDictionary).write(to: defaultsBackup, atomically: true)
        saved = (settings.serverHost, settings.serverWebPort, settings.serverSlimProtoPort,
                 settings.serverUsername, settings.serverPassword)

        keychain.delete(for: .primary)
        settings.keychain = keychain
        settings.serverHost = serverA
        settings.serverWebPort = 9000
        settings.serverSlimProtoPort = 3483
        settings.serverUsername = ""
        settings.serverPassword = ""
        // A login for server A from a version that stored no server on it.
        keychain.save(username: "carry-test-user", password: "carry-test-pass", for: .primary)
    }

    override func tearDown() async throws {
        keychain.failDeletes = false
        keychain.unreadable = false
        keychain.delete(for: .primary)
        settings.loadStoredLogins()
        settings.keychain = KeychainManager.shared
        if let saved {
            settings.serverHost = saved.host
            settings.serverWebPort = saved.webPort
            settings.serverSlimProtoPort = saved.slimPort
            settings.serverUsername = saved.username
            settings.serverPassword = saved.password
        }
        if let savedDefaults {
            UserDefaults.standard.setPersistentDomain(savedDefaults, forName: bundleID)
        }
        try? FileManager.default.removeItem(at: defaultsBackup)
    }

    /// The Apple TV started locked: the login for A can't be read. The user
    /// picks server B (no password). After unlock, A's login must not come
    /// back as B's.
    func testCommitToAnotherServerDoesNotAdoptAnUnreadLogin() {
        keychain.unreadable = true
        settings.loadStoredLogins()

        ServerSetup.commit(host: serverB, port: 9000, username: "", password: "", settings: settings, onComplete: {})

        keychain.unreadable = false
        settings.reloadUnreadableCredentials()   // unlock
        XCTAssertEqual(settings.serverHost, serverB)
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertEqual(settings.serverPassword, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    /// Same, and the locked Keychain refuses the delete too; the app is
    /// restarted before it reads the item again.
    func testCommitToAnotherServerWithAFailedDeleteThenRelaunch() {
        keychain.unreadable = true
        keychain.failDeletes = true
        settings.loadStoredLogins()

        ServerSetup.commit(host: serverB, port: 9000, username: "", password: "", settings: settings, onComplete: {})
        keychain.unreadable = false
        XCTAssertNotNil(keychain.load(for: .primary), "precondition: the old item is still in the Keychain")

        settings.loadStoredLogins()   // relaunch, deletes still failing
        XCTAssertEqual(settings.serverUsername, "")
        keychain.failDeletes = false
        settings.loadStoredLogins()   // next relaunch removes it
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    /// Picking the saved server again keeps its login, read or not yet read.
    func testCommitToTheSameServerKeepsTheLogin() {
        settings.loadStoredLogins()
        var login = ServerSetup.savedLogin(for: serverA, port: 9000, settings: settings)
        XCTAssertEqual(login.username, "carry-test-user")
        ServerSetup.commit(host: serverA, port: 9000, username: login.username, password: login.password,
                           settings: settings, onComplete: {})
        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(keychain.load(for: .primary)?.password, "carry-test-pass")

        keychain.unreadable = true
        settings.loadStoredLogins()   // locked launch
        login = ServerSetup.savedLogin(for: serverA, port: 9000, settings: settings)
        ServerSetup.commit(host: serverA, port: 9000, username: login.username, password: login.password,
                           settings: settings, onComplete: {})
        keychain.unreadable = false
        settings.reloadUnreadableCredentials()   // unlock
        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(settings.serverPassword, "carry-test-pass")
    }
}
