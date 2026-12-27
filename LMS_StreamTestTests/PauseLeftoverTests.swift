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
        XCTAssertTrue(runMain(upTo: 10) { self.isPlaying }, "precondition: the song plays")
    }

    override func tearDown() {
        coordinator?.didStopStream()
        coordinator?.endSessionForReset()
        runMain(upTo: 2.2) { false }   // the metadata requests a stream start queued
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
        let frame = Data([command.asciiValue!, autostart.asciiValue!, UInt8(ascii: "w")]) + Data(count: 21) + Data(request.utf8)
        slim.send(Data([0, UInt8(frame.count + 4)]) + Data("strm".utf8) + frame, thenClose: false)
    }

    /// Autostart 1: an ordinary song. 3: a direct stream.
    private func sendSong(autostart: Character) {
        strm("s", autostart: autostart, request: "GET /stream.wav HTTP/1.0\r\nHost: 127.0.0.1:\(web.port)\r\n\r\n")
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
        XCTAssertTrue(coordinator.getCurrentInterpolatedTime().playing)
        runMain(upTo: 2) { false }
        XCTAssertTrue(isPlaying)
    }

    func testPressingPlayAgainInTheSilenceStillEndsInSound() {
        pauseThatLMSNeverGets()
        coordinator.sendLockScreenCommand("play")
        runMain(upTo: 1.5) { false }
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 7) { self.isPlaying }, "silent after the second Play")
    }

    /// Lost pause, Play, then `during` the silence: the phone stays silent.
    private func assertStaysSilent(_ during: () -> Void, line: UInt = #line) {
        pauseThatLMSNeverGets()
        coordinator.sendLockScreenCommand("play")
        runMain(upTo: 1) { false }
        during()
        XCTAssertFalse(runMain(upTo: 6) { self.isPlaying }, "music started", line: line)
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

    /// LMS answered "play" just before someone paused it in Material.
    func testAPauseMadeElsewhereWhileLMSIsAskedWins() {
        assertStaysSilent {
            web.holdRequests(containing: Self.statusRequest)
            XCTAssertTrue(runMain(upTo: 4) { self.web.heldCount(containing: Self.statusRequest) > 0 }, "precondition: LMS is asked")
            strm("p")
            runMain(upTo: 0.3) { false }
            web.releaseHeld(with: Self.playing)
        }
    }

    // MARK: - A direct stream after an ordinary song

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

        let volume = AudioManager.shared.getVolume()
        AudioManager.shared.setVolume(0.4)
        XCTAssertEqual(AudioManager.shared.audioPlayer.getVolume(), 0.4, accuracy: 0.01, line: line)
        XCTAssertEqual(AudioManager.shared.getVolume(), 0.4, accuracy: 0.01, line: line)
        AudioManager.shared.setVolume(volume)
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
        sendSong(autostart: "3")
        assertThePlayerThatSoundsIsControlled()

        // The song after it, with no stop in between.
        XCTAssertTrue(runMain(upTo: 30) { self.urlPlayerState == "Stopped" }, "precondition: the direct stream ends")
        let started = slim.count(of: "STMs")
        sendSong(autostart: "1")
        XCTAssertTrue(runMain(upTo: 5) { AudioManager.shared.hasPushStream() && self.isPlaying }, "the next song is silent")
        XCTAssertTrue(runMain(upTo: 2) { self.slim.count(of: "STMs") > started }, "LMS was not told that it plays")
    }
}
