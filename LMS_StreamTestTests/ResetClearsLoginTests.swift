import XCTest
@testable import LMS_StreamTest

/// bd c7gl: Reset All Settings must remove both server logins from the
/// Keychain, not only the server addresses.
///
/// Runs resetConfiguration() on the shared SettingsManager (the app's real
/// settings in the test host), so the app's defaults and logins are put back
/// afterwards. No other iOS unit test reads SettingsManager.shared.
final class ResetClearsLoginTests: XCTestCase {

    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var savedPrimary: (username: String, password: String)?
    private var savedBackup: (username: String, password: String)?

    override func setUp() {
        super.setUp()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        savedPrimary = KeychainManager.shared.load(for: .primary)
        savedBackup = KeychainManager.shared.load(for: .backup)
    }

    override func tearDown() {
        let settings = SettingsManager.shared
        if let savedDefaults {
            UserDefaults.standard.setPersistentDomain(savedDefaults, forName: bundleID)
        }
        settings.serverUsername = savedPrimary?.username ?? ""
        settings.serverPassword = savedPrimary?.password ?? ""
        settings.backupServerUsername = savedBackup?.username ?? ""
        settings.backupServerPassword = savedBackup?.password ?? ""
        for (key, saved) in [(KeychainManager.ServerKey.primary, savedPrimary), (.backup, savedBackup)] {
            if let saved {
                _ = KeychainManager.shared.save(username: saved.username, password: saved.password, for: key)
            } else {
                _ = KeychainManager.shared.delete(for: key)
            }
        }
        settings.loadAtLaunch()   // the reset emptied the settings in memory: read the app's own back
        super.tearDown()
    }

    func testResetRemovesBothLoginsFromKeychain() {
        let settings = SettingsManager.shared
        settings.serverUsername = "reset-test-user"
        settings.serverPassword = "reset-test-pass"
        settings.backupServerUsername = "reset-test-backup-user"
        settings.backupServerPassword = "reset-test-backup-pass"
        settings.saveSettings()
        XCTAssertNotNil(KeychainManager.shared.load(for: .primary), "precondition: primary login saved")
        XCTAssertNotNil(KeychainManager.shared.load(for: .backup), "precondition: backup login saved")

        settings.resetConfiguration()

        XCTAssertEqual(settings.serverUsername, "")
        XCTAssertEqual(settings.serverPassword, "")
        XCTAssertEqual(settings.backupServerUsername, "")
        XCTAssertEqual(settings.backupServerPassword, "")
        XCTAssertNil(KeychainManager.shared.load(for: .primary))
        XCTAssertNil(KeychainManager.shared.load(for: .backup))
    }
}
