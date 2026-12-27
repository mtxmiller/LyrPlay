import XCTest
import Foundation
@testable import LMS_StreamTest

/// A pause from the lock screen or CarPlay, and a Play soon after it: from
/// the phone, or from Material (LMS unpauses us with a strm 'u').
///
/// The coordinator talks to a made-up LMS on 127.0.0.1 and plays silence. The
/// shared SettingsManager's server address is changed in memory only and put back.
final class PauseThenPlayTests: XCTestCase {

    /// Pauses and resumes as LMS does (Commands.pm pauseCommand, StreamingController.pm):
    /// only a change of mode does anything, a pause reaches the player after a
    /// fade and only if LMS is still paused, and none is taken while a song
    /// that starts by itself is buffering (until its STMs).
    private final class LMS {
        let slim: SlimServer
        let web: WebServer
        private let lock = NSLock()
        private var mode = "play"
        private var answersStatus = true
        private var pausesToDrop = 0
        private var pauses = 0
        private var startsBeforeThisSong: Int?   // set while buffering
        private var lastStart = Date()

        init() throws {
            slim = try SlimServer()
            web = try WebServer()
            web.respond { [weak self] in self?.reply(to: $0) }
        }

        private func reply(to body: String) -> (Int, String)? {
            lock.lock(); defer { lock.unlock() }
            if body.contains(#"["pause","1"]"#) {
                pauses += 1
                if let starts = startsBeforeThisSong, slim.count(of: "STMs") > starts { startsBeforeThisSong = nil }
                if pausesToDrop > 0 { pausesToDrop -= 1 } else if mode == "play", startsBeforeThisSong == nil { pause() }
            } else if body.contains(#"["pause","0"]"#) {
                if mode == "pause" { mode = "play"; strm("u") }
            } else if body.contains(#"["playlist","jump""#) {
                mode = "play"
                strm("q")
                sendSong(autostart: "1")
            } else if body.contains(#"["status","#) {
                guard answersStatus else { return (401, "{}") }
                return (200, #"{"result":{"mode":"\#(mode)","player_connected":1,"time":5,"duration":20,"playlist_cur_index":0,"playlist_tracks":1}}"#)
            }
            return nil
        }

        private func pause() {
            mode = "pause"
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3125) { [self] in
                lock.lock(); defer { lock.unlock() }
                if mode == "pause" { strm("p") }
            }
        }

        private func strm(_ command: Character, autostart: Character = "0", request: String = "") {
            if command == "s" || command == "u" { lastStart = Date() }
            let frame = Data([command.asciiValue!, autostart.asciiValue!, UInt8(ascii: "w")]) + Data(count: 21) + Data(request.utf8)
            slim.send(Data([0, UInt8(frame.count + 4)]) + Data("strm".utf8) + frame, thenClose: false)
        }

        /// The song LMS is buffering starts by itself.
        func sendSong(autostart: Character) {
            strm("s", autostart: autostart, request: "GET /stream.wav HTTP/1.0\r\nHost: 127.0.0.1:\(web.port)\r\n\r\n")
        }

        /// Since a song was started or resumed.
        var secondsPlayed: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastStart) }
        func songStarted() { lock.lock(); lastStart = Date(); lock.unlock() }
        func dropPauses(_ count: Int) { lock.lock(); pausesToDrop = count; lock.unlock() }
        func setAnswersStatus(_ answers: Bool) { lock.lock(); answersStatus = answers; lock.unlock() }
        var pauseCount: Int { lock.lock(); defer { lock.unlock() }; return pauses }
        var currentMode: String { lock.lock(); defer { lock.unlock() }; return mode }

        func startBuffering() { lock.lock(); startsBeforeThisSong = slim.count(of: "STMs"); lock.unlock() }

        /// Pause and Play in Material.
        func press(_ newMode: String) {
            lock.lock(); defer { lock.unlock() }
            guard mode != newMode else { return }
            if newMode == "pause" { pause() } else { mode = newMode; strm("u") }
        }
    }

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)!
    private let waits = AppWaits()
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
        lms.songStarted()
        // STMs too: a pause between the first sound and the app's own report of it is sent twice.
        XCTAssertTrue(runMain(upTo: 10) { self.isPlaying && self.lms.slim.count(of: "STMs") > 0 },
                      "precondition: the song plays")
    }

    override func tearDown() {
        waits.putBack()
        coordinator?.didStopStream()
        coordinator?.endSessionForReset()
        runMain(upTo: 2.2) { self.lms.secondsPlayed > 2.2 }   // the metadata requests a stream start queued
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
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.getCurrentTimeForSaving() > 1 }, "precondition: a position to save")
        let position = coordinator.getCurrentTimeForSaving()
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
        runMain(upTo: 1) { false }

        lms.press("play")
        XCTAssertTrue(runMain(upTo: 3) { self.isPlaying }, "Play from Material was held")
        runMain(upTo: 1) { false }
        XCTAssertEqual(lms.currentMode, "play")
    }

    /// LMS says "pause" at once, but sends its 'p' only after the fade.
    func testAPlayFromMaterialDuringTheFadeOfAPauseCounts() {
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 2) { self.lms.currentMode == "pause" })
        runMain(upTo: 0.15) { false }
        lms.press("play")
        XCTAssertTrue(runMain(upTo: 3) { self.isPlaying }, "Play from Material was held")
        runMain(upTo: 1) { false }
        XCTAssertTrue(isPlaying)
        XCTAssertEqual(lms.pauseCount, 1)
    }

    /// LMS paused, but the reply to the request is lost: no second pause
    /// after a Play in Material.
    func testAPauseWhoseReplyIsLostIsNotSentAgainAfterLMSPaused() {
        lms.web.holdRequests(containing: #"["pause","1"]"#)
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 3) { self.lms.web.heldCount == 1 })
        lms.press("pause")
        runMain(upTo: 0.6) { false }   // its 'p' arrives
        failHeldRequest(containing: #"["pause","1"]"#)
        lms.press("play")
        XCTAssertTrue(runMain(upTo: 3) { self.isPlaying })
        runMain(upTo: 3) { false }
        XCTAssertEqual(lms.web.heldCount, 1, "paused again after the Play")
        XCTAssertTrue(isPlaying)
    }

    /// The request at LMS ends in an error on the phone, which sends it again 2 s later.
    private func failHeldRequest(containing marker: String) {
        var tasks: [URLSessionTask]?
        URLSession.lms.getAllTasks { all in
            let found = all.filter { $0.originalRequest?.httpBody.map { String(decoding: $0, as: UTF8.self).contains(marker) } ?? false }
            DispatchQueue.main.async { tasks = found }
        }
        XCTAssertTrue(runMain(upTo: 5) { tasks != nil })
        XCTAssertEqual(tasks?.count, 1, "precondition: the request is under way")
        tasks?.forEach { $0.cancel() }
        XCTAssertTrue(runMain(upTo: 5) { tasks?.allSatisfy { $0.state == .completed && $0.error != nil } ?? false },
                      "precondition: the request failed")
    }

    func testAPauseEndsTheRetryOfAFailedPlay() {
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 3) { self.lms.currentMode == "pause" })
        runMain(upTo: 0.6) { false }   // its 'p' arrives
        lms.web.holdRequests(containing: #"["pause","0"]"#)
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 3) { self.lms.web.heldCount == 1 })
        failHeldRequest(containing: #"["pause","0"]"#)
        coordinator.sendLockScreenCommand("pause")
        runMain(upTo: 3) { false }
        XCTAssertEqual(lms.web.heldCount, 1, "the Play was sent again after the pause")
        XCTAssertFalse(isPlaying)
    }

    /// The first status after the pause is not answered, the check a second later is.
    func testAPauseConfirmedByTheCarsCheckDoesNotUndoTheNextPlayFromMaterial() {
        lms.press("pause")
        XCTAssertTrue(runMain(upTo: 3) { !self.isPlaying })
        lms.setAnswersStatus(false)
        var finished = false
        coordinator.sendPauseWithConfirmation(maxRetries: 3) { _ in finished = true }
        runMain(upTo: 0.6) { false }
        XCTAssertFalse(finished)
        lms.setAnswersStatus(true)
        XCTAssertTrue(runMain(upTo: 5) { finished })

        lms.press("play")
        XCTAssertTrue(runMain(upTo: 3) { self.isPlaying }, "Play from Material was held")
        runMain(upTo: 1) { false }
        XCTAssertEqual(lms.currentMode, "play")
    }

    /// LMS drops a pause while the first song is opening, and the song starts
    /// without a 'u'.
    func testAPauseWhileTheSongIsOpeningKeepsItSilent() { assertAPauseWhileTheSongIsOpeningKeepsItSilent(autostart: "1") }
    /// A direct stream: LMS sends 3, and the URL player plays it.
    func testAPauseWhileADirectStreamIsOpeningKeepsItSilent() { assertAPauseWhileTheSongIsOpeningKeepsItSilent(autostart: "3") }

    private func assertAPauseWhileTheSongIsOpeningKeepsItSilent(autostart: Character) {
        coordinator.didStopStream()
        AudioManager.shared.stopPushStreamPlayback()
        lms.startBuffering()
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 3) { self.lms.pauseCount == 1 })
        XCTAssertEqual(lms.currentMode, "play", "precondition: LMS dropped the pause")
        let streams = lms.web.streamRequests
        lms.sendSong(autostart: autostart)
        XCTAssertTrue(runMain(upTo: 5) { self.lms.web.streamRequests > streams }, "precondition: the song opens")
        XCTAssertTrue(runMain(upTo: 3) { self.lms.currentMode == "pause" }, "LMS was not asked again: \(AudioManager.shared.getPlayerState())")
        runMain(upTo: 1) { false }
        XCTAssertFalse(isPlaying)
        XCTAssertEqual(AudioManager.shared.hasPushStream(), autostart == "1", "precondition: the player meant for it")

        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying }, "the next Play did not start it")
        XCTAssertEqual(lms.currentMode, "play")
    }

    /// Leaving the car on a network that answers no status request: LMS has
    /// not taken the pause yet.
    func testAPlayOnThePhoneEndsThePauseRetries() {
        RecoveryStore.shared.setIndex(0)
        SlimProtoCoordinator.recentStreamWindow = 1
        runMain(upTo: 1.2) { false }   // no jump is sent that soon after a stream LMS started
        lms.slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive }, "precondition: the connection is live")
        lms.setAnswersStatus(false)
        lms.dropPauses(1)
        var finished = false
        coordinator.sendPauseWithConfirmation(maxRetries: 3) { _ in finished = true }
        XCTAssertTrue(runMain(upTo: 0.9) { self.lms.pauseCount == 1 })
        coordinator.sendLockScreenCommand("play")
        let sent = lms.pauseCount
        XCTAssertTrue(runMain(upTo: 12) { finished })
        runMain(upTo: 1) { false }
        XCTAssertEqual(lms.pauseCount, sent, "paused again after the Play")
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying }, "silent after the Play")
        XCTAssertEqual(lms.currentMode, "play")
    }

    func testAPlayFromMaterialEndsThePauseRetries() {
        lms.setAnswersStatus(false)
        var finished = false
        coordinator.sendPauseWithConfirmation(maxRetries: 3) { _ in finished = true }
        XCTAssertTrue(runMain(upTo: 0.9) { self.lms.currentMode == "pause" })
        runMain(upTo: 0.6) { false }   // its 'p' arrives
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
