import XCTest
@testable import LMS_StreamTest

/// LMS sends a player's name with a NUL at its end (Squeezebox2.pm packs 'Z*').
/// The app's own settings are put back afterwards.
final class PlayerNameTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?

    override func setUp() {
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
    }

    override func tearDown() {
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
        settings.loadAtLaunch()
    }

    func testANameSetInLMSIsStoredWithoutItsNUL() {
        SlimProtoCommandHandler().processCommand(SlimProtoCommand(type: "setd", payload: Data([0]) + Data("Küche 2\0".utf8)))
        XCTAssertEqual(settings.playerName, "Küche 2")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "PlayerName"), "Küche 2")
    }

    func testANameStoredWithANULIsCleanedAtLaunch() {
        UserDefaults.standard.set("Kitchen\0", forKey: "PlayerName")
        settings.loadAtLaunch()
        XCTAssertEqual(settings.effectivePlayerName, "Kitchen")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "PlayerName"), "Kitchen")
    }
}
