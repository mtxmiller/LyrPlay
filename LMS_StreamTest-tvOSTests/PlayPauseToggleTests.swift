import XCTest
@testable import LMS_StreamTest_tvOS

/// The first press of Play/Pause does the opposite of what is heard, whoever
/// paused the music. Uses the local servers of ResetEndsSessionTests; the
/// settings are changed in memory only and put back.
final class PlayPauseToggleTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)?
    private var savedDefaults: [String: Any]?
    private var slim: SlimServer!
    private var web: WebServer!
    private var coordinator: SlimProtoCoordinator!

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        slim = try SlimServer()
        web = try WebServer()
        web.respond { body in
            body.contains(#""status""#) ? (200, #"{"result":{"mode":"pause","player_connected":1}}"#) : nil
        }
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = slim.port
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false

        coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(coordinator)
        coordinator.endSessionForReset()   // whatever the host was doing
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { self.slim.connectionCount == 1 && self.coordinator.isConnected }, "precondition: connected")
        slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive }, "precondition: the connection is live")

        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(waitForState("Playing"), "precondition: playing (\(AudioManager.shared.getPlayerState()))")
    }

    override func tearDown() {
        AudioManager.shared.stop()
        AudioManager.shared.slimClient?.endSessionForReset()
        slim?.stop()
        web?.stop()
        if let saved {
            settings.serverHost = saved.host
            settings.serverSlimProtoPort = saved.slimPort
            settings.serverWebPort = saved.webPort
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
        }
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
        super.tearDown()
    }

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func waitForState(_ state: String) -> Bool {
        runMain(upTo: 8) { AudioManager.shared.getPlayerState() == state }
    }

    private func assertThePressPlays(file: StaticString = #filePath, line: UInt = #line) {
        let mark = web.requestCount
        coordinator.toggleLockScreenPlayPause()
        XCTAssertTrue(runMain(upTo: 5) { self.web.requests(since: mark).contains { $0.contains(#"["pause","0"]"#) } },
                      "the press did not ask LMS to play", file: file, line: line)
        XCTAssertFalse(web.requests(since: mark).contains { $0.contains(#"["pause","1"]"#) }, "a pause was sent", file: file, line: line)
    }

    func testAPauseFromAnotherControllerIsUndoneByTheFirstPress() {
        coordinator.didPauseStream()   // LMS's strm 'p'
        XCTAssertTrue(waitForState("Paused"))
        assertThePressPlays()
    }

    func testAPressPausesAndTheNextOnePlays() {
        let mark = web.requestCount
        coordinator.toggleLockScreenPlayPause()
        XCTAssertEqual(AudioManager.shared.getPlayerState(), "Paused")
        XCTAssertTrue(runMain(upTo: 5) { self.web.requests(since: mark).contains { $0.contains(#"["pause","1"]"#) } })
        assertThePressPlays()
    }

    func testAPauseWhileOfflineIsUndoneByTheNextPress() {
        RecoveryStore.shared.setIndex(1)
        web.stop()
        slim.stop()
        XCTAssertTrue(runMain(upTo: 15) { !self.coordinator.connectionIsLive }, "precondition: offline")
        XCTAssertEqual(AudioManager.shared.getPlayerState(), "Playing", "precondition: the buffer plays on")

        coordinator.toggleLockScreenPlayPause()
        XCTAssertEqual(AudioManager.shared.getPlayerState(), "Paused")
        XCTAssertTrue(coordinator.lifeboatPausedLocally, "precondition: paused offline")
        coordinator.toggleLockScreenPlayPause()
        XCTAssertTrue(waitForState("Playing"), "still paused after the second press")
    }
}
