import XCTest
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Play after a Pause LMS never got, and Pause on a direct stream (URL player)
/// that follows an ordinary song (push stream).
///
/// Uses the local servers of ResetEndsSessionTests and plays silence; the
/// settings are changed in memory only and put back.
final class PauseLeftoverTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)!
    private let waits = AppWaits()
    private var lastStart = Date()
    private var slim: SlimServer!
    private var web: WebServer!
    private var coordinator: SlimProtoCoordinator!
    /// What LMS answers a status request with.
    private var status: String {
        get { statusLock.lock(); defer { statusLock.unlock() }; return statusReply }
        set { statusLock.lock(); statusReply = newValue; statusLock.unlock() }
    }
    private let statusLock = NSLock()
    private var statusReply = PauseLeftoverTests.playing

    private static let playing = #"{"result":{"mode":"play","player_connected":1,"time":5,"duration":20}}"#
    private static let pauseRequest = #"["pause","1"]"#
    private static let statusRequest = #"["status","-",1]"#

    override func setUpWithError() throws {
        SlimProtoCoordinator.resumedInPlaceWait = 1
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        UserDefaults.standard.set(0, forKey: "Lifeboat")
        slim = try SlimServer()
        web = try WebServer()
        web.respond { [weak self] body in
            guard let self = self, body.contains(#"["status","#) else { return nil }
            return (200, self.status)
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
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.isConnected && self.slim.helo(ofConnection: 0) != nil })
        slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive }, "precondition: the connection is live")
        sendSong(autostart: "1")
        // STMs too: a pause between the first sound and the app's own report of it is sent twice.
        XCTAssertTrue(runMain(upTo: 10) { self.isPlaying && self.slim.count(of: "STMs") > 0 },
                      "precondition: the song plays")
    }

    override func tearDown() {
        waits.putBack()
        coordinator?.didStopStream()
        coordinator?.endSessionForReset()
        runMain(upTo: 2.2) { Date().timeIntervalSince(self.lastStart) > 2.2 }   // the metadata requests a stream start queued
        slim?.stop()
        web?.stop()
        (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
         settings.serverWebUseHTTPS, settings.currentActiveServer) = saved
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
    }

    private var isPlaying: Bool { AudioManager.shared.getPlayerState() == "Playing" }
    private var urlPlayerState: String { AudioManager.shared.audioPlayer.getPlayerState() }

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func strm(_ command: Character, autostart: Character = "0", request: String = "") {
        if command == "s" || command == "u" { lastStart = Date() }
        let frame = Data([command.asciiValue!, autostart.asciiValue!, UInt8(ascii: "w")]) + Data(count: 21) + Data(request.utf8)
        slim.send(Data([0, UInt8(frame.count + 4)]) + Data("strm".utf8) + frame, thenClose: false)
    }

    /// Autostart 1: an ordinary song. 3: a direct stream.
    private func sendSong(autostart: Character, path: String = "/stream.wav") {
        strm("s", autostart: autostart, request: "GET \(path) HTTP/1.0\r\nHost: 127.0.0.1:\(web.port)\r\n\r\n")
    }

    // MARK: - Play after a Pause LMS never got (it still says "play" and ignores the Play)

    private func pauseThatLMSNeverGets() {
        web.holdRequests(containing: Self.pauseRequest)
        coordinator.sendLockScreenCommand("pause")
        XCTAssertFalse(isPlaying)
        XCTAssertTrue(runMain(upTo: 3) { self.web.heldCount == 1 })
    }

    func testPlayAfterALostPauseEndsInSound() {
        pauseThatLMSNeverGets()
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 7) { self.isPlaying }, "silent after Play")
        lastStart = Date()
        XCTAssertTrue(coordinator.getCurrentInterpolatedTime().playing)
        runMain(upTo: 2) { false }
        XCTAssertTrue(isPlaying)
    }

    func testPressingPlayAgainInTheSilenceStillEndsInSound() {
        pauseThatLMSNeverGets()
        coordinator.sendLockScreenCommand("play")
        runMain(upTo: 0.5) { false }
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 7) { self.isPlaying }, "silent after the second Play")
        lastStart = Date()
    }

    /// Lost pause, Play, then `during` the silence: the phone stays silent.
    /// Watched past the check 1 s after Play and the 2 s LMS has to answer it.
    private func assertStaysSilent(_ during: () -> Void, line: UInt = #line) {
        pauseThatLMSNeverGets()
        coordinator.sendLockScreenCommand("play")
        runMain(upTo: 0.4) { false }
        during()
        XCTAssertFalse(runMain(upTo: 3) { self.isPlaying }, "music started", line: line)
    }

    func testAPauseAfterThatPlayWins() {
        assertStaysSilent { coordinator.sendLockScreenCommand("pause") }
    }

    func testLeavingTheCarAfterThatPlayWins() {
        assertStaysSilent { coordinator.sendPauseWithConfirmation(maxRetries: 0) }
    }

    func testACallAfterThatPlayWins() {
        assertStaysSilent { coordinator.outageHoldInterruptionBegan(isSiri: false) }
    }

    func testAStopFromLMSAfterThatPlayWins() {
        assertStaysSilent { strm("q") }
    }

    func testNothingStartsInASyncGroup() {
        assertStaysSilent {
            status = #"{"result":{"mode":"play","player_connected":1,"time":5,"duration":20,"sync_master":"aa","sync_slaves":"bb"}}"#
        }
    }

    /// The status request after Play is on its way.
    private func waitUntilLMSIsAsked() {
        web.holdRequests(containing: Self.statusRequest)
        XCTAssertTrue(runMain(upTo: 4) { self.web.heldCount(containing: Self.statusRequest) > 0 }, "precondition: LMS is asked")
    }

    /// LMS answered "play" just before someone paused it in Material.
    func testAPauseMadeElsewhereWhileLMSIsAskedWins() {
        assertStaysSilent {
            waitUntilLMSIsAsked()
            strm("p")
            runMain(upTo: 0.3) { false }
            web.releaseHeld(with: Self.playing)
        }
    }

    /// The old server's answer comes after the change to another one.
    func testAPlayingAnswerFromTheServerBeforeStartsNothing() throws {
        try assertAnAnswerFromTheServerBeforeStartsNothing(Self.playing)
    }

    func testAStoppedAnswerFromTheServerBeforeStartsNothing() throws {
        try assertAnAnswerFromTheServerBeforeStartsNothing(#"{"result":{"mode":"stop","player_connected":1}}"#)
    }

    private func assertAnAnswerFromTheServerBeforeStartsNothing(_ answer: String) throws {
        let slim2 = try SlimServer(), web2 = try WebServer()
        let backup = (settings.backupServerHost, settings.backupServerWebPort, settings.backupServerSlimProtoPort,
                      settings.backupServerWebUseHTTPS, settings.isBackupServerEnabled)
        defer {
            slim2.stop()
            web2.stop()
            (settings.backupServerHost, settings.backupServerWebPort, settings.backupServerSlimProtoPort,
             settings.backupServerWebUseHTTPS, settings.isBackupServerEnabled) = backup
        }
        (settings.backupServerHost, settings.backupServerWebPort, settings.backupServerSlimProtoPort,
         settings.backupServerWebUseHTTPS, settings.isBackupServerEnabled) = ("127.0.0.1", web2.port, slim2.port, false, true)
        assertStaysSilent {
            waitUntilLMSIsAsked()
            coordinator.switchToOtherServer()
            XCTAssertTrue(runMain(upTo: 1.5) { slim2.helo(ofConnection: 0) != nil }, "precondition: on the other server")
            web.releaseHeld(with: answer)
            XCTAssertFalse(runMain(upTo: 1) { self.coordinator.connectionManager.persistForPlayback }, "a recovery started")
        }
    }

    /// Pause is pressed while LMS is asked; then `answer` arrives.
    private func assertAPauseWhileLMSIsAskedWins(answer: String, line: UInt = #line) {
        assertStaysSilent({
            waitUntilLMSIsAsked()
            coordinator.sendLockScreenCommand("pause")
            web.releaseHeld(with: answer)
            XCTAssertFalse(runMain(upTo: 1) { self.coordinator.connectionManager.persistForPlayback },
                           "a recovery started", line: line)
        }, line: line)
    }

    func testAPauseWinsOverALatePausedAnswer() {
        assertAPauseWhileLMSIsAskedWins(answer: #"{"result":{"mode":"pause","player_connected":1}}"#)
    }

    func testAPauseWinsOverALateStoppedAnswer() {
        assertAPauseWhileLMSIsAskedWins(answer: #"{"result":{"mode":"stop","player_connected":1}}"#)
    }

    func testAPauseWinsOverAFailedAnswer() {
        assertAPauseWhileLMSIsAskedWins(answer: "")
    }

    // MARK: - A direct stream after an ordinary song

    func testASongPlaysOnWhenTheDirectStreamAfterItDoesNotOpen() {
        XCTAssertTrue(runMain(upTo: 10) { self.slim.count(of: "STMd") > 0 }, "precondition: the song is decoded")
        sendSong(autostart: "3", path: "/nothing")
        XCTAssertTrue(runMain(upTo: 10) { self.slim.count(of: "STMn") > 0 }, "precondition: the stream does not open")
        runMain(upTo: 0.5) { false }
        XCTAssertTrue(AudioManager.shared.hasPushStream() && isPlaying, "the song was cut")
    }

    private func assertThePlayerThatSoundsIsControlled(line: UInt = #line) {
        XCTAssertTrue(runMain(upTo: 5) { self.urlPlayerState == "Playing" }, "precondition: the URL player plays", line: line)
        XCTAssertFalse(AudioManager.shared.hasPushStream(), "the ordinary song is still there", line: line)

        coordinator.sendLockScreenCommand("pause")
        XCTAssertEqual(urlPlayerState, "Paused", "Pause did not stop the stream", line: line)
        strm("p")
        runMain(upTo: 0.3) { false }
        XCTAssertEqual(urlPlayerState, "Paused", line: line)

        strm("u")
        XCTAssertTrue(runMain(upTo: 3) { self.urlPlayerState == "Playing" }, "Play did not resume the stream", line: line)
        XCTAssertFalse(AudioManager.shared.hasPushStream(), "Play resumed the ordinary song", line: line)
    }

    func testADirectStreamPickedDuringASongIsControlled() {
        strm("q")
        sendSong(autostart: "3")
        assertThePlayerThatSoundsIsControlled()

        strm("q")
        XCTAssertTrue(runMain(upTo: 3) { self.urlPlayerState == "No Stream" }, "Stop did not stop the stream")
        XCTAssertFalse(isPlaying)
    }

    /// LMS sends the next song while the last seconds of the one before still play.
    func testADirectStreamFollowingASongInTheQueueIsControlled() {
        XCTAssertTrue(runMain(upTo: 10) { self.slim.count(of: "STMd") > 0 }, "precondition: the song is decoded")
        sendSong(autostart: "3", path: "/short/stream.wav")
        assertThePlayerThatSoundsIsControlled()

        // The song after it, with no stop in between.
        XCTAssertTrue(runMain(upTo: 30) { self.urlPlayerState == "Stopped" }, "precondition: the direct stream ends")
        let started = slim.count(of: "STMs")
        sendSong(autostart: "1")
        XCTAssertTrue(runMain(upTo: 5) { AudioManager.shared.hasPushStream() && self.isPlaying }, "the next song is silent")
        XCTAssertTrue(runMain(upTo: 2) { self.slim.count(of: "STMs") > started }, "LMS was not told that it plays")
    }
}
