import XCTest
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Opening the app on a paused player never ends in sound (bd pwi1): live
/// radio is not loaded again, and a song whose stream fails is stopped, not
/// skipped. A Play always wins.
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

    /// Paused 30 s into track 2; `live`: what LMS said about it while it played (nil: the app never heard).
    private func savePlace(live: Bool?) {
        store.save(index: 2, position: 30, at: Date())
        if let live = live { store.setLiveTrack(live ? "-7" : nil, at: 2) }
    }

    private func openApp() {
        coordinator.pendingRecoveryTrigger = .appOpen
        coordinator.handlePendingRecovery()
        XCTAssertTrue(isMuted, "precondition: muted")
    }

    private func waitUntilSettled(line: UInt = #line) {
        XCTAssertTrue(runMain(upTo: 8) { !self.coordinator.silentRecoveryOwnsMute && !self.isMuted }, "left muted", line: line)
    }

    // MARK: - Live radio

    func testPausedRadioIsNotLoadedWhenTheAppOpens() {
        savePlace(live: true)
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps, [])
        XCTAssertFalse(isPlaying)

        // Play on the phone: from now, at once.
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 4) { !self.sent(#"["pause","0"]"#).isEmpty || !self.jumps.isEmpty }, "Play sent nothing")
        XCTAssertEqual(sent("timeOffset"), [])
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying && !self.isMuted }, "Play is silent")
    }

    /// Paused on LMS, a Play in Material would only unpause a stream that is gone.
    func testRadioStillPausedOnLMSIsStopped() {
        status = Self.remote("pause", time: 30, edge: 0)
        savePlace(live: true)
        openApp()
        waitUntilSettled()
        XCTAssertEqual(jumps, [])
        XCTAssertEqual(sent(Self.stop).count, 1)

        // Play in Material.
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying }, "Play in Material is silent")
        runMain(upTo: 1) { false }
        XCTAssertTrue(isPlaying && !isMuted)
        XCTAssertEqual(sent(#"["pause","1"]"#), [])
    }

    func testPlayAfterADeadConnectionStartsRadioWithoutAnOffset() {
        savePlace(live: true)
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps[0].contains(#"["playlist","jump",2,1,0]"#), jumps[0])
    }

    func testPlayWhileTheAppAsksAboutThePausedRadioWins() {
        savePlace(live: true)
        web.holdRequests(containing: #"["status","-",1]"#)
        openApp()
        XCTAssertTrue(runMain(upTo: 3) { self.web.heldCount > 0 }, "precondition: LMS is asked")
        coordinator.sendLockScreenCommand("play")
        web.releaseHeld(with: Self.remote("stop"))
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertFalse(isMuted)
        XCTAssertEqual(sent("timeOffset"), [])
        XCTAssertEqual(sent(Self.stop), [])
    }

    // MARK: - A podcast keeps its place

    /// LMS forgot the player: its status shows a podcast without a duration, like radio.
    func testAPodcastKeepsItsPlace() {
        savePlace(live: false)
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps[0].contains(#""timeOffset":30"#), jumps[0])
    }

    /// Saved by a version that did not note it: as before.
    func testAnUnknownTrackKeepsItsPlace() {
        savePlace(live: nil)
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps[0].contains(#""timeOffset":30"#), jumps[0])
    }

    func testASongKeepsItsPlaceWhenLMSDoesNotAnswerTheStatus() {
        status = ""
        savePlace(live: false)
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps[0].contains(#""timeOffset":30"#), jumps[0])
    }

    /// The app notes it from its status poll, from LMS's own word for it.
    func testTheStatusPollNotesLiveRadio() {
        store.save(index: 2, position: 30, at: Date())
        func poll(_ reply: String, until done: () -> Bool) -> Bool {
            status = reply
            coordinator.fetchServerTime()
            return runMain(upTo: 2, until: done)
        }
        var live: String? { store.resumeUnit().liveTrack }
        XCTAssertFalse(poll(Self.remote("play", time: 5)) { live != nil }, "a podcast without a duration is taken for radio")
        XCTAssertTrue(poll(Self.remote("play", time: 5, edge: 0)) { live == "-7" }, "radio was not noted")
        XCTAssertFalse(poll(Self.remote("stop")) { live != "-7" }, "LMS forgot the station: that says nothing")
        XCTAssertTrue(poll(Self.remote("play", time: 5, extra: #","duration":60"#)) { live == nil }, "a podcast is taken for radio")
    }

    /// Radio was at this place in the queue; now it is a song (review, blocker 3).
    func testASongWhereRadioWasKeepsItsPlace() {
        savePlace(live: true)
        status = Self.song("stop")
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps[0].contains(#""timeOffset":30"#), jumps[0])
    }

    func testAnotherRemoteTrackWhereRadioWasKeepsItsPlace() {
        savePlace(live: true)
        status = Self.remote("stop", id: -8)
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        XCTAssertTrue(jumps[0].contains(#""timeOffset":30"#), jumps[0])
    }

    /// A Play does not ask LMS first: the note is gone once LMS starts another stream.
    func testANewStreamEndsTheNoteAboutRadio() {
        savePlace(live: true)
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying })
        store.save(position: 12, at: Date())   // paused before LMS was asked about it
        XCTAssertNil(store.resumeUnit().liveTrack)
    }

    // MARK: - A stream that fails

    private func openAppOnASong() {
        status = Self.song("stop")
        savePlace(live: false)
        openApp()
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps.isEmpty })
        status = Self.song("play")   // LMS starts it
    }

    func testASongThatDoesNotOpenEndsStoppedAndKeepsItsPlace() {
        openAppOnASong()
        web.holdRequests(containing: Self.stop)
        sendSong(path: "/nothing")
        XCTAssertTrue(runMain(upTo: 8) { self.web.heldCount(containing: Self.stop) > 0 }, "LMS was not stopped")
        // LMS had already started the next song.
        sendSong()
        runMain(upTo: 1) { false }
        XCTAssertTrue(isMuted, "the next song is heard")
        status = Self.song("stop")
        web.releaseHeld(with: #"{"result":{}}"#)
        coordinator.didStopStream()
        waitUntilSettled()
        XCTAssertFalse(isPlaying)
        XCTAssertEqual(slim.count(of: "STMn"), 0, "LMS was sent on to the next song")

        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 5) { self.jumps.count == 2 }, "Play did not go back to the song")
        XCTAssertTrue(jumps.last!.contains(#""timeOffset":30"#), jumps.last!)
        XCTAssertFalse(isMuted)
    }

    func testAStreamThatNeverPlaysEndsStopped() {
        SlimProtoCoordinator.silentStreamChecks = 2
        openAppOnASong()
        XCTAssertTrue(runMain(upTo: 5) { !self.sent(Self.stop).isEmpty }, "LMS was not stopped")
        status = Self.song("stop")
        waitUntilSettled()
        XCTAssertEqual(store.resumeUnit().position, 30)
        XCTAssertEqual(store.resumeUnit().index, 2)
    }

    func testPlayWhileLMSIsBeingStoppedWins() {
        SlimProtoCoordinator.silentStreamChecks = 2
        web.holdRequests(containing: Self.stop)
        openAppOnASong()
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount(containing: Self.stop) > 0 }, "precondition: LMS is being stopped")
        coordinator.sendLockScreenCommand("play")
        XCTAssertFalse(isMuted)
        XCTAssertTrue(runMain(upTo: 5) { self.jumps.count == 2 }, "Play was lost")
        XCTAssertTrue(jumps.last!.contains(#""timeOffset":30"#), jumps.last!)
        sendSong()
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying && !self.isMuted }, "Play is silent")
    }

    /// LMS's own second try is not a person's choice (review, blocker 1).
    func testASecondStreamFromLMSIsPausedUnheard() {
        openAppOnASong()
        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: UInt8(ascii: "0"))   // never gets to play
        runMain(upTo: 0.5) { false }
        coordinator.didStopStream()
        sendSong()
        XCTAssertTrue(runMain(upTo: 12) { !self.isMuted || !(self.sent(#"["pause","1"]"#) + self.sent(Self.stop)).isEmpty })
        XCTAssertTrue(isMuted, "LMS's second try is heard")
        status = Self.song("stop")
        coordinator.didStopStream()
        waitUntilSettled()
        XCTAssertFalse(isPlaying)
    }

    /// The answer to the stop is lost and another song is picked elsewhere (review, blocker 2).
    func testASongPickedAfterTheStopIsNotStopped() {
        SlimProtoCoordinator.silentStreamChecks = 2
        web.holdRequests(containing: Self.stop)
        openAppOnASong()
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount(containing: Self.stop) == 1 }, "precondition: LMS is being stopped")
        status = Self.song("play", id: 42)
        web.closeHeld { $0.contains(Self.stop) }
        runMain(upTo: 4) { false }
        XCTAssertEqual(sent(Self.stop).count, 1, "the picked song was stopped")
    }

    /// Picked before the app asked: not stopped either.
    func testAnotherSongThanTheRestoredOneIsNotStopped() {
        SlimProtoCoordinator.silentStreamChecks = 2
        openAppOnASong()
        status = Self.song("play", id: 42)
        runMain(upTo: 3) { false }
        XCTAssertEqual(sent(Self.stop), [])
    }

    func testASyncGroupIsNotStopped() {
        SlimProtoCoordinator.silentStreamChecks = 2
        openAppOnASong()
        status = Self.song("play", extra: #","sync_master":"02:00:00:00:00:01","sync_slaves":"02:00:00:00:00:02""#)
        waitUntilSettled()
        XCTAssertEqual(sent(Self.stop), [])
    }

    /// LMS can't be asked: muted for as long as that lasts, past the mute's
    /// ceiling (20 s); what LMS then starts is paused unheard, and the next
    /// Play from any controller is heard (review, blocker 4).
    func testStaysMutedUntilLMSIsKnownToBeSilentAndNoLonger() {
        SlimProtoCoordinator.silentStreamChecks = 2
        openAppOnASong()
        status = ""
        XCTAssertFalse(runMain(upTo: 23) { !self.isMuted }, "unmuted without knowing that LMS is silent")
        XCTAssertEqual(sent(Self.stop), [])

        sendSong()   // the late stream
        XCTAssertTrue(runMain(upTo: 5) { !self.isMuted || !self.sent(#"["pause","1"]"#).isEmpty })
        XCTAssertTrue(isMuted, "the late stream is heard")
        coordinator.didPauseStream()
        waitUntilSettled()

        coordinator.didResumeStream()   // Play in Material: strm 'u'
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying && !self.isMuted }, "Play is silent")
    }

    func testUnmutesOnceLMSSaysItIsSilent() {
        SlimProtoCoordinator.silentStreamChecks = 2
        openAppOnASong()
        status = ""
        XCTAssertFalse(runMain(upTo: 4) { !self.isMuted })
        status = Self.song("stop")
        waitUntilSettled()
        sendSong()   // Play in Material
        XCTAssertTrue(runMain(upTo: 5) { self.isPlaying && !self.isMuted }, "Play is silent")
        runMain(upTo: 1) { false }
        XCTAssertEqual(sent(#"["pause","1"]"#), [])
    }
}
