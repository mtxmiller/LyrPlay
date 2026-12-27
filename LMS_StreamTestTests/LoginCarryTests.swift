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

    @Test func editorIsPrefilledOnlyForASavedServer() {
        #expect(ServerLoginFields.prefill(savedHost: "nas.local", username: "eric", password: "old-secret") == saved)
        #expect(ServerLoginFields.prefill(savedHost: "", username: "eric", password: "old-secret").isEmpty)
        #expect(ServerLoginFields.prefill(savedHost: "  ", username: "eric", password: "old-secret").isEmpty)
    }
}

/// The login + HTTPS part of the three server editors.
struct ServerEditorLoginTests {

    private let https = ServerEditorLogin.Transport(useHTTPS: true, allowSelfSignedCert: true)
    private let plain = ServerEditorLogin.Transport()
    private let savedLogin = ServerLoginFields(username: "eric", password: "old-secret")

    private func saved(webPort: Int = 9000, login: ServerLoginFields? = nil,
                       transport: ServerEditorLogin.Transport? = nil) -> ServerEditorLogin.Saved {
        .init(host: "home.example", webPort: webPort, login: login ?? savedLogin, transport: transport ?? https)
    }

    private func editor() -> ServerEditorLogin { ServerEditorLogin(saved: saved()) }

    @Test func opensWithTheSavedLoginAndTransport() {
        #expect(editor().fields == savedLogin)
        #expect(editor().transport == https)
        #expect(!editor().savedLoginIsSetAside)
    }

    @Test func typingBracketsAroundTheSavedIPv6AddressKeepsTheLogin() {
        var form = ServerEditorLogin(saved: .init(host: "fd00::1", webPort: 9000, login: savedLogin, transport: https))
        for typed in ["", "[", "[fd00::1", "[fd00::1]"] { form.endpointChanged(host: typed, webPort: 9000) }
        #expect(form.fields == savedLogin)
        #expect(form.login(forHost: "[fd00::1]", webPort: 9000) == savedLogin)
    }

    // MARK: B2: login and HTTPS settings travel together

    /// Typed route: "my HTTPS server has a new name" must not turn HTTPS off.
    @Test func typingAnotherAddressEmptiesTheLoginAndLeavesTheToggles() {
        var form = editor()
        form.endpointChanged(host: "other.example", webPort: 9000)
        #expect(form.fields.isEmpty)
        #expect(form.transport == https)
        #expect(form.savedLoginIsSetAside)
    }

    /// Discovery route: the picked server is reported with its plain HTTP port.
    @Test func pickingADiscoveredServerEmptiesTheLoginAndTurnsHTTPSOff() {
        var form = editor()
        form.discoveredServerPicked(host: "other.example", webPort: 9000)
        #expect(form.fields.isEmpty)
        #expect(form.transport == plain)
        #expect(form.savedLoginIsSetAside)

        form.endpointChanged(host: "other.example", webPort: 9000)   // the form's onChange that follows
        #expect(form.transport == plain)
    }

    @Test func pickingTheSavedServerChangesNothing() {
        var form = editor()
        form.discoveredServerPicked(host: "home.example", webPort: 9000)
        #expect(form == editor())
    }

    @Test func pickingAServerWithNoSavedOneStartsWithHTTPSOff() {
        var form = ServerEditorLogin(saved: .init(host: "", webPort: 9000, login: .init(), transport: plain))
        form.transport.useHTTPS = true
        form.discoveredServerPicked(host: "other.example", webPort: 9000)
        #expect(form.transport == plain)
    }

    /// Saved server uses HTTPS + login; pick a discovered one; type the
    /// saved address back: the login returns with HTTPS, not over plain HTTP.
    @Test func typingTheSavedAddressBackAfterAPickRestoresLoginAndHTTPS() {
        var form = editor()
        form.discoveredServerPicked(host: "other.example", webPort: 9000)
        form.endpointChanged(host: "home.example", webPort: 9001)   // still another server
        #expect(form.fields.isEmpty)
        form.endpointChanged(host: "HOME.example ", webPort: 9000)
        #expect(form.fields == savedLogin)
        #expect(form.transport == https)
        #expect(!form.savedLoginIsSetAside)
    }

    @Test func pickingTheSavedServerAgainAfterAnotherPickRestoresLoginAndHTTPS() {
        var form = editor()
        form.discoveredServerPicked(host: "other.example", webPort: 9000)
        form.discoveredServerPicked(host: "home.example", webPort: 9000)
        #expect(form.fields == savedLogin)
        #expect(form.transport == https)
    }

    @Test func typingAwayAndBackRestoresLoginAndHTTPS() {
        var form = editor()
        form.endpointChanged(host: "other.example", webPort: 9000)
        form.endpointChanged(host: "home.example", webPort: 9000)
        #expect(form == editor())
    }

    /// The set-aside login never returns with weaker settings than it was
    /// saved with, also if the toggles were changed for the other server.
    @Test func aRestoredLoginIgnoresTogglesSetForTheOtherServer() {
        for picked in [false, true] {
            var form = ServerEditorLogin(saved: saved(transport: .init(useHTTPS: true, allowSelfSignedCert: false)))
            if picked { form.discoveredServerPicked(host: "other.example", webPort: 9000) }
            else { form.endpointChanged(host: "other.example", webPort: 9000) }
            form.transport = picked ? plain : .init(useHTTPS: true, allowSelfSignedCert: true)
            form.transport.allowSelfSignedCert = true
            form.endpointChanged(host: "home.example", webPort: 9000)
            #expect(form.fields == savedLogin)
            #expect(form.transport == .init(useHTTPS: true, allowSelfSignedCert: false))
        }
    }

    /// A login typed for the other server stays; untouched toggles go back
    /// to the saved server's (after a pick they were off).
    @Test func aLoginTypedMeanwhileStaysAndGetsTheSavedHTTPSSettings() {
        for picked in [false, true] {
            var form = editor()
            if picked { form.discoveredServerPicked(host: "other.example", webPort: 9000) }
            else { form.endpointChanged(host: "other.example", webPort: 9000) }
            form.fields = ServerLoginFields(username: "typed", password: "new")
            form.endpointChanged(host: "home.example", webPort: 9000)
            #expect(form.fields == ServerLoginFields(username: "typed", password: "new"))
            #expect(form.transport == https)
        }
    }

    @Test func aLoginAndTogglesTypedMeanwhileBothStay() {
        for picked in [false, true] {
            var form = editor()
            if picked { form.discoveredServerPicked(host: "other.example", webPort: 9000) }
            else { form.endpointChanged(host: "other.example", webPort: 9000) }
            form.fields = ServerLoginFields(username: "typed", password: "new")
            form.transport = .init(useHTTPS: true, allowSelfSignedCert: false)
            form.endpointChanged(host: "home.example", webPort: 9000)
            #expect(form.fields.username == "typed")
            #expect(form.transport == .init(useHTTPS: true, allowSelfSignedCert: false))
        }
    }

    /// A toggle the user changed before the address changes is kept.
    @Test func aToggleChangedBeforeLeavingIsKept() {
        var form = ServerEditorLogin(saved: saved(transport: plain))
        form.transport.useHTTPS = true
        form.endpointChanged(host: "other.example", webPort: 9000)
        #expect(form.fields.isEmpty)
        #expect(form.transport.useHTTPS)
        form.endpointChanged(host: "home.example", webPort: 9000)
        #expect(form.transport.useHTTPS)
    }

    @Test func withoutASavedServerNothingMoves() {
        var form = ServerEditorLogin(saved: .init(host: "", webPort: 9000, login: savedLogin, transport: plain))
        #expect(form.fields.isEmpty, "a login without a server is not prefilled")
        form.fields = ServerLoginFields(username: "typed", password: "new")
        form.transport.useHTTPS = true
        form.endpointChanged(host: "other.example", webPort: 9000)
        #expect(form.fields.username == "typed")
        #expect(form.transport.useHTTPS)
        #expect(form.login(forHost: "other.example", webPort: 9000).username == "typed")
    }

    // MARK: B1: the saved server changes under an open editor

    @Test func theLoginIsUsedForTheServerItWasFilledInFor() {
        #expect(editor().login(forHost: "home.example", webPort: 9000) == savedLogin)
    }

    /// The web port was changed elsewhere and the editor did not notice.
    @Test func aPrefilledLoginIsNotUsedForAnotherDestination() {
        #expect(editor().login(forHost: "home.example", webPort: 9001).isEmpty)
        #expect(editor().login(forHost: "other.example", webPort: 9000).isEmpty)
    }

    @Test func aLoginTypedForTheDestinationIsUsed() {
        var form = editor()
        form.fields = ServerLoginFields(username: "typed", password: "new")
        #expect(form.login(forHost: "home.example", webPort: 9001).username == "typed")

        form = editor()
        form.endpointChanged(host: "other.example", webPort: 9000)
        form.fields = ServerLoginFields(username: "typed", password: "new")
        #expect(form.login(forHost: "other.example", webPort: 9000).username == "typed")
    }

    /// Advanced (or another window) moved the saved server to another web
    /// port and the manager forgot the login: the editor's prefilled fields
    /// are emptied.
    @Test func anUntouchedEditorFollowsAChangedSavedServer() {
        var form = editor()
        form.savedChanged(to: saved(webPort: 9001, login: ServerLoginFields(), transport: https),
                          formHost: "home.example", formWebPort: 9001)
        #expect(form.fields.isEmpty)
        #expect(!form.savedLoginIsSetAside)
        #expect(form.login(forHost: "home.example", webPort: 9001).isEmpty)
    }

    /// The saved server became another one with its own login while the
    /// form still shows the old address: that login is not shown for it.
    @Test func aNewSavedLoginIsNotShownForTheOldAddress() {
        var form = editor()
        let other = ServerEditorLogin.Saved(host: "other.example", webPort: 9000,
                                            login: ServerLoginFields(username: "bob", password: "pw"), transport: plain)
        form.savedChanged(to: other, formHost: "home.example", formWebPort: 9000)
        #expect(form.fields.isEmpty)
        #expect(form.savedLoginIsSetAside)
        #expect(form.login(forHost: "home.example", webPort: 9000).isEmpty)

        form.endpointChanged(host: "other.example", webPort: 9000)
        #expect(form.fields.username == "bob")
    }

    @Test func whatTheUserTypedSurvivesAChangedSavedServer() {
        var form = editor()
        form.fields = ServerLoginFields(username: "typed", password: "new")
        form.transport = .init(useHTTPS: true, allowSelfSignedCert: false)
        form.savedChanged(to: saved(webPort: 9001, login: ServerLoginFields(), transport: plain),
                          formHost: "home.example", formWebPort: 9001)
        #expect(form.fields.username == "typed")
        #expect(form.transport == .init(useHTTPS: true, allowSelfSignedCert: false))
    }

    /// GH #146: the login is read after a locked launch while the editor
    /// is open and untouched.
    @Test func aLoginReadAfterUnlockFillsAnUntouchedEditor() {
        var form = ServerEditorLogin(saved: saved(login: ServerLoginFields()))
        form.savedChanged(to: saved(), formHost: "home.example", formWebPort: 9000)
        #expect(form.fields == savedLogin)

        var typed = ServerEditorLogin(saved: saved(login: ServerLoginFields()))
        typed.fields = ServerLoginFields(username: "typed", password: "new")
        typed.savedChanged(to: saved(), formHost: "home.example", formWebPort: 9000)
        #expect(typed.fields.username == "typed")
    }

    @Test func anUnchangedSavedServerChangesNothing() {
        var form = editor()
        form.endpointChanged(host: "other.example", webPort: 9000)
        let before = form
        form.savedChanged(to: saved(), formHost: "other.example", formWebPort: 9000)
        #expect(form == before)
    }
}

/// A Keychain under its own service name, so these tests never touch the
/// app's real logins. Can fail deletes and reads like a locked phone.
private final class TestKeychain: KeychainManager {
    var failDeletes = false
    var failSaves = false
    var unreadable = false

    init() { super.init(service: "LyrPlay-LMS-Auth-UnitTests") }

    @discardableResult
    override func save(username: String, password: String, for serverKey: ServerKey, endpoint: String? = nil) -> Bool {
        failSaves ? false : super.save(username: username, password: password, for: serverKey, endpoint: endpoint)
    }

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
    private var lockedAwayDefaults: [String: Any]?
    private var launchesImitated = false
    private var protectedDataCheck: (() -> Bool)?
    private var snapshot: Snapshot?
    private var realPrimary: (username: String, password: String)?
    private var realBackup: (username: String, password: String)?

    private let serverA = "192.0.2.10"   // documentation addresses
    private let serverB = "192.0.2.11"

    /// Copy of the app's defaults while a test runs, for `setUp` to put back
    /// if the run dies before `tearDown`.
    private let defaultsBackup = FileManager.default.temporaryDirectory
        .appendingPathComponent("LoginCarryKeychainTests-defaults.plist")

    override func setUp() {
        super.setUp()
        // A run that died mid-test left the test servers in the app's
        // defaults: put back the copy it made before changing them.
        if let leftover = NSDictionary(contentsOf: defaultsBackup) as? [String: Any] {
            UserDefaults.standard.setPersistentDomain(leftover, forName: bundleID)
            let defaults = UserDefaults.standard
            settings.serverHost = defaults.string(forKey: "ServerHost") ?? ""
            settings.serverWebPort = defaults.object(forKey: "ServerWebPort") as? Int ?? 9000
            settings.serverSlimProtoPort = defaults.object(forKey: "ServerSlimProtoPort") as? Int ?? 3483
            settings.serverWebUseHTTPS = defaults.bool(forKey: "ServerWebUseHTTPS")
            settings.serverAllowSelfSignedCert = defaults.bool(forKey: "ServerAllowSelfSignedCert")
            settings.backupServerHost = defaults.string(forKey: "BackupServerHost") ?? ""
            settings.backupServerWebPort = defaults.object(forKey: "BackupServerWebPort") as? Int ?? 9000
            settings.backupServerSlimProtoPort = defaults.object(forKey: "BackupServerSlimProtoPort") as? Int ?? 3483
            settings.connectionTimeout = defaults.object(forKey: "ConnectionTimeout") as? TimeInterval ?? 10
            settings.currentActiveServer = defaults.integer(forKey: "CurrentActiveServer") == 1 ? .backup : .primary
        }
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        ((savedDefaults ?? [:]) as NSDictionary).write(to: defaultsBackup, atomically: true)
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
        protectedDataCheck = settings.isProtectedDataAvailable
        settings.isProtectedDataAvailable = { true }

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
        keychain.failSaves = false
        keychain.unreadable = false
        keychain.delete(for: .primary)
        keychain.delete(for: .backup)
        settings.isProtectedDataAvailable = { true }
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
        try? FileManager.default.removeItem(at: defaultsBackup)
        if let protectedDataCheck { settings.isProtectedDataAvailable = protectedDataCheck }
        // Tests that imitate a launch replace all settings in memory: read
        // the app's own back, as its launch did.
        if launchesImitated {
            launchesImitated = false
            settings.loadAtLaunch()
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

    // MARK: Saved server changed under an open editor

    /// Server Config is open with the login prefilled; the web port is
    /// changed elsewhere (Advanced in another window). Test Connection goes
    /// to the new port and Save binds to it: neither may use the old login.
    @MainActor   // settings are published to the running app's views
    func testEditorOpenWhileTheWebPortChangesSendsAndSavesNoLogin() async {
        URLProtocol.registerClass(HeaderCapture.self)
        defer { URLProtocol.unregisterClass(HeaderCapture.self) }
        settings.applyLoginCarry(for: .primary, newHost: HeaderCapture.host, newWebPort: 9000)
        settings.serverHost = HeaderCapture.host
        settings.serverUsername = "carry-test-user"
        settings.serverPassword = "carry-test-pass"
        settings.saveSettings()

        // The editor opens (ServerConfigView.onAppear) and stays as it is.
        let editor = ServerEditorLogin(saved: .primary(settings))
        let typedHost = settings.serverHost
        XCTAssertEqual(editor.fields.username, "carry-test-user", "precondition: prefilled")

        // Control: on the unchanged server the prefilled login is sent.
        func testConnectionAsTheEditorDoes() async {
            let webPort = settings.serverWebPort
            let fields = editor.login(forHost: typedHost, webPort: webPort)
            HeaderCapture.reset()
            _ = await settings.testConnection(
                host: typedHost, webPort: webPort, slimProtoPort: settings.serverSlimProtoPort,
                webUseHTTPS: editor.transport.useHTTPS, allowSelfSignedCert: false,
                authHeader: SettingsManager.generateAuthHeader(username: fields.username, password: fields.password))
        }
        await testConnectionAsTheEditorDoes()
        XCTAssertNotNil(HeaderCapture.authorization, "control: same server, login sent")

        settings.saveAdvancedSettings(webPort: 9001, slimProtoPort: 3483, connectionTimeout: 10)   // elsewhere

        await testConnectionAsTheEditorDoes()
        XCTAssertEqual(HeaderCapture.requests, 1, "precondition: the test request was captured")
        XCTAssertNil(HeaderCapture.authorization, "the old login does not go to the new port")

        // Save, as ServerConfigView.validateAndSave does.
        let fields = editor.login(forHost: typedHost, webPort: settings.serverWebPort)
        settings.applyLoginCarry(for: .primary, newHost: typedHost, newWebPort: settings.serverWebPort)
        settings.serverHost = typedHost
        settings.serverUsername = fields.username
        settings.serverPassword = fields.password
        settings.saveSettings()
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary), "the old login is not bound to the new port")
    }

    // MARK: Advanced Settings

    /// Advanced showed the ACTIVE server's ports and saved them to the
    /// primary. With the backup active, a timeout-only edit must leave the
    /// primary's address, ports and login as they are.
    func testAdvancedTimeoutOnlySaveWithBackupActiveLeavesThePrimaryAlone() {
        settings.currentActiveServer = .backup
        XCTAssertNotEqual(settings.activeServerWebPort, settings.serverWebPort, "precondition: different ports")

        // AdvancedConfigView loads `advancedPorts` and saves them back unchanged.
        let shown = settings.advancedPorts
        settings.saveAdvancedSettings(webPort: shown.webPort, slimProtoPort: shown.slimProtoPort, connectionTimeout: 20)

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

    private func endpoint(of slot: KeychainManager.ServerKey) -> String? {
        if case let .found(_, _, endpoint) = keychain.loadResult(for: slot) { return endpoint }
        return nil
    }

    func testTheServerIsStoredOnTheKeychainItem() {
        XCTAssertEqual(endpoint(of: .primary), "\(serverA):9000")
        XCTAssertEqual(endpoint(of: .backup), "192.0.2.20:9002")
    }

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

    /// Same, for an item from an older version (no server stored on it):
    /// it must not be adopted for the new server after the failed delete.
    func testFailedDeleteOfALegacyItemThenRelaunchDoesNotAdoptIt() {
        keychain.delete(for: .primary)
        keychain.save(username: "carry-test-user", password: "carry-test-pass", for: .primary)   // no endpoint
        keychain.failDeletes = true
        settings.selectDiscoveredServer(host: serverB, webPort: 9000)

        settings.loadStoredLogins()
        XCTAssertEqual(settings.serverUsername, "")

        keychain.failDeletes = false
        settings.loadStoredLogins()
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

    /// Upgrade from a version that stored no server on the item: the login
    /// stays and the item gets the current server.
    func testUpgradeWithAnExistingLoginKeepsIt() {
        for slot in [KeychainManager.ServerKey.primary, .backup] { keychain.delete(for: slot) }
        keychain.save(username: "carry-test-user", password: "carry-test-pass", for: .primary)
        keychain.save(username: "carry-test-backup-user", password: "carry-test-backup-pass", for: .backup)
        XCTAssertNil(endpoint(of: .primary), "precondition: legacy item")

        settings.loadStoredLogins()

        XCTAssertEqual(settings.serverUsername, "carry-test-user")
        XCTAssertEqual(settings.serverPassword, "carry-test-pass")
        XCTAssertEqual(settings.backupServerUsername, "carry-test-backup-user")
        XCTAssertEqual(endpoint(of: .primary), "\(serverA):9000")

        settings.loadStoredLogins()   // and at every later launch
        XCTAssertEqual(settings.serverUsername, "carry-test-user")
    }

    /// TestFlight downgrade: an older build deletes and re-adds the item
    /// (no server on it). Back on this build it is adopted, not deleted.
    func testItemRewrittenByAnOlderBuildIsAdopted() {
        keychain.delete(for: .primary)
        keychain.save(username: "older-build-user", password: "older-build-pass", for: .primary)

        settings.loadStoredLogins()

        XCTAssertEqual(settings.serverUsername, "older-build-user")
        XCTAssertEqual(keychain.load(for: .primary)?.password, "older-build-pass")
        XCTAssertEqual(endpoint(of: .primary), "\(serverA):9000")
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
        // Whoever waited for a login (the server's identity, refused with a
        // 401 while locked) is told, as when one is saved in Settings.
        let told = expectation(forNotification: .serverLoginChanged, object: nil)
        settings.reloadUnreadableCredentials()
        wait(for: [told], timeout: 1)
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

    /// The server changes and the Keychain refuses to store the new login:
    /// the old server's item (from an older version, no server on it) must
    /// not be adopted for the new server at the next launch.
    func testFailedSaveForANewServerDoesNotLeaveTheOldLoginToAdopt() {
        keychain.delete(for: .primary)
        keychain.save(username: "carry-test-user", password: "carry-test-pass", for: .primary)   // no endpoint
        keychain.failSaves = true

        settings.applyLoginCarry(for: .primary, newHost: serverB, newWebPort: 9000)
        settings.serverHost = serverB
        settings.serverUsername = "b-user"
        settings.serverPassword = "b-pass"
        settings.saveSettings()
        XCTAssertEqual(keychain.load(for: .primary)?.username, "carry-test-user", "precondition: the old item is still there")

        keychain.failSaves = false
        settings.loadStoredLogins()   // relaunch
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    // MARK: Launch before the first unlock

    /// Call before `loadAtLaunch()`. The stored settings say "not set up",
    /// so the running app's views don't start a connection at each
    /// imitated launch.
    private func imitateLaunches() {
        launchesImitated = true
        settings.isConfigured = false
        UserDefaults.standard.set(false, forKey: "IsConfigured")
    }

    /// Imitates the device before its first unlock: the app's defaults read
    /// as empty and the Keychain can't be read.
    private func lockBeforeFirstUnlock() {
        imitateLaunches()
        lockedAwayDefaults = UserDefaults.standard.persistentDomain(forName: bundleID) ?? [:]
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        settings.isProtectedDataAvailable = { false }
        keychain.unreadable = true
    }

    /// The first unlock: the stored defaults are readable again. Anything
    /// written while locked lies on top, as a write then replaces what was
    /// stored.
    private func firstUnlock() {
        var domain = lockedAwayDefaults ?? [:]
        for (key, value) in UserDefaults.standard.persistentDomain(forName: bundleID) ?? [:] { domain[key] = value }
        UserDefaults.standard.setPersistentDomain(domain, forName: bundleID)
        lockedAwayDefaults = nil
        settings.isProtectedDataAvailable = { true }
        keychain.unreadable = false
    }

    private func assertBothServersAndLoginsIntact(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
        let stored = UserDefaults.standard
        XCTAssertEqual(stored.string(forKey: "ServerHost"), serverA, "\(step): stored primary host", file: file, line: line)
        XCTAssertEqual(stored.string(forKey: "BackupServerHost"), "192.0.2.20", "\(step): stored backup host", file: file, line: line)
        XCTAssertEqual(stored.integer(forKey: "BackupServerWebPort"), 9002, "\(step)", file: file, line: line)
        XCTAssertEqual(settings.serverHost, serverA, step, file: file, line: line)
        XCTAssertEqual(settings.backupServerHost, "192.0.2.20", step, file: file, line: line)
        XCTAssertEqual(settings.serverUsername, "carry-test-user", step, file: file, line: line)
        XCTAssertEqual(settings.serverPassword, "carry-test-pass", step, file: file, line: line)
        XCTAssertEqual(settings.backupServerUsername, "carry-test-backup-user", step, file: file, line: line)
        XCTAssertEqual(settings.backupServerPassword, "carry-test-backup-pass", step, file: file, line: line)
        XCTAssertEqual(keychain.load(for: .primary)?.password, "carry-test-pass", step, file: file, line: line)
        XCTAssertEqual(keychain.load(for: .backup)?.password, "carry-test-backup-pass", step, file: file, line: line)
    }

    /// Launch before the first unlock (neither the addresses nor the logins
    /// can be read), a save in that state, the unlock, then two more
    /// launches that read what is stored. Addresses and logins of both
    /// servers must survive.
    @MainActor   // settings are published to the running app's views
    private func runLaunchBeforeFirstUnlock(legacyItems: Bool, unlockSeenByThisProcess: Bool) {
        if legacyItems {   // from a version that stored no server on the item
            for slot in [KeychainManager.ServerKey.primary, .backup] { keychain.delete(for: slot) }
            keychain.save(username: "carry-test-user", password: "carry-test-pass", for: .primary)
            keychain.save(username: "carry-test-backup-user", password: "carry-test-backup-pass", for: .backup)
        }
        lockBeforeFirstUnlock()
        settings.loadAtLaunch()   // launch 1
        XCTAssertTrue(settings.settingsStoreUnreadable)
        XCTAssertEqual(settings.serverHost, "")
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertEqual(settings.backupServerUsername, "")
        settings.saveSettings()   // any later save
        settings.switchToPrimaryServer()
        XCTAssertNil(UserDefaults.standard.persistentDomain(forName: bundleID)?["ServerHost"], "nothing is written while unreadable")
        XCTAssertNil(UserDefaults.standard.persistentDomain(forName: bundleID)?["CurrentActiveServer"])

        firstUnlock()
        if unlockSeenByThisProcess {
            let told = expectation(forNotification: .serverLoginChanged, object: nil)
            settings.reloadUnreadableCredentials()   // protectedDataDidBecomeAvailable / app to the front
            wait(for: [told], timeout: 1)
            XCTAssertFalse(settings.settingsStoreUnreadable)
            assertBothServersAndLoginsIntact("after unlock")
            // Entering the same address again is the same server.
            XCTAssertEqual(settings.applyLoginCarry(for: .primary, newHost: serverA, newWebPort: 9000), .keep)
        }

        settings.loadAtLaunch()   // launch 2
        XCTAssertFalse(settings.settingsStoreUnreadable)
        assertBothServersAndLoginsIntact("launch 2")
        settings.loadAtLaunch()   // launch 3
        assertBothServersAndLoginsIntact("launch 3")
    }

    @MainActor
    func testLaunchBeforeFirstUnlockKeepsAddressesAndLogins() {
        runLaunchBeforeFirstUnlock(legacyItems: false, unlockSeenByThisProcess: true)
    }

    @MainActor
    func testLaunchBeforeFirstUnlockKeepsLoginsFromAnOlderVersion() {
        runLaunchBeforeFirstUnlock(legacyItems: true, unlockSeenByThisProcess: true)
    }

    /// The process ends before it sees the unlock.
    @MainActor
    func testLaunchBeforeFirstUnlockThenRelaunchKeepsAddressesAndLogins() {
        runLaunchBeforeFirstUnlock(legacyItems: false, unlockSeenByThisProcess: false)
        runLaunchBeforeFirstUnlock(legacyItems: true, unlockSeenByThisProcess: false)
    }

    /// GH #146: locked after the first unlock (CarPlay). The defaults read
    /// fine, only the Keychain doesn't. Unchanged: settings are saved, the
    /// login is read after unlock.
    @MainActor
    func testLockedLaunchWithReadableSettingsIsNotTheUnreadableState() {
        imitateLaunches()
        settings.isProtectedDataAvailable = { false }
        keychain.unreadable = true
        settings.loadAtLaunch()

        XCTAssertFalse(settings.settingsStoreUnreadable)
        XCTAssertEqual(settings.serverHost, serverA)
        XCTAssertEqual(settings.serverUsername, "")
        settings.connectionTimeout = 21
        settings.saveSettings()
        XCTAssertEqual(UserDefaults.standard.double(forKey: "ConnectionTimeout"), 21, "saves go through")

        settings.isProtectedDataAvailable = { true }
        keychain.unreadable = false
        settings.reloadUnreadableCredentials()
        assertBothServersAndLoginsIntact("after unlock")
    }

    /// A new install started while locked: nothing stored, nothing written,
    /// and an ordinary first run after the unlock.
    @MainActor
    func testFreshInstallLaunchedBeforeFirstUnlockIsAFirstRunAfterUnlock() {
        for slot in [KeychainManager.ServerKey.primary, .backup] { keychain.delete(for: slot) }
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        lockBeforeFirstUnlock()
        settings.loadAtLaunch()
        XCTAssertTrue(settings.settingsStoreUnreadable)
        XCTAssertNil(UserDefaults.standard.persistentDomain(forName: bundleID)?["SettingsVersion"])

        firstUnlock()
        settings.reloadUnreadableCredentials()
        XCTAssertFalse(settings.settingsStoreUnreadable)
        XCTAssertFalse(settings.isConfigured)
        XCTAssertEqual(settings.serverHost, "")
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertFalse(settings.playerMACAddress.isEmpty)
        XCTAssertNotNil(UserDefaults.standard.persistentDomain(forName: bundleID)?["SettingsVersion"], "saved as on any first run")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "PlayerMACAddress"), settings.playerMACAddress)
    }

    /// Reinstall: empty defaults, readable Keychain with the old logins.
    /// They are orphans and still go (round 2).
    @MainActor
    func testReinstallOrphansAreStillDiscarded() {
        imitateLaunches()
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        settings.loadAtLaunch()

        XCTAssertFalse(settings.settingsStoreUnreadable)
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertEqual(settings.backupServerUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
        XCTAssertNil(keychain.load(for: .backup))
    }

    /// Unreadable at launch with settings that do read and have no host:
    /// left alone at the read after unlock, and gone at the next launch.
    func testLoginUnreadableAtLaunchIsDeletedByTheNextLaunchWithoutAHost() {
        settings.serverHost = ""
        keychain.unreadable = true
        settings.loadStoredLogins()
        keychain.unreadable = false
        settings.reloadUnreadableCredentials()
        XCTAssertEqual(settings.serverUsername, "", "never loaded for a slot without a host")
        XCTAssertEqual(keychain.load(for: .primary)?.password, "carry-test-pass", "and not deleted at that read")

        settings.loadStoredLogins()   // next launch, host still empty
        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertNil(keychain.load(for: .primary))
    }

    // MARK: Orphaned login (slot without a saved host)

    /// The Keychain outlived a reinstall: it holds a login for the old
    /// server, the slot has no host. Runs the whole path for one slot:
    /// not loaded → editor not prefilled → Test Connection to a newly typed
    /// address sends no Authorization header → Save stores only what the
    /// user typed (nothing).
    @MainActor   // settings are published to the running app's views
    private func runOrphanScenario(_ server: SettingsManager.ServerType, withEndpoint: Bool) async {
        let slot: KeychainManager.ServerKey = server == .primary ? .primary : .backup
        keychain.delete(for: slot)
        keychain.save(username: "orphan-user", password: "orphan-pass", for: slot,
                      endpoint: withEndpoint ? "192.0.2.99:9000" : nil)
        if server == .primary { settings.serverHost = "" } else { settings.backupServerHost = "" }

        settings.loadStoredLogins()   // launch after the reinstall

        let savedUsername = server == .primary ? settings.serverUsername : settings.backupServerUsername
        let savedPassword = server == .primary ? settings.serverPassword : settings.backupServerPassword
        XCTAssertEqual(savedUsername, "", "an orphan is not loaded")
        XCTAssertEqual(savedPassword, "")
        XCTAssertNil(keychain.load(for: slot), "and is deleted")

        // The editor opens and the user types server B.
        let savedHost = server == .primary ? settings.serverHost : settings.backupServerHost
        var fields = ServerLoginFields.prefill(savedHost: savedHost, username: savedUsername, password: savedPassword)
        XCTAssertTrue(fields.isEmpty, "the editor is not prefilled")
        fields = ServerLoginFields.endpointChanged(fields: fields, stash: nil, savedHost: savedHost, savedWebPort: 9000,
                                                   host: HeaderCapture.host, webPort: 9000).fields

        // Test Connection, as the editors call it.
        HeaderCapture.reset()
        _ = await settings.testConnection(
            host: HeaderCapture.host, webPort: 9000, slimProtoPort: 3483, webUseHTTPS: false, allowSelfSignedCert: false,
            authHeader: SettingsManager.generateAuthHeader(username: fields.username, password: fields.password))
        XCTAssertEqual(HeaderCapture.requests, 1, "precondition: the test request was captured")
        XCTAssertNil(HeaderCapture.authorization, "no login goes to the newly typed address")

        // Save, as the editors do.
        settings.applyLoginCarry(for: server, newHost: HeaderCapture.host, newWebPort: 9000)
        if server == .primary {
            settings.serverHost = HeaderCapture.host
            settings.serverWebPort = 9000
            settings.serverUsername = fields.username
            settings.serverPassword = fields.password
        } else {
            settings.backupServerHost = HeaderCapture.host
            settings.backupServerWebPort = 9000
            settings.backupServerUsername = fields.username
            settings.backupServerPassword = fields.password
        }
        settings.saveSettings()
        XCTAssertNil(keychain.load(for: slot), "Save stores only what the user typed")

        settings.loadStoredLogins()   // and nothing comes back at the next launch
        XCTAssertEqual(server == .primary ? settings.serverUsername : settings.backupServerUsername, "")
    }

    @MainActor   // settings are published to the running app's views
    func testOrphanedBackupLoginNeverReachesANewServer() async {
        URLProtocol.registerClass(HeaderCapture.self)
        defer { URLProtocol.unregisterClass(HeaderCapture.self) }
        await runOrphanScenario(.backup, withEndpoint: false)
        await runOrphanScenario(.backup, withEndpoint: true)
        XCTAssertEqual(keychain.load(for: .primary)?.username, "carry-test-user", "the other slot is untouched")
    }

    @MainActor   // settings are published to the running app's views
    func testOrphanedPrimaryLoginNeverReachesANewServer() async {
        URLProtocol.registerClass(HeaderCapture.self)
        defer { URLProtocol.unregisterClass(HeaderCapture.self) }
        await runOrphanScenario(.primary, withEndpoint: false)
        await runOrphanScenario(.primary, withEndpoint: true)
        XCTAssertEqual(keychain.load(for: .backup)?.username, "carry-test-backup-user", "the other slot is untouched")
    }

    /// Control for the two tests above: a typed login does reach the capture.
    @MainActor   // settings are published to the running app's views
    func testConnectionTestSendsATypedLogin() async {
        URLProtocol.registerClass(HeaderCapture.self)
        defer { URLProtocol.unregisterClass(HeaderCapture.self) }
        HeaderCapture.reset()
        _ = await settings.testConnection(
            host: HeaderCapture.host, webPort: 9000, slimProtoPort: 3483, webUseHTTPS: false, allowSelfSignedCert: false,
            authHeader: SettingsManager.generateAuthHeader(username: "typed", password: "pw"))
        XCTAssertEqual(HeaderCapture.authorization, "Basic " + Data("typed:pw".utf8).base64EncodedString())
    }

    /// The orphan can't be deleted (Keychain error): still not loaded, and
    /// not adopted once a host is saved for the slot.
    func testOrphanThatCannotBeDeletedIsNotAdoptedForTheNextHost() {
        keychain.delete(for: .backup)
        keychain.save(username: "orphan-user", password: "orphan-pass", for: .backup)   // legacy, no endpoint
        settings.backupServerHost = ""
        keychain.failDeletes = true

        settings.loadStoredLogins()
        XCTAssertEqual(settings.backupServerUsername, "")

        // Host B saved without a login; the delete keeps failing.
        settings.applyLoginCarry(for: .backup, newHost: serverB, newWebPort: 9002)
        settings.backupServerHost = serverB
        settings.saveSettings()
        settings.loadStoredLogins()   // relaunch
        XCTAssertEqual(settings.backupServerUsername, "")

        keychain.failDeletes = false
        settings.loadStoredLogins()
        XCTAssertEqual(settings.backupServerUsername, "")
        XCTAssertNil(keychain.load(for: .backup))
    }

    /// The orphan can't be read at launch (locked): it is left alone
    /// (GH #146), and after unlock it is deleted, not adopted for a host
    /// that was written meanwhile.
    func testUnreadableOrphanIsNotAdoptedAfterUnlock() {
        keychain.delete(for: .backup)
        keychain.save(username: "orphan-user", password: "orphan-pass", for: .backup)   // legacy, no endpoint
        settings.backupServerHost = ""
        keychain.unreadable = true

        settings.loadStoredLogins()
        settings.saveSettings()
        keychain.unreadable = false
        XCTAssertNotNil(keychain.load(for: .backup), "left alone while unreadable")

        keychain.unreadable = true
        settings.backupServerHost = serverB   // written without the editors (as tvOS commit does)
        settings.saveSettings()
        keychain.unreadable = false
        settings.reloadUnreadableCredentials()   // unlock

        XCTAssertEqual(settings.backupServerUsername, "")
        XCTAssertNil(keychain.load(for: .backup))
    }
}

/// Answers requests to one documentation address with HTTP 500 (so
/// `testConnection` stops after the web check) and keeps their
/// Authorization header.
private final class HeaderCapture: URLProtocol {
    static let host = "192.0.2.50"
    private static let lock = NSLock()
    private static var _requests = 0
    private static var _authorization: String?

    static var requests: Int { lock.lock(); defer { lock.unlock() }; return _requests }
    static var authorization: String? { lock.lock(); defer { lock.unlock() }; return _authorization }
    static func reset() { lock.lock(); _requests = 0; _authorization = nil; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._requests += 1
        Self._authorization = request.value(forHTTPHeaderField: "Authorization")
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
