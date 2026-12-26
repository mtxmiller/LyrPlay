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

    private func assertThePressPauses(file: StaticString = #filePath, line: UInt = #line) {
        let mark = web.requestCount
        coordinator.toggleLockScreenPlayPause()
        XCTAssertTrue(runMain(upTo: 5) { self.web.requests(since: mark).contains { $0.contains(#"["pause","1"]"#) } },
                      "the press did not ask LMS to pause", file: file, line: line)
        XCTAssertFalse(web.requests(since: mark).contains { $0.contains(#"["pause","0"]"#) }, "a play was sent", file: file, line: line)
    }

    /// LMS's strm `command`; `interval` is a timed pause's length in ms.
    private func strm(_ command: Character, autostart: Character = "0", interval: UInt32 = 0, request: String = "") {
        var frame = Data([command.asciiValue!, autostart.asciiValue!, UInt8(ascii: "w")] + [UInt8](repeating: 0, count: 11))
        frame += withUnsafeBytes(of: interval.bigEndian) { Data($0) } + Data(count: 6) + Data(request.utf8)
        slim.send(Data([0, UInt8(frame.count + 4)]) + Data("strm".utf8) + frame, thenClose: false)
    }

    /// LMS stops the player, then starts a song that waits for its 'u'.
    private func startASongThatWaits() {
        strm("q")
        XCTAssertTrue(waitForState("Paused"), "precondition: stopped, the old stream is kept")
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.getCurrentInterpolatedTime().playing }, "precondition: the clock says stopped")
        let streams = web.streamRequests
        strm("s", request: "GET /stream.wav HTTP/1.0\r\nHost: 127.0.0.1:\(web.port)\r\n\r\n")
        XCTAssertTrue(runMain(upTo: 5) { self.web.streamRequests > streams }, "precondition: the song is starting")
    }

    func testAPressWhileASongIsStartingPausesAndTheNextOnePlays() {
        startASongThatWaits()
        assertThePressPauses()
        assertThePressPlays()
    }

    /// The first song of a session: the engine has no stream yet.
    func testAPressWhileTheFirstSongIsStartingPauses() {
        AudioManager.shared.stopPushStreamPlayback()
        XCTAssertFalse(AudioManager.shared.hasPushStream(), "precondition: no stream")
        strm("q")
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.getCurrentInterpolatedTime().playing }, "precondition: the clock says stopped")
        strm("s", request: "GET /stream.wav HTTP/1.0\r\nHost: 127.0.0.1:\(web.port)\r\n\r\n")
        XCTAssertTrue(waitForState("Stopped"), "precondition: waiting to start (\(AudioManager.shared.getPlayerState()))")
        assertThePressPauses()
    }

    func testASecondPressCancelsAPlayThatWaitsForLMS() {
        coordinator.didPauseStream()
        XCTAssertTrue(waitForState("Paused"))
        web.holdRequests(containing: #""status""#)
        coordinator.toggleLockScreenPlayPause()
        XCTAssertTrue(coordinator.remotePlayPending, "precondition: the play is unanswered")
        assertThePressPauses()
        web.releaseHeld(with: #"{"result":{"mode":"pause","player_connected":1}}"#)
    }

    func testASecondPressCancelsAPlayThatLMSHasNotCarriedOut() {
        coordinator.didPauseStream()
        XCTAssertTrue(waitForState("Paused"))
        assertThePressPlays()   // no strm 'u' comes
        assertThePressPauses()
    }

    func testAPressDuringADriftCorrectionPausesAndStaysPaused() {
        strm("p", interval: 3000)
        XCTAssertTrue(waitForState("Paused"), "precondition: the timed pause")
        assertThePressPauses()
        XCTAssertFalse(runMain(upTo: 4) { AudioManager.shared.getPlayerState() == "Playing" },
                       "the end of the timed pause undid the user's pause")
    }

    func testAPauseAfterADriftCorrectionIsUndoneByTheFirstPress() {
        strm("p", interval: 200)
        XCTAssertTrue(waitForState("Paused"), "precondition: the timed pause")
        XCTAssertTrue(waitForState("Playing"), "precondition: it ended by itself")
        coordinator.didPauseStream()
        XCTAssertTrue(waitForState("Paused"))
        assertThePressPlays()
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
