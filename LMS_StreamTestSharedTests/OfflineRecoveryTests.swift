import XCTest
import Foundation
import Network
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Keep Playing Offline through the real coordinator and decoder, against a
/// SlimProto listener and a web listener on 127.0.0.1. The saved copies are
/// silent WAVs written to a made-up server's folder.
final class OfflineRecoveryTests: XCTestCase {

    private struct Song {
        let title: String
        let duration: Double
        /// Length of the saved copy (nil: none).
        var copySeconds: Int? = nil
        var copyRate: UInt32 = 44_100
    }

    private static let uuid = "cccccccc-3333-4333-8333-cccccccccccc"   // made up

    private let settings = SettingsManager.shared
    private let store = RecoveryStore.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slim: Int, web: Int, https: Bool, active: SettingsManager.ServerType,
                        backupOn: Bool, failover: Bool)?
    private var slim: SlimServer!
    private var web: WebServer!
    private let waits = AppWaits()
    private var downloads: [StallingStream] = []

    private var folder: URL { LifeboatCache.defaultRoot.appendingPathComponent(Self.uuid, isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort, settings.serverWebUseHTTPS,
                 settings.currentActiveServer, settings.isBackupServerEnabled, settings.automaticFailoverEnabled)
        slim = try SlimServer()
        web = try WebServer()
        AudioManager.shared.slimClient?.endSessionForReset()
        for key in RecoveryStore.allDefaultsKeys.union(ServerIdentityStore.allDefaultsKeys).union(["SyncGroupID", "SeamlessReconnect"]) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        settings.automaticFailoverEnabled = false
        settings.isBackupServerEnabled = false
        settings.currentActiveServer = .primary
        settings.serverWebUseHTTPS = false
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = slim.port
        settings.serverWebPort = web.port
        settings.lifeboatMode = 2
    }

    override func tearDown() {
        waits.putBack()
        AudioManager.shared.slimClient?.endSessionForReset()
        slim?.stop()
        web?.stop()
        downloads.forEach { $0.stop() }
        try? FileManager.default.removeItem(at: folder)
        if let saved {
            settings.serverHost = saved.host
            settings.serverSlimProtoPort = saved.slim
            settings.serverWebPort = saved.web
            settings.serverWebUseHTTPS = saved.https
            settings.isBackupServerEnabled = saved.backupOn
            settings.automaticFailoverEnabled = saved.failover
            settings.currentActiveServer = saved.active
        }
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
        super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func pass(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        runMain(upTo: seconds + 1) { Date() >= until }
    }

    private var audio: AudioManager { AudioManager.shared }

    private var coordinator: SlimProtoCoordinator {
        if let existing = AudioManager.shared.slimClient { return existing }
        let made = SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(made)
        return made
    }

    /// The made-up server's queue holds `songs` from playlist index `first`,
    /// with the copies they name already saved, and we are connected to it.
    private func connect(songs: [Song], first: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws {
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tracks = songs.enumerated().map { offset, song in
            LifeboatCache.Track(index: first + offset, id: "\(1000 + first + offset)", title: song.title, artist: "", album: "",
                                duration: song.duration, remote: false)
        }
        for (track, song) in zip(tracks, songs) {
            guard let seconds = song.copySeconds else { continue }
            try WebServer.silentWAV(seconds: seconds, rate: song.copyRate)
                .write(to: folder.appendingPathComponent("\(track.id).audio"))
        }
        let plan = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tracks))
        try JSONSerialization.data(withJSONObject: ["tracks": plan, "streamFormat": "WAV", "replayGainApplied": false, "currentIndex": first])
            .write(to: folder.appendingPathComponent("plan.json"))

        let mac = settings.playerMACAddress
        web.respond { [weak self] body in
            if body.contains("serverstatus") {
                return (200, #"{"result":{"uuid":"\#(Self.uuid)","players_loop":[{"playerid":"\#(mac)","connected":1}]}}"#)
            }
            // The app's own plan request: unless a test answers it, the saved plan stands.
            if body.contains(#"["status","-",41"#) { return (200, self?.planReply ?? "{}") }
            return self?.queueReply?(body).map { (200, $0) }
        }
        let before = slim.connectionCount
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { self.slim.helo(ofConnection: before) != nil }, "precondition: connected", file: file, line: line)
        speak()
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .verified(ServerIdentity(uuid: Self.uuid)!) },
                      "precondition: the server is verified", file: file, line: line)
    }
    private var planReply: String?
    private var lmsStopped = false        // read on the web server's queue, like the next
    private var playedElsewhere = false   // LMS plays song 600 from its start (its time: what we report, paused at 3 s)
    private var listenersVolume: Double?   // `mixer volume` in LMS's status
    private var queueReply: ((String) -> String?)?   // read on the web server's queue; set before it is asked

    private func speak() {
        let payload = Array("vers9.0.0".utf8)
        slim.send(Data([0, UInt8(payload.count)] + payload), thenClose: false)
    }

    /// A frame every 2 s, as LMS polls a connected player.
    private func staysLive() {
        guard Date().timeIntervalSince(lastSpoke) > 2 else { return }
        lastSpoke = Date()
        speak()
    }
    private var lastSpoke = Date.distantPast

    /// The server is gone: nothing answers, nothing accepts.
    private func goOffline(file: StaticString = #filePath, line: UInt = #line) {
        slim.stop()
        web.stop()
        downloads.forEach { $0.stop() }
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: offline", file: file, line: line)
    }

    /// LMS's strm 's' for the 20 s stream the test server has.
    private func strm(autostart: Character = "1") {
        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: autostart.asciiValue!)
    }

    /// LMS's strm 's' for a stream of this length.
    private func strm(downloading seconds: Int) throws {
        let download = try StallingStream(audioSeconds: seconds, ofSeconds: seconds)
        downloads.append(download)
        coordinator.didStartDirectStream(url: download.url, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
    }

    /// Exactly one jump went out: to `index`, at `seconds` into the song.
    private func assertOneJump(to index: Int, at seconds: Double, within: Double = 1.5,
                               file: StaticString = #filePath, line: UInt = #line) {
        pass(2)
        let all = jumps()
        XCTAssertEqual(all.count, 1, "\(all)", file: file, line: line)
        XCTAssertTrue(all.first?.contains(#""jump",\#(index),1,0,"#) ?? false, "\(all)", file: file, line: line)
        XCTAssertEqual(offset(ofJump: all.first), seconds, accuracy: within, "\(all)", file: file, line: line)
    }

    private func offset(ofJump jump: String?) -> Double {
        guard let jump = jump, let key = jump.range(of: #""timeOffset":"#) else { return -1 }
        return Double(jump[key.upperBound...].prefix { "0123456789.".contains($0) }) ?? -1
    }

    private func jumps() -> [String] { web.requests(since: 0).filter { $0.contains(#""jump""#) } }

    // tvOS has no Keep Playing Offline: only the tests that need no saved copies run there.
    #if os(iOS)
    // MARK: - Short songs

    /// Copies decode in a moment: with songs shorter than the decoder's
    /// buffer several would fit behind the playing one.
    func testShortSongsPlayOnceEachOfflineUnderTheirOwnTitle() throws {
        let songs = (0..<5).map { Song(title: "Song \($0)", duration: 3, copySeconds: 3) }
        try connect(songs: songs)
        goOffline()
        coordinator.playSavedTrackOffline(index: 0)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the copy plays")
        for (index, song) in songs.enumerated() {
            XCTAssertTrue(runMain(upTo: 7) { self.store.index().value == index }, "song \(index) never started (at \(String(describing: store.index().value)))")
            pass(1.5)
            XCTAssertEqual(store.index().value, index)
            XCTAssertEqual(audio.getNowPlayingManager().getCurrentTrackTitle(), song.title)
            XCTAssertEqual(coordinator.getCurrentInterpolatedTime().time, 1.5, accuracy: 0.9, "the clock of song \(index)")
        }
        XCTAssertTrue(runMain(upTo: 6) { self.audio.getPlayerState() != "Playing" }, "a song played again after the last one")
    }

    // MARK: - Where LMS is moved to

    /// Answers `status <from> <count>` for a queue with these ids, as LMS does.
    private func queueHolds(_ ids: [String], current: Int = 0) {
        queueReply = { [weak self] body in
            if body.contains(#"["stop"]"#), let self = self {   // as LMS: strm 'q', and then it is stopped
                DispatchQueue.main.async { self.strm("q") }
            }
            if body.contains(#"["stop"]"#) || body.contains(#""jump""#) { return #"{"result":{}}"# }
            if self?.playedElsewhere == true, body.contains(#""status","-","#) {
                return #"{"result":{"mode":"play","time":3.4,"playlist repeat":0,"playlist_cur_index":600,"playlist_tracks":\#(ids.count),"playlist_loop":[{"playlist index":600,"id":\#(ids[600])}]}}"#
            }
            guard let match = body.range(of: #""status",\d+,\d+"#, options: .regularExpression) else { return nil }
            let numbers = body[match].split(separator: ",").compactMap { Int($0) }
            let (from, count) = (numbers[0], numbers[1])
            let mode = self?.lmsStopped == true ? "stop" : "play"
            let head = #"{"result":{"mode":"\#(mode)","time":1,"playlist repeat":0,"playlist_cur_index":\#(current),"playlist_tracks":\#(ids.count)"#
            guard from < ids.count else { return head + "}}" }
            let rows = (from..<min(ids.count, from + count)).map { #"{"playlist index":\#($0),"id":\#(ids[$0])}"# }
            return head + #","playlist_loop":["# + rows.joined(separator: ",") + "]}}"
        }
    }

    /// The copy of the first of `songs`, at playlist index 600, plays while
    /// the connection is down; `offline` runs, then the server is back.
    private func playSong600OfflineAndReconnect(songs: [Song] = [Song(title: "Far down", duration: 60, copySeconds: 60)],
                                                offline: (() -> Void)? = nil) throws {
        if offline == nil { SlimProtoConnectionManager.reconnectDelay = 0.3 }   // the fourth failure in a row waits 10 s
        try connect(songs: songs, first: 600)
        let port = slim.port
        slim.stop()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: the connection dropped")
        coordinator.playSavedTrackOffline(index: 600)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the copy plays")
        offline?()
        slim = try SlimServer(port: port)
        XCTAssertTrue(runMain(upTo: 40) { self.slim.helo(ofConnection: 0) != nil }, "precondition: reconnected")
        speak()
    }

    /// A queue of 3,000 with song 1600 at `index`.
    private func queueOf3000(song1600At index: Int) -> [String] {
        (0..<3000).map { $0 == index ? "1600" : "\(5000 + $0)" }
    }

    func testBackOnlineLMSIsMovedToASongFarDownTheQueue() throws {
        queueHolds((0..<700).map { "\(1000 + $0)" })
        try playSong600OfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "LMS was not moved to the song")
        let playhead = audio.getAudioPlayerTimeForFallback()
        assertOneJump(to: 600, at: playhead)
        XCTAssertEqual(audio.getPlayerState(), "Playing", "the music stopped")
    }

    func testBackOnlineASongThatMovedFarAwayIsFound() throws {
        queueHolds(queueOf3000(song1600At: 2600))
        try playSong600OfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "LMS was not moved to the song")
        assertOneJump(to: 2600, at: audio.getAudioPlayerTimeForFallback())
    }

    /// A part of the queue got no answer: the song may be in it.
    func testBackOnlineASongIsNotGivenUpWhilePartOfTheQueueIsUnread() throws {
        queueHolds(queueOf3000(song1600At: 2600))
        let whole = queueReply
        queueReply = { $0.contains(#""status",500,"#) ? "no answer" : whole?($0) }
        try playSong600OfflineAndReconnect()
        pass(5)
        XCTAssertEqual(audio.getPlayerState(), "Playing", "the music stopped")
        XCTAssertEqual(jumps(), [])
    }

    /// The song moved to where a shorter one was: it has not ended.
    func testBackOnlineAMovedSongIsJudgedByItsOwnLength() throws {
        queueHolds((0..<700).map { $0 == 601 ? "1600" : "\(5000 + $0)" })
        try playSong600OfflineAndReconnect(songs: [Song(title: "Long", duration: 60, copySeconds: 60),
                                                   Song(title: "Short", duration: 3, copySeconds: 3)],
                                           offline: { self.pass(4) })
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "LMS was not moved to the song")
        assertOneJump(to: 601, at: audio.getAudioPlayerTimeForFallback())
    }

    /// LMS forgot the player: it loads its queue in another order and starts it from the top.
    private func lmsStartsTheQueueAgain(autostart: Character = "1") throws -> StallingStream {
        let first = try StallingStream(audioSeconds: 60, ofSeconds: 60)
        coordinator.didStartDirectStream(url: first.url, format: "WAV", startTime: 0, replayGain: 1, autostart: autostart.asciiValue!)
        return first
    }

    func testAForgottenPlayerIsMovedToTheSongItsCopyPlays() throws {
        queueHolds(queueOf3000(song1600At: 2600))
        try playSong600OfflineAndReconnect(offline: { self.pass(4) })
        let heard = coordinator.getCurrentTimeForSaving()
        let first = try lmsStartsTheQueueAgain()
        defer { first.stop() }
        XCTAssertTrue(audio.isSilentRecoveryMuted, "precondition: taken for a forgotten player's restart")
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "the song was taken for a removed one")
        assertOneJump(to: 2600, at: heard)
    }

    /// Paused at about 3 s while offline, then LMS starts its queue again.
    private func pauseOfflineThenLMSForgets(autostart: Character = "1") throws -> StallingStream {
        try playSong600OfflineAndReconnect(offline: {
            self.pass(3)
            self.coordinator.offlinePlayerCommand("pause")
        })
        XCTAssertTrue(coordinator.lifeboatPausedLocally, "precondition: paused offline")
        XCTAssertTrue(runMain(upTo: 3) { self.coordinator.connectionIsLive }, "precondition: the server was heard")
        coordinator.didStopStream()   // LMS restarts with 'q', then 's'
        let first = try lmsStartsTheQueueAgain(autostart: autostart)
        XCTAssertTrue(coordinator.keepsPausedPlace, "precondition: taken for a forgotten player's restart")
        return first
    }

    /// The same; answers whether that was heard.
    private func pausedOfflineThenForgotten(autostart: Character = "1", listenFor seconds: TimeInterval) throws -> Bool {
        let first = try pauseOfflineThenLMSForgets(autostart: autostart)
        defer { first.stop() }
        return runMain(upTo: seconds) { self.audio.getPlayerState() == "Playing" && !self.audio.isSilentRecoveryMuted }
    }

    private func stops() -> Int { web.requests(since: 0).filter { $0.contains(#"["stop"]"#) }.count }
    private var audibleJumps: [String] { jumps().filter { $0.contains(#",1,0"#) } }
    private var pointed: Bool { jumps().contains { $0.contains(#""jump",600,1,1"#) } }

    /// LMS is stopped, and only a silent move of the stopped player to the
    /// paused song goes out. The phone stays as it was.
    func testAForgottenPlayerPausedOfflineIsStoppedAndPutOnThePausedSong() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 4), "a paused listener heard music")
        XCTAssertEqual(stops(), 1)
        XCTAssertTrue(pointed, "\(jumps())")
        XCTAssertEqual(jumps().count, 1, "\(jumps())")
        XCTAssertEqual(audio.getPlayerState(), "Paused")
        XCTAssertEqual(store.index().value, 600)
        XCTAssertEqual(store.position().value, 3, accuracy: 1.5)
        XCTAssertEqual(coordinator.getCurrentInterpolatedTime().time, 3, accuracy: 1.5, "the lock screen lost the place")
    }

    /// LMS's 'u' for its restart arrives after the answer to our stop.
    func testALateUnpauseOfTheRestartIsNotHeard() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        let first = try pauseOfflineThenLMSForgets(autostart: "0")
        defer { first.stop() }
        pass(1)
        strm("u")
        XCTAssertFalse(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "a paused listener heard music")
        XCTAssertEqual(audibleJumps, [])
    }

    /// On a player that is not stopped, the silent move would play.
    func testThePausedSongIsNotPointedAtWhenLMSPlaysAgain() throws {
        queueHolds((0..<700).map { "\(1000 + $0)" })   // says "play"
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 3), "a paused listener heard music")
        XCTAssertEqual(jumps(), [])
    }

    /// Opening the app restores nothing over it.
    func testOpeningTheAppKeepsThePausedPlace() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        coordinator.pendingRecoveryTrigger = .appOpen
        coordinator.handlePendingRecovery()
        pass(3)
        XCTAssertEqual(audibleJumps, [])
        XCTAssertTrue(coordinator.keepsPausedPlace)
        XCTAssertFalse(audio.isSilentRecoveryMuted)
    }

    /// The connection dropped as a jump was to go out: it starts over every
    /// 0.25 s, and a pause made offline meanwhile ends that.
    func testAJumpThatStartsOverEndsWithAPauseOffline() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        try playSong600OfflineAndReconnect(offline: {
            self.coordinator.performPlaylistRecovery(shouldPlay: true)
            self.pass(1)
            self.coordinator.offlinePlayerCommand("pause")
        })
        // LMS did not forget us here: it is moved to our place, muted.
        XCTAssertTrue(runMain(upTo: 4) { !self.audibleJumps.isEmpty }, "precondition: LMS is moved to us")
        XCTAssertTrue(audio.isSilentRecoveryMuted, "a paused listener hears the jump")
    }

    func testPlayOnThePhoneGoesToThePausedPlaceWhereverItIsNow() throws {
        lmsStopped = true
        queueHolds(queueOf3000(song1600At: 2600))
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 3), "a paused listener heard music")
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 1) { self.audio.getPlayerState() == "Playing" && !self.audio.isSilentRecoveryMuted }, "Play is not heard")
        XCTAssertTrue(runMain(upTo: 6) { !self.audibleJumps.isEmpty }, "LMS was not moved")
        pass(1)
        XCTAssertEqual(audibleJumps.count, 1, "\(audibleJumps)")
        XCTAssertTrue(audibleJumps[0].contains(#""jump",2600,1,0,"#), "\(audibleJumps)")
        XCTAssertEqual(offset(ofJump: audibleJumps[0]), 3, accuracy: 1.5)
    }

    /// Pressed before LMS has answered the stop, and twice.
    func testPlayPressedAtOnceGoesToThePausedPlace() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        let first = try pauseOfflineThenLMSForgets()
        defer { first.stop() }
        coordinator.sendLockScreenCommand("play")
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 6) { !self.audibleJumps.isEmpty }, "LMS was not moved")
        pass(1)
        XCTAssertEqual(audibleJumps.count, 1, "\(jumps())")
        XCTAssertTrue(audibleJumps[0].contains(#""jump",600,1,0,"#))
        XCTAssertEqual(audio.getPlayerState(), "Playing")
    }

    /// Back online, but LMS's restart has not come yet.
    func testPlayPressedBeforeTheRestartIsNotLost() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        try playSong600OfflineAndReconnect(offline: {
            self.pass(3)
            self.coordinator.offlinePlayerCommand("pause")
        })
        XCTAssertTrue(runMain(upTo: 3) { self.coordinator.connectionIsLive }, "precondition: the server was heard")
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 1) { self.audio.getPlayerState() == "Playing" }, "Play did nothing")
        XCTAssertTrue(runMain(upTo: 6) { !self.audibleJumps.isEmpty }, "LMS was not moved")
        assertOneJump(to: 600, at: 3, within: 3)
    }

    func testPauseAfterPlayKeepsThePlaceAgain() throws {
        queueHolds((0..<700).map { "\(1000 + $0)" })
        let whole = queueReply
        queueReply = { $0.contains(#"["stop"]"#) ? "no answer" : whole?($0) }   // LMS is not stopped yet
        let first = try pauseOfflineThenLMSForgets()
        defer { first.stop() }
        coordinator.sendLockScreenCommand("play")
        pass(0.5)
        coordinator.sendLockScreenCommand("pause")
        XCTAssertFalse(runMain(upTo: 4) { self.audio.getPlayerState() == "Playing" }, "played after Pause")
        XCTAssertEqual(audibleJumps, [])
        XCTAssertTrue(coordinator.keepsPausedPlace)
    }

    /// Next counts from the paused song, wherever LMS is, and nothing mutes it.
    func testNextOnThePhoneGoesFromThePausedSong() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        let first = try pauseOfflineThenLMSForgets()
        defer { first.stop() }
        coordinator.sendLockScreenCommand("next")
        XCTAssertTrue(runMain(upTo: 5) { !self.audibleJumps.isEmpty }, "Next was lost: \(web.requests(since: 0).suffix(5))")
        try theNextSongIsHeard()
    }

    private func theNextSongIsHeard() throws {
        XCTAssertEqual(audibleJumps.count, 1, "\(jumps())")
        XCTAssertTrue(audibleJumps[0].contains(#""jump",601,1,0"#), "\(jumps())")
        XCTAssertFalse(coordinator.keepsPausedPlace)
        coordinator.didStopStream()
        let next = try lmsStartsTheQueueAgain()
        defer { next.stop() }
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" && !self.audio.isSilentRecoveryMuted }, "the next song is not heard")
    }

    /// Play, and Next before LMS was moved.
    func testNextRightAfterPlayIsNotLost() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        let answers = holdAnswers { $0.contains(#""status""#) }
        coordinator.sendLockScreenCommand("play")
        pass(0.3)
        coordinator.sendLockScreenCommand("next")
        pass(0.3)
        answers.signal()
        XCTAssertTrue(runMain(upTo: 5) { !self.audibleJumps.isEmpty }, "Next was lost")
        pass(1)
        try theNextSongIsHeard()
    }

    /// The web server's answers to the first request that fits (and what
    /// comes after it) wait for a signal.
    private func holdAnswers(to fits: @escaping (String) -> Bool) -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        let whole = queueReply
        var held = false
        queueReply = { body in
            let answer = whole?(body)
            if !held, fits(body) {
                held = true
                _ = gate.wait(timeout: .now() + 1.8)
            }
            return answer
        }
        return gate
    }

    /// Play in Material, and Pause on the phone before we know what LMS plays.
    func testPauseBeatsAPlayInMaterialStillBeingLookedInto() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        playedElsewhere = true
        let answers = holdAnswers { $0.contains(#""status","-""#) }
        let started = try lmsStartsTheQueueAgain()
        defer { started.stop() }
        pass(0.3)
        coordinator.sendLockScreenCommand("pause")
        answers.signal()
        XCTAssertFalse(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "played after Pause")
        XCTAssertEqual(stops(), 2)
        XCTAssertTrue(coordinator.keepsPausedPlace)
        XCTAssertEqual(audibleJumps, [])
    }

    /// The paused song, then at once another one in Material: the first
    /// answer is not about the second stream.
    func testAnAnswerAboutOneStreamDoesNotDecideTheNext() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        playedElsewhere = true
        let answers = holdAnswers { $0.contains(#""status","-""#) }
        let first = try lmsStartsTheQueueAgain()
        defer { first.stop() }
        pass(0.3)
        coordinator.didStopStream()
        let second = try lmsStartsTheQueueAgain()
        defer { second.stop() }
        playedElsewhere = false
        let whole = queueReply
        queueReply = { $0.contains(#""status","-""#) ? #"{"result":{"mode":"play","time":0,"playlist_cur_index":5,"playlist_tracks":700,"playlist_loop":[{"playlist index":5,"id":1005}]}}"# : whole?($0) }
        answers.signal()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.keepsPausedPlace && self.audio.getPlayerState() == "Playing" }, "the second song is not heard")
        XCTAssertEqual(audibleJumps, [], "went back to the paused song")
    }

    /// Play in Material was recognised: the music plays, and LMS is being
    /// asked where the song is now.
    private func playInMaterialUntilTheQueueIsAsked() throws -> (StallingStream, DispatchSemaphore) {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        playedElsewhere = true
        let answers = holdAnswers { $0.range(of: #""status",\d"#, options: .regularExpression) != nil }
        let started = try lmsStartsTheQueueAgain()
        XCTAssertTrue(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "precondition: Play was recognised")
        return (started, answers)
    }

    func testStopInMaterialRightAfterItsPlay() throws {
        let (started, answers) = try playInMaterialUntilTheQueueIsAsked()
        defer { started.stop() }
        coordinator.didStopStream()
        answers.signal()
        pass(0.3)
        XCTAssertFalse(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "played after Stop")
        XCTAssertTrue(coordinator.keepsPausedPlace)
        XCTAssertEqual(audibleJumps, [])
    }

    /// LMS buffers a stream we never open: it has to be stopped.
    func testPauseOnThePhoneRightAfterPlayInMaterial() throws {
        let (started, answers) = try playInMaterialUntilTheQueueIsAsked()
        defer { started.stop() }
        coordinator.sendLockScreenCommand("pause")
        answers.signal()
        pass(0.3)
        XCTAssertFalse(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "played after Pause")
        XCTAssertEqual(stops(), 2)
        XCTAssertEqual(audibleJumps, [])
    }

    func testAnotherSongRightAfterPlayInMaterial() throws {
        let (started, answers) = try playInMaterialUntilTheQueueIsAsked()
        defer { started.stop() }
        let whole = queueReply
        queueReply = { $0.contains(#""status","-""#) ? #"{"result":{"mode":"play","time":0,"playlist_cur_index":5,"playlist_tracks":700,"playlist_loop":[{"playlist index":5,"id":1005}]}}"# : whole?($0) }
        coordinator.didStopStream()
        let other = try lmsStartsTheQueueAgain()
        defer { other.stop() }
        answers.signal()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.keepsPausedPlace && self.audio.getPlayerState() == "Playing" }, "the other song is not heard")
        XCTAssertEqual(audibleJumps, [], "went back to the paused song")
    }

    /// The answer to our stop overtook LMS's restart: its late 's' and 'q' do not lose Next.
    func testALateRestartDoesNotLoseNext() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        let answers = holdAnswers { $0.range(of: #""status",\d"#, options: .regularExpression) != nil }
        coordinator.sendLockScreenCommand("next")
        pass(0.2)
        let late = try lmsStartsTheQueueAgain()
        defer { late.stop() }
        coordinator.didStopStream()
        answers.signal()
        XCTAssertTrue(runMain(upTo: 5) { !self.audibleJumps.isEmpty }, "Next was lost")
        try theNextSongIsHeard()
    }

    /// LMS's web side is silent: Next can't be carried out, Play still plays.
    func testPlayAfterANextWithoutAnAnswer() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        let whole = queueReply
        queueReply = { $0.contains(#""status""#) ? "no answer" : whole?($0) }
        coordinator.sendLockScreenCommand("next")
        pass(1)
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 1) { self.audio.getPlayerState() == "Playing" }, "Play did nothing")
        pass(3)
        XCTAssertEqual(audio.getPlayerState(), "Playing")
        XCTAssertFalse(jumps().contains { $0.contains(#""jump",601"#) }, "the old Next came after Play")
    }

    /// No answer about LMS's stream: asked again, not guessed.
    func testPlayInMaterialIsAskedAboutAgain() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 2), "a paused listener heard music")
        playedElsewhere = true
        let whole = queueReply
        queueReply = { $0.contains(#""status","-""#) ? "no answer" : whole?($0) }
        let started = try lmsStartsTheQueueAgain()
        defer { started.stop() }
        XCTAssertFalse(runMain(upTo: 1.5) { self.audio.getPlayerState() == "Playing" })
        XCTAssertTrue(coordinator.keepsPausedPlace, "the place was given up without an answer")
        queueReply = whole
        XCTAssertTrue(runMain(upTo: 4) { !self.audibleJumps.isEmpty }, "the paused place was lost")
        XCTAssertTrue(audibleJumps[0].contains(#""jump",600,1,0,"#))
    }

    /// Back online, Play, and only then LMS's restart.
    func testTheRestartAfterPlayDoesNotTakeThePlace() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        try playSong600OfflineAndReconnect(offline: {
            self.pass(3)
            self.coordinator.offlinePlayerCommand("pause")
        })
        XCTAssertTrue(runMain(upTo: 1) { self.coordinator.connectionIsLive }, "precondition: the server was heard")
        coordinator.sendLockScreenCommand("play")
        coordinator.didStopStream()
        let restart = try lmsStartsTheQueueAgain()
        defer { restart.stop() }
        XCTAssertTrue(runMain(upTo: 6) { !self.audibleJumps.isEmpty }, "LMS was not moved")
        XCTAssertFalse(audio.isSilentRecoveryMuted, "muted")
        XCTAssertEqual(audio.getPlayerState(), "Playing")
        assertOneJump(to: 600, at: 3, within: 3)
    }

    /// Play in Material starts the paused song from 0:00: we go to the place instead.
    func testPlayInMaterialGoesToThePausedPlace() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 3), "a paused listener heard music")
        playedElsewhere = true
        let started = try lmsStartsTheQueueAgain()
        defer { started.stop() }
        XCTAssertTrue(runMain(upTo: 3) { !self.audibleJumps.isEmpty }, "the paused place was lost")
        XCTAssertTrue(audibleJumps[0].contains(#""jump",600,1,0,"#))
        XCTAssertEqual(offset(ofJump: audibleJumps[0]), 3, accuracy: 1.5)
        XCTAssertEqual(audio.getPlayerState(), "Playing")
        XCTAssertFalse(coordinator.keepsPausedPlace)
    }

    /// LMS adds the time we report (still the paused 46.7 s) to where its stream starts (rig O47).
    func testPlayFromTheStartIsToldFromASeek() {
        func starts(_ time: Double, id: Int = 102, index: Int = 4) -> Bool {
            SlimProtoCoordinator.startsPausedSong(id: "102", index: 4, reported: 46.7, status: [
                "mode": "play", "time": time, "playlist_cur_index": index, "playlist_loop": [["id": id]]])
        }
        XCTAssertTrue(starts(0))
        XCTAssertTrue(starts(46.7))
        XCTAssertTrue(starts(49))
        XCTAssertFalse(starts(46.7 + 120), "a seek in the paused song")
        XCTAssertFalse(starts(46.7, id: 103))
        XCTAssertFalse(starts(46.7, index: 5))
    }

    /// Another song picked in Material just plays.
    func testAnotherSongPickedInMaterialPlays() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 3), "a paused listener heard music")
        lmsStopped = false
        queueReply = { $0.contains(#""status""#) ? #"{"result":{"mode":"play","time":0,"playlist_cur_index":0,"playlist_tracks":700,"playlist_loop":[{"playlist index":0,"id":1000}]}}"# : nil }
        let picked = try lmsStartsTheQueueAgain()
        defer { picked.stop() }
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.keepsPausedPlace && self.audio.getPlayerState() == "Playing" && !self.audio.isSilentRecoveryMuted }, "the picked song is not heard")
        XCTAssertEqual(audibleJumps, [])
        XCTAssertFalse(coordinator.lifeboatPausedLocally)
    }

    /// No answer to the stop: silent all the same, and asked again.
    func testAStopWithoutAnAnswerIsSentAgain() throws {
        queueReply = { $0.contains(#"["stop"]"#) ? "no answer" : nil }
        XCTAssertFalse(try pausedOfflineThenForgotten(listenFor: 5), "a paused listener heard music")
        XCTAssertGreaterThan(stops(), 1)
        XCTAssertTrue(coordinator.lifeboatPausedLocally)
        XCTAssertEqual(store.index().value, 600)
        XCTAssertEqual(store.position().value, 3, accuracy: 1.5)
    }

    /// The connection drops before LMS answers the stop, and LMS restarts again.
    func testThePausedPlaceSurvivesAnotherDrop() throws {
        lmsStopped = true
        queueHolds((0..<700).map { "\(1000 + $0)" })
        let whole = queueReply
        queueReply = { $0.contains(#"["stop"]"#) ? "no answer" : whole?($0) }
        let first = try pauseOfflineThenLMSForgets()
        defer { first.stop() }
        let heard = { self.audio.getPlayerState() == "Playing" }
        XCTAssertFalse(runMain(upTo: 1, until: heard), "a paused listener heard music")
        let port = slim.port
        slim.stop()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: dropped again")
        queueReply = whole
        slim = try SlimServer(port: port)
        XCTAssertTrue(runMain(upTo: 40) { self.slim.helo(ofConnection: 0) != nil }, "precondition: reconnected")
        speak()
        coordinator.didStopStream()
        let again = try lmsStartsTheQueueAgain()
        defer { again.stop() }
        XCTAssertFalse(runMain(upTo: 4, until: heard), "a paused listener heard music")
        XCTAssertTrue(coordinator.keepsPausedPlace)
        XCTAssertTrue(pointed, "\(jumps())")
        XCTAssertEqual(audibleJumps, [])
        XCTAssertEqual(store.position().value, 3, accuracy: 1.5)
        coordinator.sendLockScreenCommand("next")
        XCTAssertTrue(runMain(upTo: 5) { !self.audibleJumps.isEmpty }, "Next was lost")
        try theNextSongIsHeard()
    }

    /// A strm command without a stream, over the connection.
    private func strm(_ command: Character) {
        let frame = Data([command.asciiValue!, UInt8(ascii: "0"), UInt8(ascii: "w")]) + Data(count: 21)
        slim.send(Data([0, UInt8(frame.count + 4)]) + Data("strm".utf8) + frame, thenClose: false)
    }

    // MARK: - LMS is on a radio station (bd pwi1)

    /// Track 0 is a station, track 1 a song with a copy. The station plays, then the connection drops.
    private func stationPlaysThenTheConnectionDrops() throws -> Int {
        func station(_ mode: String) -> String {
            #"{"result":{"mode":"\#(mode)","player_connected":1,"remote":1,"time":54,"playlist_cur_index":"0","playlist_tracks":2,"playlist_loop":[{"playlist index":0,"id":"-7","live_edge":"0"}]}}"#
        }
        SlimProtoConnectionManager.reconnectDelay = 0.3
        queueReply = { [weak self] body in
            if body.contains(#"["stop"]"#) {
                self?.lmsStopped = true
                DispatchQueue.main.async { self?.strm("q") }
                return #"{"result":{}}"#
            }
            if body.contains(#""jump""#) {   // LMS opens the station again, and starts it once it is loaded
                DispatchQueue.main.async { self?.coordinator.didStopStream(); self?.strm(autostart: "0") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.strm("u") }
                return #"{"result":{}}"#
            }
            if body.contains(#"["pause","1"]"#) {
                DispatchQueue.main.async { self?.coordinator.didPauseStream() }
                return #"{"result":{}}"#
            }
            return body.contains(#"["status""#) ? station(self?.lmsStopped == true ? "stop" : "play") : nil
        }
        try connect(songs: [Song(title: "After the news", duration: 60, copySeconds: 60)], first: 1)
        store.setIndex(0)
        strm()
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the station plays")
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 3) { self.coordinator.playsLiveRadio }, "precondition: taken for radio")
        let port = slim.port
        slim.stop()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: the connection dropped")
        return port
    }

    /// The station is paused offline, and the server is back.
    private func pauseTheStationOfflineAndReconnect() throws {
        let port = try stationPlaysThenTheConnectionDrops()
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(coordinator.lifeboatPausedLocally, "precondition: paused offline")
        slim = try SlimServer(port: port)
        XCTAssertTrue(runMain(upTo: 20) { self.slim.helo(ofConnection: 0) != nil }, "precondition: reconnected")
        speak()
    }

    private func plays() -> Int { web.requests(since: 0).filter { $0.contains(#"["pause","0"]"#) }.count }
    private var isHeard: Bool { audio.getPlayerState() == "Playing" && !audio.isSilentRecoveryMuted }

    func testRadioPausedOfflineComesBackPausedUnheardAndPlayWorks() throws {
        try pauseTheStationOfflineAndReconnect()
        XCTAssertFalse(runMain(upTo: 5) { self.isHeard }, "a paused listener heard the station")
        XCTAssertEqual(jumps().count, 1)
        XCTAssertEqual(offset(ofJump: jumps().first), 0)
        XCTAssertEqual(audio.getPlayerState(), "Paused")
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute || audio.isSilentRecoveryMuted, "left muted")
        XCTAssertFalse(coordinator.offlinePlaybackOwnsRecovery)

        speak()
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 5) { self.plays() + self.jumps().count > 1 }, "Play sent nothing to LMS")
    }

    func testPlayWhileTheStationIsBeingRestoredWins() throws {
        web.holdRequests(containing: #""jump""#)
        try pauseTheStationOfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount > 0 }, "precondition: the jump is out")
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 3) { self.plays() > 0 }, "Play sent nothing to LMS")
        web.releaseHeld(with: #"{"result":{}}"#)
        strm()
        XCTAssertTrue(runMain(upTo: 5) { self.isHeard }, "Play is silent")
        pass(2)
        XCTAssertTrue(isHeard, "the restore paused it again")
    }

    /// The connection drops again, and a saved song is chosen before the jump is answered.
    func testASongChosenOfflineSurvivesTheStationsRestore() throws {
        web.holdRequests(containing: #""jump""#)
        try pauseTheStationOfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount > 0 }, "precondition: the jump is out")
        slim.stop()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: the connection dropped")
        coordinator.playSavedTrackOffline(index: 1)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the copy plays")
        web.releaseHeld(with: #"{"result":{}}"#)
        pass(2)
        XCTAssertEqual(coordinator.playingCopy?.index, 1)
        XCTAssertTrue(coordinator.offlinePlaybackOwnsRecovery, "the reconnect would not move LMS to the song")
        XCTAssertEqual(store.index().value, 1)
    }

    func testAStationOnLMSDoesNotEraseThePlaceOfTheCopyPlaying() throws {
        _ = try stationPlaysThenTheConnectionDrops()
        coordinator.playSavedTrackOffline(index: 1)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" && self.coordinator.playingCopy != nil }, "precondition: the copy plays")
        pass(3)
        coordinator.sendLockScreenCommand("pause")
        coordinator.saveCurrentPositionForRecovery()   // the app goes to the background
        pass(1)
        XCTAssertEqual(store.index().value, 1)
        XCTAssertGreaterThan(store.resumeUnit().position, 2)
        XCTAssertTrue(store.resumeUnit().hasTimestamp)
    }

    // MARK: - Paused online, then Play offline

    /// The first of two songs streams for 5 s; then its copy is there too.
    private func playFor5s() throws {
        try connect(songs: [Song(title: "This", duration: 20), Song(title: "Next", duration: 40, copySeconds: 40)])
        store.setIndex(0)
        lmsPlaysTheSong(until: 5, duration: 20)
        strm()
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" && self.audio.pushStreamState().completedNaturally },
                      "precondition: the song plays, all of it downloaded")
        pass(5)
        try WebServer.silentWAV(seconds: 20).write(to: folder.appendingPathComponent("1000.audio"))
    }

    /// LMS pauses, then can't be reached any more.
    private func pauseOnline() {
        strm("p")
        XCTAssertTrue(runMain(upTo: 3) { self.audio.getPlayerState() == "Paused" }, "precondition: paused")
        goOffline()
    }

    private func playOffline() {
        XCTAssertTrue(runMain(upTo: 15) { self.coordinator.savedMusicOffer != nil }, "precondition: the app offers the saved music")
        coordinator.offlinePlayerCommand("play")
        XCTAssertTrue(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "Play did nothing")
    }

    /// Opening the app while LMS can't be reached drops what the paused song had
    /// buffered; the app gives up waiting for LMS and is paused again.
    private func openTheApp() {
        audio.enableSilentRecoveryMode()
        pass(1)
        audio.pause()
        audio.disableSilentRecoveryMode()
    }

    private func assertTheSongGoesOnFrom5s(file: StaticString = #filePath, line: UInt = #line) {
        pass(3)
        XCTAssertEqual(store.index().value, 0, "the rest of the song was skipped", file: file, line: line)
        XCTAssertEqual(audio.getAudioPlayerTimeForFallback(), 8, accuracy: 1.5, file: file, line: line)
    }

    func testPlayOfflineAfterTheBufferWasDroppedGoesOnWithTheSongsCopy() throws {
        try playFor5s()
        pauseOnline()
        openTheApp()
        playOffline()
        assertTheSongGoesOnFrom5s()
    }

    /// The offer finds the song in the saved plan.
    func testADroppedSongGoesOnWithNoIndexSaved() throws {
        try playFor5s()
        pauseOnline()
        openTheApp()
        store.remove(.index)
        playOffline()
        assertTheSongGoesOnFrom5s()
    }

    /// Our place offline would move every player of the group.
    func testInASyncGroupADroppedSongIsNotReplacedByItsCopy() throws {
        try playFor5s()
        pauseOnline()
        openTheApp()
        settings.saveSyncGroupID("1234567890")
        coordinator.lifeboatPausedLocally = true
        coordinator.offlinePlayerCommand("play")
        pass(1)
        XCTAssertTrue(audio.songAudioDropped, "the copy was started")
    }

    func testANextSongOnlyQueuedLeavesThePausedOneDropped() throws {
        try playFor5s()
        pauseOnline()
        openTheApp()
        let next = folder.appendingPathComponent("1001.audio").absoluteString
        audio.startPushStreamPlayback(url: next, format: "WAV", isGapless: true)
        XCTAssertTrue(audio.songAudioDropped, "until the next song starts")
        audio.startPushStreamPlayback(url: next, format: "WAV")
        XCTAssertFalse(audio.songAudioDropped, "a song started afresh")
    }

    // MARK: - The volume of an offline Play

    private static let fade: [UInt32] = [2304, 1538, 973, 275, 70, 18]   // LMS's steps down from volume 50

    private func audg(_ gains: UInt32..., dvc: UInt8 = 1) { audg(gains, dvc: dvc) }
    private func audg(_ gains: [UInt32], dvc: UInt8 = 1) {
        for gain in gains {
            let bytes = withUnsafeBytes(of: gain.bigEndian) { Data($0) }
            slim.send(Data([0, 22]) + Data("audg".utf8) + Data(count: 8) + Data([dvc, 255]) + bytes + bytes, thenClose: false)
        }
    }

    /// LMS has this volume (nil: it doesn't say) and sends the frames; the app has time to ask.
    private func lmsVolume(_ volume: Double?, _ gains: UInt32..., dvc: UInt8 = 1) {
        listenersVolume = volume
        audg(gains, dvc: dvc)
        pass(1)
    }

    private func pauseFade(from gain: UInt32 = 3840) {
        audg([gain] + Self.fade.filter { $0 < gain } + [0])
        strm("p")
        XCTAssertTrue(runMain(upTo: 3) { self.audio.getPlayerState() == "Paused" && self.outputVolume == 0 }, "precondition: paused, faded out")
    }

    private func resumeFade(to gain: UInt32) {
        audg(0)
        strm("u")
        XCTAssertTrue(runMain(upTo: 3) { self.audio.getPlayerState() == "Playing" }, "precondition: resumed")
        audg(Self.fade.reversed().filter { $0 < gain } + [gain])
    }

    private var outputVolume: Float { audio.audioPlayer.currentOutputVolume }

    private func assertOfflinePlayIsHeard(at gain: UInt32, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if coordinator.isConnected { goOffline(file: file, line: line) }
        playOffline()
        XCTAssertEqual(outputVolume, Float(gain) / 65536, accuracy: 0.00001, message, file: file, line: line)
    }

    func testPlayOfflineAfterAnOnlinePauseIsHeard() throws {
        try playFor5s()
        lmsVolume(50, 3840, 3840)
        pauseFade()
        assertOfflinePlayIsHeard(at: 3840, "from the paused buffer")
        audio.setVolume(0)
        coordinator.playSavedTrackOffline(index: 1)
        XCTAssertTrue(runMain(upTo: 5) { self.store.index().value == 1 && self.audio.getPlayerState() == "Playing" }, "precondition: the copy plays")
        XCTAssertEqual(outputVolume, 3840 / 65536, accuracy: 0.00001, "from a saved copy")
    }

    func testPlayOfflineWhileMutedStaysSilent() throws {
        try playFor5s()
        lmsVolume(-50, 0, 0, 0)
        pauseFade()   // LMS fades from the full volume although muted
        assertOfflinePlayIsHeard(at: 0)
    }

    func testPlayOfflineUsesTheLastVolumeSetWhilePaused() throws {
        try playFor5s()
        lmsVolume(100, 65536, 65536)
        pauseFade(from: 65536)
        lmsVolume(90, 37120)
        lmsVolume(50, 3840)
        resumeFade(to: 3840)
        pass(1)
        pauseFade()
        assertOfflinePlayIsHeard(at: 3840)
    }

    func testPlayOfflineAfterFixedOutputWasTurnedOff() throws {
        try playFor5s()
        lmsVolume(100, 65536, dvc: 0)
        lmsVolume(50, 3840)
        pauseFade()
        assertOfflinePlayIsHeard(at: 3840)
    }

    func testAnotherServersVolumeIsNotUsed() throws {
        try playFor5s()
        let other = try WebServer()
        defer { other.stop() }
        other.respond { _ in (200, #"{"result":{"player_connected":1,"mixer volume":100}}"#) }
        settings.serverWebPort = other.port
        lmsVolume(nil, 65536, 65536)
        XCTAssertTrue(other.requests(since: 0).contains { $0.contains(#""tags:"]"#) }, "precondition: the other server was asked")
        settings.serverWebPort = web.port   // muted there
        audg(0)
        strm("p")
        XCTAssertTrue(runMain(upTo: 3) { self.audio.getPlayerState() == "Paused" && self.outputVolume == 0 }, "precondition: paused, muted")
        assertOfflinePlayIsHeard(at: 0)
    }

    /// LMS that no longer has our player answers with what it saved for it once.
    func testAVolumeFromAnLMSWithoutOurPlayerIsNotUsed() throws {
        try playFor5s()
        queueReply = { body in body.contains(#""tags:"]"#) ? #"{"result":{"player_connected":0,"mixer volume":100}}"# : nil }
        lmsVolume(nil, 3840, 3840)
        pauseFade()
        assertOfflinePlayIsHeard(at: 0)
    }

    func testAnUnknownVolumeIsLeftAsItIs() throws {
        try playFor5s()
        lmsVolume(nil, 3840, 3840)
        pauseFade()
        assertOfflinePlayIsHeard(at: 0)
    }

    #endif

    // MARK: - A cut download

    /// LMS's answers while the only song plays: its clock stops at `end`, where the audio does.
    private func lmsPlaysTheSong(until end: Double, duration: Int = 60) {
        let start = Date()
        queueReply = { [weak self] body in
            guard body.contains(#"["status","-","#) else { return nil }
            let time = min(Date().timeIntervalSince(start), end)
            let volume = self?.listenersVolume.map { #""mixer volume":\#($0),"# } ?? ""
            return #"{"result":{\#(volume)"player_connected":1,"mode":"play","time":\#(time),"duration":\#(duration),"playlist_cur_index":0,"playlist_tracks":1}}"#
        }
    }

    /// 20 of the song's 60 seconds arrive; LMS is asked to go on 3 s into it.
    private func cutADownloadAt20() throws {
        try connect(songs: [Song(title: "Cut", duration: 60)])
        store.setIndex(0)
        web.holdRequests(containing: #"["status","-",1]"#)
        lmsPlaysTheSong(until: 60)
        strm()   // 20 of its 60 seconds arrive
        XCTAssertTrue(runMain(upTo: 10) { self.web.heldCount(containing: #"["status","-",1]"#) == 1 }, "precondition: the cut was noticed")
        pass(3)
        let playhead = audio.getAudioPlayerTimeForFallback()
        web.releaseHeld(with: #"{"result":{"mode":"play","time":3,"playlist_cur_index":0,"playlist_tracks":1}}"#)
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps().isEmpty }, "nothing resumes the song when its buffer ends")
        assertOneJump(to: 0, at: playhead)
    }

    func testADownloadCutOnALiveConnectionIsResumed() throws {
        try cutADownloadAt20()

        // LMS sends the rest, and it ends at the same place: the file is
        // shorter than LMS says. That is the end of the song.
        let rest = try StallingStream(audioSeconds: 20 - Int(offset(ofJump: jumps().first)), ofSeconds: 20)
        defer { rest.stop() }
        let decodeEnds = slim.statCount("STMd")
        coordinator.didStartDirectStream(url: rest.url, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        pass(1)
        rest.cut()
        XCTAssertTrue(runMain(upTo: 10) { self.staysLive(); return self.slim.statCount("STMd") > decodeEnds },
                      "LMS never hears that the song ended")
        XCTAssertEqual(jumps().count, 1, "the end of the song was fetched again and again")
    }

    /// A bad link cuts the new stream too, near the same place but before it
    /// brought even what had been buffered: the song goes on.
    func testASecondCutCloseToTheFirstIsResumedToo() throws {
        try cutADownloadAt20()
        let rest = try StallingStream(audioSeconds: 14, ofSeconds: 57)
        defer { rest.stop() }
        let decodeEnds = slim.statCount("STMd")
        coordinator.didStartDirectStream(url: rest.url, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        pass(1)
        rest.cut()
        XCTAssertTrue(runMain(upTo: 10) { self.staysLive(); return self.jumps().count == 2 }, "the rest of the song is skipped")
        XCTAssertEqual(slim.statCount("STMd"), decodeEnds)
    }

    /// The same with the audio already out when the connection to the stream breaks.
    func testADownloadCutAfterItsBufferRanDryIsResumed() throws {
        let stalling = try StallingStream(audioSeconds: 4, ofSeconds: 60)
        defer { stalling.stop() }
        try connect(songs: [Song(title: "Cut", duration: 60)])
        store.setIndex(0)
        lmsPlaysTheSong(until: 4)
        coordinator.didStartDirectStream(url: stalling.url, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the song plays")
        XCTAssertTrue(runMain(upTo: 10) { self.audio.getPlayerState() != "Playing" }, "precondition: the buffer runs dry")
        speak()
        stalling.cut()
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "nothing resumes the song")
        assertOneJump(to: 0, at: 4)
        XCTAssertEqual(web.requests(since: 0).filter { $0.contains(#"["pause","1"]"#) }, [], "resumed paused")
    }

    #if os(iOS)
    /// The next song's download is cut while this one plays, and its copy
    /// (another sample rate) can't continue the stream.
    private func cutTheNextSongWhileThisOnePlays(file: StaticString = #filePath, line: UInt = #line) throws {
        try connect(songs: [Song(title: "This", duration: 6), Song(title: "Next", duration: 24, copySeconds: 24, copyRate: 48_000),
                            Song(title: "Other", duration: 18, copySeconds: 18, copyRate: 48_000)])
        store.setIndex(0)
        try strm(downloading: 6)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" && self.audio.pushStreamState().completedNaturally },
                      "precondition: the song plays, all of it downloaded", file: file, line: line)
        pass(2)
        speak()
        try strm(downloading: 5)   // of its 24 s
        XCTAssertTrue(runMain(upTo: 5) { self.audio.pushStreamState().decodingAhead }, "precondition: the next song is loading",
                      file: file, line: line)
        pass(1)
    }

    private func assertTheNextSongFollowsFromItsBeginning(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(store.index().value, 0, file: file, line: line)
        XCTAssertGreaterThan(audio.getAudioPlayerTimeForFallback(), 2, "this song was cut short", file: file, line: line)
        XCTAssertTrue(runMain(upTo: 20) { self.staysLive(); return self.store.index().value == 1 }, "the next song never started", file: file, line: line)
        pass(3)
        XCTAssertEqual(audio.getAudioPlayerTimeForFallback(), 3, accuracy: 1, "the next song did not start at its beginning", file: file, line: line)
        XCTAssertEqual(coordinator.getCurrentInterpolatedTime().time, 3, accuracy: 1, file: file, line: line)
    }

    func testACopyThatCannotContinueTheNextSongStartsItAtItsBeginningOffline() throws {
        try cutTheNextSongWhileThisOnePlays()
        goOffline()
        assertTheNextSongFollowsFromItsBeginning()
        XCTAssertEqual(audio.getNowPlayingManager().getCurrentTrackTitle(), "Next")
        pass(4)   // past the 5 s of it that had been downloaded
        XCTAssertEqual(audio.getPlayerState(), "Playing", "the song ended where its download was cut")
        XCTAssertEqual(audio.getAudioPlayerTimeForFallback(), 7, accuracy: 1.5)
        XCTAssertEqual(store.index().value, 1)
    }

    /// Connected, LMS starts that song at the same moment and goes on as
    /// usual once it has decoded.
    func testACopyThatCannotContinueTheNextSongStartsItAtItsBeginningOnline() throws {
        try cutTheNextSongWhileThisOnePlays()
        let decodeEnds = slim.statCount("STMd")
        assertTheNextSongFollowsFromItsBeginning()
        XCTAssertTrue(runMain(upTo: 40) { self.staysLive(); return self.slim.statCount("STMd") > decodeEnds },
                      "LMS never heard that the song was decoded")
        XCTAssertEqual(audio.pushStreamState().decodedEndSeconds ?? 0, 24, accuracy: 1, "not the whole song")
        XCTAssertEqual(store.index().value, 1)
    }

    /// Another song was put in front of it while it waited.
    func testAQueueEditDoesNotPutAnotherSongInItsPlace() throws {
        func row(_ index: Int, _ id: Int, _ duration: Int) -> String {
            #"{"playlist index":\#(index),"id":\#(id),"title":"Song \#(id)","duration":\#(duration)}"#
        }
        try cutTheNextSongWhileThisOnePlays()
        planReply = #"{"result":{"mode":"play","time":3,"playlist_cur_index":0,"playlist_tracks":3,"playlist_loop":["#
            + [row(0, 1000, 6), row(1, 1002, 18), row(2, 1001, 24)].joined(separator: ",") + "]}}"
        XCTAssertTrue(runMain(upTo: 8) { self.staysLive(); return self.plannedIDs == ["1000", "1002", "1001"] },
                      "precondition: the app has the new queue (\(plannedIDs))")
        let decodeEnds = slim.statCount("STMd")
        XCTAssertTrue(runMain(upTo: 50) { self.staysLive(); return self.slim.statCount("STMd") > decodeEnds })
        XCTAssertEqual(audio.pushStreamState().decodedEndSeconds ?? 0, 24, accuracy: 1, "another song's copy was played")
        XCTAssertEqual(store.index().value, 2)
        XCTAssertEqual(audio.getNowPlayingManager().getCurrentTrackTitle(), "Song 1001")
    }

    /// The ids of the plan the app has saved, in queue order.
    private var plannedIDs: [String] {
        let plan = (try? Data(contentsOf: folder.appendingPathComponent("plan.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (plan?["tracks"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }
    #endif
}

/// Serves the start of a WAV, then nothing until `cut` closes the connection.
/// A whole one ends with the connection, as LMS's streams do.
private final class StallingStream {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "OfflineRecoveryTests.stream")
    private var connections: [NWConnection] = []

    init(audioSeconds: Int, ofSeconds: Int) throws {
        let whole = WebServer.silentWAV(seconds: ofSeconds)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(whole.count)\r\n\r\n"
        let start = Data(head.utf8) + whole.prefix(audioSeconds * 44_100 * 4)
        listener = try loopbackListener()
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                connection.send(content: start, completion: .contentProcessed { _ in
                    if audioSeconds == ofSeconds { connection.cancel() }
                })
            }
        }
        try startAndWait(listener, on: queue)
    }

    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/cut.wav" }
    func cut() { queue.sync { connections.forEach { $0.cancel() } } }
    func stop() { cut(); listener.cancel() }
}
