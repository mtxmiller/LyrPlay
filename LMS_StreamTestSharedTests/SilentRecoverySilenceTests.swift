import XCTest
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Paused live radio is not loaded again when the app is opened (bd pwi1): it
/// has no place to go back to. Songs and podcasts keep theirs.
///
/// Uses the local servers of ResetEndsSessionTests and plays silence; the
/// settings are changed in memory only and put back.
final class SilentRecoverySilenceTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let store = RecoveryStore.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)!
    private let waits = AppWaits()
    private var lastStart = Date.distantPast
    private var slim: SlimServer!
    private var web: WebServer!
    private var coordinator: SlimProtoCoordinator!
    /// What LMS answers a status request with ("" = no answer the app can read).
    private var status: String {
        get { statusLock.lock(); defer { statusLock.unlock() }; return statusReply }
        set { statusLock.lock(); statusReply = newValue; statusLock.unlock() }
    }
    private let statusLock = NSLock()
    private var statusReply = ""

    /// LMS has the paused radio, or a podcast it forgot: they look the same.
    /// `edge`: LMS's `live_edge`, 0 while it knows the station sent no length.
    private static func remote(_ mode: String, time: Double = 0, id: Int = -7, edge: Int = -1, extra: String = "") -> String {
        #"{"result":{"mode":"\#(mode)","player_connected":1,"remote":1,"time":\#(time),"playlist_cur_index":"2","playlist_tracks":4\#(extra),"playlist_loop":[{"playlist index":2,"id":"\#(id)","live_edge":"\#(edge)"}]}}"#
    }
    private static func song(_ mode: String, id: Int = 41, extra: String = "") -> String {
        #"{"result":{"mode":"\#(mode)","player_connected":1,"time":0,"duration":200,"playlist_cur_index":"2","playlist_tracks":4\#(extra),"playlist_loop":[{"playlist index":2,"id":\#(id)}]}}"#
    }
    private static let stop = #"["stop"]"#

    override func setUpWithError() throws {
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        for key in RecoveryStore.allDefaultsKeys.union(["SyncGroupID"]) { UserDefaults.standard.removeObject(forKey: key) }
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
        status = Self.remote("stop")
        SlimProtoCoordinator.recentStreamWindow = 1   // no app-open recovery or jump over a stream LMS just started

        coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(coordinator)
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.isConnected && self.slim.helo(ofConnection: 0) != nil })
        slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive }, "precondition: the connection is live")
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

    // MARK: - Helpers

    private var isPlaying: Bool { AudioManager.shared.getPlayerState() == "Playing" }
    private var isMuted: Bool { AudioManager.shared.isSilentRecoveryMuted }

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func sent(_ text: String) -> [String] { web.requests(since: 0).filter { $0.contains(text) } }
    private var jumps: [String] { sent(#""jump""#) }

    /// LMS starts a song: strm 's' (and what its web port serves at `path`).
    private func sendSong(path: String = "/stream.wav") {
        lastStart = Date()
        let request = Data("GET \(path) HTTP/1.0\r\nHost: 127.0.0.1:\(web.port)\r\n\r\n".utf8)
        let frame = Data([UInt8(ascii: "s"), UInt8(ascii: "1"), UInt8(ascii: "w")]) + Data(count: 21) + request
        slim.send(Data([0, UInt8(frame.count + 4)]) + Data("strm".utf8) + frame, thenClose: false)
    }

    private var unit: RecoveryStore.ResumeUnit { store.resumeUnit() }

    /// LMS answers the app's 3 s status poll with `reply`.
    private func poll(_ reply: String) {
        status = reply
        let before = sent("tags:u,d,t").count
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 3) { self.sent("tags:u,d,t").count > before })
        runMain(upTo: 0.4) { false }
    }

    private func playRadio() {
        store.save(index: 2, position: 12, at: Date())   // an older place
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying }, "precondition: the radio plays")
        poll(Self.remote("play", time: 54, edge: 0))
        XCTAssertTrue(coordinator.playsLiveRadio, "radio was not recognised")
    }

    private func openApp() {
        coordinator.pendingRecoveryTrigger = .appOpen
        coordinator.handlePendingRecovery()
        XCTAssertTrue(isMuted, "precondition: muted")
    }

    private func waitUntilSettled(line: UInt = #line) {
        XCTAssertTrue(runMain(upTo: 8) { !self.coordinator.silentRecoveryOwnsMute && !self.isMuted }, "left muted", line: line)
    }

    // MARK: - Opening the app on paused radio

    /// LMS has forgotten the player (or stopped it): nothing to do.
    func testStoppedRadioIsNotLoadedWhenTheAppOpens() {
        store.save(index: 2, position: 0, at: Date())
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps + sent(Self.stop), [])
        XCTAssertFalse(isPlaying)

        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 4) { !self.sent(#"["pause","0"]"#).isEmpty || !self.sent(#"["play"]"#).isEmpty || !self.jumps.isEmpty },
                      "Play sent nothing")
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying && !self.isMuted }, "Play is silent")
    }

    /// Paused on LMS, a Play in Material would only unpause a stream that is gone.
    func testRadioStillPausedOnLMSIsStopped() {
        status = Self.remote("pause", time: 54, edge: 0)
        store.save(index: 2, position: 0, at: Date())
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps, [])
        XCTAssertEqual(sent(Self.stop).count, 1)

        sendSong()   // Play in Material
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying }, "Play in Material is silent")
        runMain(upTo: 1) { false }
        XCTAssertTrue(isPlaying && !isMuted)
        XCTAssertEqual(sent(#"["pause","1"]"#), [])
    }

    func testASyncGroupIsNotStopped() {
        status = Self.remote("pause", time: 54, edge: 0, extra: #","sync_master":"02:00:00:00:00:01","sync_slaves":"02:00:00:00:00:02""#)
        store.save(index: 2, position: 0, at: Date())
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps + sent(Self.stop), [])
    }

    func testAPlayFromAnotherControllerIsNotStopped() {
        status = Self.remote("play", time: 1, edge: 0)
        store.save(index: 2, position: 0, at: Date())
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps + sent(Self.stop), [])
    }

    func testPlayWhileTheAppAsksAboutThePausedRadioWins() {
        store.save(index: 2, position: 0, at: Date())
        web.holdRequests(containing: #"["status","-",1]"#)
        openApp()
        XCTAssertTrue(runMain(upTo: 3) { self.web.heldCount > 0 }, "precondition: LMS is asked")
        coordinator.sendLockScreenCommand("play")
        web.releaseHeld(with: Self.remote("pause", time: 54, edge: 0))
        XCTAssertTrue(runMain(upTo: 5) { !self.sent(#"["pause","0"]"#).isEmpty || !self.jumps.isEmpty }, "Play was lost")
        XCTAssertFalse(isMuted)
        XCTAssertEqual(sent(Self.stop), [])
    }

    /// Someone plays in Material after LMS was asked, before its answer is here.
    func testAPlayThatOvertakesLMSsAnswerIsNotStopped() {
        store.save(index: 2, position: 0, at: Date())
        web.holdRequests(containing: #"["status","-",1]"#)
        openApp()
        XCTAssertTrue(runMain(upTo: 3) { self.web.heldCount > 0 }, "precondition: LMS is asked")
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying }, "precondition: it plays")
        status = Self.remote("play", time: 1, edge: 0)
        web.releaseHeld(with: Self.remote("pause", time: 54, edge: 0))
        waitUntilSettled()
        runMain(upTo: 1) { false }
        XCTAssertEqual(sent(Self.stop) + sent(#"["pause","1"]"#) + jumps, [])
        XCTAssertTrue(isPlaying, "the Play was stopped")
    }

    /// LMS went on to another track while the app was closed.
    func testAnotherTrackThanTheRadioIsNotStopped() {
        status = Self.song("pause").replacingOccurrences(of: #"index":"2""#, with: #"index":"3""#)
        store.save(index: 2, position: 0, at: Date())
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps + sent(Self.stop), [])
    }

    // MARK: - What is saved for radio

    /// The whole report: play, pause, LMS forgets the player, open the app.
    func testRadioPausedHereStaysSilentWhenTheAppOpens() {
        playRadio()
        coordinator.sendLockScreenCommand("pause")
        XCTAssertEqual(unit.position, 0)
        XCTAssertTrue(unit.hasTimestamp)
        coordinator.didPauseStream()
        runMain(upTo: 1) { false }
        XCTAssertEqual(unit.position, 0)

        status = Self.remote("stop")
        coordinator.saveCurrentPositionForRecovery()   // the app goes to the background
        runMain(upTo: 0.5) { false }
        XCTAssertEqual(unit.position, 0)
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps, [])
        XCTAssertFalse(isPlaying)
    }

    /// Paused before the first status poll: the save's own answer tells.
    func testRadioPausedAtOnceIsSavedAsZero() {
        store.save(index: 2, position: 12, at: Date())
        poll(Self.remote("pause", time: 4))
        XCTAssertFalse(coordinator.playsLiveRadio)
        status = Self.remote("pause", time: 4, edge: 0)
        coordinator.saveCurrentPositionForRecovery()
        XCTAssertTrue(runMain(upTo: 3) { self.unit.position == 0 }, "saved as \(unit.position)")
        XCTAssertEqual(unit.index, 2)
    }

    /// LMS says "play" after a dead connection, and then ignores a plain play.
    func testPlayAfterADeadConnectionStartsRadioFromNow() {
        playRadio()
        coordinator.sendLockScreenCommand("pause")
        coordinator.didPauseStream()
        runMain(upTo: 1.2) { false }
        coordinator.performPlaylistRecovery(shouldPlay: true)
        XCTAssertTrue(runMain(upTo: 12) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps.first?.contains(#""timeOffset":0"#) == true, "\(jumps)")
    }

    // MARK: - Everything else keeps its place

    func testAPodcastWithoutALengthIsNotRadio() {
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying })
        poll(Self.remote("play", time: 54))
        XCTAssertFalse(coordinator.playsLiveRadio)
        coordinator.sendLockScreenCommand("pause")
        XCTAssertGreaterThan(unit.position, 50)
    }

    func testASongAfterRadioKeepsItsPlace() {
        playRadio()
        // LMS's answer about the radio comes after the song has started.
        web.holdRequests(containing: "tags:u,d,t")
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 3) { self.web.heldCount > 0 })
        sendSong()
        XCTAssertTrue(runMain(upTo: 3) { !self.coordinator.playsLiveRadio }, "the song is taken for radio")
        status = Self.song("play")
        let held = web.heldCount
        var seen = 0   // closeHeld looks at them twice: the first one, asked about the radio, stays
        web.closeHeld { _ in defer { seen += 1 }; return seen % held > 0 }
        web.releaseHeld(with: Self.remote("play", time: 55, edge: 0))
        runMain(upTo: 0.4) { false }
        XCTAssertFalse(coordinator.playsLiveRadio, "a late answer made the song radio")
        poll(Self.song("play").replacingOccurrences(of: #""time":0"#, with: #""time":80"#))
        coordinator.sendLockScreenCommand("pause")
        XCTAssertGreaterThan(unit.position, 75)
    }

    /// LMS went on to a song before the radio's save was answered.
    func testRadiosZeroIsNotSavedForAnotherTrack() {
        playRadio()
        store.save(index: 3, position: 30, at: Date())
        status = Self.song("play")
        coordinator.saveCurrentPositionForRecovery()
        runMain(upTo: 1) { false }
        XCTAssertNotEqual(unit.index, 2)
    }

    private func checkThePlaceIsRestored(_ reply: String, line: UInt = #line) {
        status = reply
        store.save(index: 2, position: 30, at: Date())
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty }, "not restored", line: line)
        XCTAssertTrue(jumps.first?.contains(#""timeOffset":30"#) == true, "\(jumps)", line: line)
        XCTAssertEqual(sent(Self.stop), [], line: line)
    }

    func testAStoppedSongIsRestored() { checkThePlaceIsRestored(Self.song("stop")) }
    func testAPausedSongIsRestored() { checkThePlaceIsRestored(Self.song("pause")) }
    func testASongIsRestoredWithoutAnAnswerFromLMS() { checkThePlaceIsRestored("") }
    /// LMS shows a podcast without its length once it has forgotten the player.
    func testAForgottenPodcastIsRestored() { checkThePlaceIsRestored(Self.remote("stop")) }
}
