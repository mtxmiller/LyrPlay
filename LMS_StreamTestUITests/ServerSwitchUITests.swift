// File: ServerSwitchUITests.swift
// Changes the server's ports in Settings while the app plays, WITHOUT a
// relaunch, in two steps an outside driver times (bd 92bz.3): the edit is
// saved with the Settings sheet left open (Settings name the new server, the
// socket is still on the old one), then the sheet is closed (the app
// reconnects). The driver plays music, reads the app log and checks the LMS.
//
// Run through scripts/smoke/server_switch.sh, which seeds the app's server
// and passes (TEST_RUNNER_ prefix):
//   LYRPLAY_SWITCH_DIR       a folder for the step files
//   LYRPLAY_SWITCH_WEB_PORT  LYRPLAY_SWITCH_SLIM_PORT   the ports to change to
// Step files: the test writes launched / edited / closed; the driver writes
// edit / close / finish when the test may go on.
import XCTest

final class ServerSwitchUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(env("LYRPLAY_SWITCH_DIR") == nil, "run through scripts/smoke/server_switch.sh")
    }

    override func tearDownWithError() throws {
        app.terminate()
    }

    func testChangeServerPortsWithoutRelaunch() throws {
        app.launchArguments = (env("LYRPLAY_SWITCH_LAUNCH_ARGS") ?? "").split(separator: " ").map(String.init)
        app.launch()
        mark("launched")

        try waitFor("edit", timeout: 600)
        let menu = app.webViews.buttons["Main Menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 20), "Material's menu button not found")
        menu.tap()
        let row = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "LyrPlay Settings")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "LyrPlay Settings row not found")
        row.tap()

        XCTAssertTrue(app.navigationBars.buttons["Done"].waitForExistence(timeout: 15), "Settings did not open")
        // The row is at the end of a lazy list: not in the tree until scrolled to.
        let advanced = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Advanced")).firstMatch
        for _ in 0..<8 where !(advanced.exists && advanced.isHittable) {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.5)
        }
        if !advanced.exists, let dir = env("LYRPLAY_SWITCH_DIR") {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir + "/no-advanced.png"))
            try? app.debugDescription.write(toFile: dir + "/tree.txt", atomically: true, encoding: .utf8)
        }
        XCTAssertTrue(advanced.exists, "Advanced row not found")
        advanced.tap()

        let web = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "9000")).firstMatch
        let slim = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "3483")).firstMatch
        replaceText(in: web, with: env("LYRPLAY_SWITCH_WEB_PORT") ?? "9010")
        replaceText(in: slim, with: env("LYRPLAY_SWITCH_SLIM_PORT") ?? "3490")
        app.navigationBars.buttons["Save"].tap()
        // Saved: back on the Settings list, the sheet still open.
        XCTAssertTrue(app.navigationBars.buttons["Done"].waitForExistence(timeout: 10), "not back on Settings")
        mark("edited")

        try waitFor("close", timeout: 300)
        app.navigationBars.buttons["Done"].tap()
        mark("closed")

        try waitFor("finish", timeout: 600)
    }

    // MARK: - Helpers

    private func env(_ key: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { return nil }
        return value
    }

    private func path(_ step: String) -> String { (env("LYRPLAY_SWITCH_DIR") ?? "") + "/" + step }

    private func mark(_ step: String) {
        FileManager.default.createFile(atPath: path(step), contents: nil)
    }

    private func waitFor(_ step: String, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: path(step)) {
            if Date() > deadline { throw XCTSkip("the driver never wrote '\(step)'") }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func replaceText(in element: XCUIElement, with text: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(element) missing")
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        if let current = element.value as? String, !current.isEmpty, current != element.placeholderValue {
            element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2))
        }
        element.typeText(text)
    }
}
