import XCTest
import Foundation
@testable import LMS_StreamTest

/// A pause from the lock screen or CarPlay, and a Play soon after it: from
/// the phone, or from Material (LMS unpauses us with a strm 'u').
///
/// The coordinator talks to a made-up LMS on 127.0.0.1 and plays silence. The
/// shared SettingsManager's server address is changed in memory only and put back.
final class PauseThenPlayTests: XCTestCase {

    /// Pauses and resumes as LMS does (Commands.pm pauseCommand): only a change
    /// of mode does anything or reaches the player.
    private final class LMS {
        let slim: SlimServer
        let web: WebServer
        private let lock = NSLock()
        private var mode = "play"
        private var answersStatus = true
        private var pausesToDrop = 0
        private var pauses = 0

        init() throws {
            slim = try SlimServer()
            web = try WebServer()
            web.respond { [weak self] in self?.reply(to: $0) }
        }

        private func reply(to body: String) -> (Int, String)? {
            lock.lock(); defer { lock.unlock() }
            if body.contains(#"["pause","1"]"#) {
                pauses += 1
                if pausesToDrop > 0 { pausesToDrop -= 1 } else if mode == "play" { mode = "pause"; strm("p") }
            } else if body.contains(#"["pause","0"]"#) {
                if mode == "pause" { mode = "play"; strm("u") }
            } else if body.contains(#"["status","#) {
                guard answersStatus else { return (401, "{}") }
                return (200, #"{"result":{"mode":"\#(mode)","player_connected":1,"time":5,"duration":20,"playlist_cur_index":0,"playlist_tracks":1}}"#)
            }
            return nil
        }

        private func strm(_ command: Character) {
            var payload = [UInt8](repeating: 0, count: 24)
            payload[0] = command.asciiValue!
            slim.send(Data([0, 28]) + Data("strm".utf8) + Data(payload), thenClose: false)
        }

        func dropPauses(_ count: Int) { lock.lock(); pausesToDrop = count; lock.unlock() }
        func setAnswersStatus(_ answers: Bool) { lock.lock(); answersStatus = answers; lock.unlock() }
        var pauseCount: Int { lock.lock(); defer { lock.unlock() }; return pauses }
        var currentMode: String { lock.lock(); defer { lock.unlock() }; return mode }

        /// Pause and Play in Material.
        func press(_ newMode: String) {
            lock.lock(); defer { lock.unlock() }
            guard mode != newMode else { return }
            mode = newMode
            strm(newMode == "play" ? "u" : "p")
        }
    }

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)!
    private var lms: LMS!
    private var coordinator: SlimProtoCoordinator!

    override func setUpWithError() throws {
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        for key in RecoveryStore.allDefaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(0, forKey: "Lifeboat")
        lms = try LMS()
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = lms.slim.port
        settings.serverWebPort = lms.web.port
        settings.serverWebUseHTTPS = false

        if AudioManager.shared.slimClient == nil {
            AudioManager.shared.setSlimClient(SlimProtoCoordinator(audioManager: AudioManager.shared))
        }
        coordinator = AudioManager.shared.slimClient
        coordinator.endSessionForReset()   // whatever the host was doing
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.isConnected && self.lms.slim.helo(ofConnection: 0) != nil })
        lms.slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive }, "precondition: the connection is live")
        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(lms.web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 10) { self.isPlaying }, "precondition: the song plays")
    }

    override func tearDown() {
        coordinator?.didStopStream()
        coordinator?.endSessionForReset()
        runMain(upTo: 2.2) { false }   // the metadata requests a stream start queued
        lms?.slim.stop()
        lms?.web.stop()
        (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
         settings.serverWebUseHTTPS, settings.currentActiveServer) = saved
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
    }

    private var isPlaying: Bool { AudioManager.shared.getPlayerState() == "Playing" }

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    func testPauseThenPlayAtOnceEndsWithAudioPlaying() {
        runMain(upTo: 2) { false }
        let position = coordinator.getCurrentTimeForSaving()
        XCTAssertGreaterThan(position, 0, "precondition: a position to save")
        coordinator.sendLockScreenCommand("pause")
        XCTAssertFalse(isPlaying)
        XCTAssertEqual(RecoveryStore.shared.position().value, position, accuracy: 0.3)
        runMain(upTo: 0.2) { false }
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 3) { self.isPlaying }, "silent, with LMS on \(lms.currentMode)")
        runMain(upTo: 2) { false }
        XCTAssertTrue(isPlaying, "paused again")
        XCTAssertEqual(lms.currentMode, "play")
    }

    /// LMS sends no 'p' for a pause that changes nothing.
    func testAPauseWhileAlreadyPausedDoesNotUndoTheNextPlayFromMaterial() {
        lms.press("pause")
        XCTAssertTrue(runMain(upTo: 3) { !self.isPlaying })
        coordinator.sendLockScreenCommand("pause")
        runMain(upTo: 3) { false }

        lms.press("play")
        XCTAssertTrue(runMain(upTo: 3) { self.isPlaying }, "Play from Material was held")
        runMain(upTo: 1) { false }
        XCTAssertEqual(lms.currentMode, "play")
    }

    /// Leaving the car on a network that answers no status request.
    func testAPlayOnThePhoneEndsThePauseRetries() {
        lms.setAnswersStatus(false)
        var finished = false
        coordinator.sendPauseWithConfirmation(maxRetries: 3) { _ in finished = true }
        XCTAssertTrue(runMain(upTo: 0.9) { self.lms.currentMode == "pause" })
        coordinator.sendLockScreenCommand("play")
        let sent = lms.pauseCount
        XCTAssertTrue(runMain(upTo: 12) { finished })
        runMain(upTo: 1) { false }
        XCTAssertEqual(lms.pauseCount, sent, "paused again after the Play")
    }

    func testAPlayFromMaterialEndsThePauseRetries() {
        lms.setAnswersStatus(false)
        var finished = false
        coordinator.sendPauseWithConfirmation(maxRetries: 3) { _ in finished = true }
        XCTAssertTrue(runMain(upTo: 0.9) { self.lms.currentMode == "pause" })
        runMain(upTo: 0.2) { false }   // its 'p' arrives
        lms.press("play")
        XCTAssertTrue(runMain(upTo: 12) { finished })
        runMain(upTo: 1) { false }
        XCTAssertTrue(isPlaying)
        XCTAssertEqual(lms.currentMode, "play")
        XCTAssertEqual(lms.pauseCount, 1)
    }

    func testThePauseOnLeavingTheCarIsRetriedUntilLMSTakesIt() {
        lms.dropPauses(2)
        var confirmed: Bool?
        coordinator.sendPauseWithConfirmation(maxRetries: 3) { confirmed = $0 }
        XCTAssertTrue(runMain(upTo: 12) { confirmed != nil })
        XCTAssertEqual(confirmed, true)
        XCTAssertEqual(lms.currentMode, "pause")
        XCTAssertFalse(isPlaying)
    }
}
