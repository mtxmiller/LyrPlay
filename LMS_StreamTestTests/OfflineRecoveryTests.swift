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
        AudioManager.shared.slimClient?.endSessionForReset()
        slim?.stop()
        web?.stop()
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
        try JSONSerialization.data(withJSONObject: ["tracks": plan, "streamFormat": "WAV", "replayGainApplied": false])
            .write(to: folder.appendingPathComponent("plan.json"))

        let mac = settings.playerMACAddress
        web.respond { [weak self] body in
            if body.contains("serverstatus") {
                return (200, #"{"result":{"uuid":"\#(Self.uuid)","players_loop":[{"playerid":"\#(mac)","connected":1}]}}"#)
            }
            // The app's own plan request: not answered, the saved plan stands.
            if body.contains(#"["status","-",41"#) { return (200, "{}") }
            return self?.queueReply?(body).map { (200, $0) }
        }
        let before = slim.connectionCount
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { self.slim.helo(ofConnection: before) != nil }, "precondition: connected", file: file, line: line)
        speak()
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .verified(ServerIdentity(uuid: Self.uuid)!) },
                      "precondition: the server is verified", file: file, line: line)
    }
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
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: offline", file: file, line: line)
    }

    /// LMS's strm 's' for the 20 s stream the test server has.
    private func strm() {
        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: UInt8(ascii: "1"))
    }

    private func jumps() -> [String] { web.requests(since: 0).filter { $0.contains(#""jump""#) } }

    // MARK: - Short songs

    /// Copies decode in a moment: with songs shorter than the decoder's
    /// buffer several would fit behind the playing one.
    func testShortSongsPlayOnceEachOfflineUnderTheirOwnTitle() throws {
        let songs = (0..<5).map { Song(title: "Song \($0)", duration: 4, copySeconds: 4) }
        try connect(songs: songs)
        goOffline()
        coordinator.playSavedTrackOffline(index: 0)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the copy plays")
        for (index, song) in songs.enumerated() {
            XCTAssertTrue(runMain(upTo: 7) { self.store.index().value == index }, "song \(index) never started (at \(String(describing: store.index().value)))")
            pass(2)
            XCTAssertEqual(store.index().value, index)
            XCTAssertEqual(audio.getNowPlayingManager().getCurrentTrackTitle(), song.title)
            XCTAssertEqual(coordinator.getCurrentInterpolatedTime().time, 2, accuracy: 1, "the clock of song \(index)")
        }
        XCTAssertTrue(runMain(upTo: 6) { self.audio.getPlayerState() != "Playing" }, "a song played again after the last one")
    }

    // MARK: - Where LMS is moved to

    /// Answers `status <from> <count>` for a queue with these ids, as LMS does.
    private func queueHolds(_ ids: [String], current: Int = 0) {
        queueReply = { body in
            guard let match = body.range(of: #""status",\d+,\d+"#, options: .regularExpression) else { return nil }
            let numbers = body[match].split(separator: ",").compactMap { Int($0) }
            let (from, count) = (numbers[0], numbers[1])
            let head = #"{"result":{"mode":"play","time":1,"playlist repeat":0,"playlist_cur_index":\#(current),"playlist_tracks":\#(ids.count)"#
            guard from < ids.count else { return head + "}}" }
            let rows = (from..<min(ids.count, from + count)).map { #"{"playlist index":\#($0),"id":\#(ids[$0])}"# }
            return head + #","playlist_loop":["# + rows.joined(separator: ",") + "]}}"
        }
    }

    /// Song 600 plays from its copy while the connection is down, then the server is back.
    private func playSong600OfflineAndReconnect() throws {
        try connect(songs: [Song(title: "Far down", duration: 60, copySeconds: 60)], first: 600)
        let before = slim.connectionCount
        slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected }, "precondition: the connection dropped")
        coordinator.playSavedTrackOffline(index: 600)
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the copy plays")
        XCTAssertTrue(runMain(upTo: 30) { self.slim.connectionCount > before && self.slim.helo(ofConnection: before) != nil },
                      "precondition: reconnected")
        speak()
    }

    func testBackOnlineLMSIsMovedToASongFarDownTheQueue() throws {
        queueHolds((0..<700).map { "\(1000 + $0)" })
        try playSong600OfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "LMS was not moved to the song")
        XCTAssertTrue(jumps().first?.contains(#""jump",600,"#) ?? false, "\(jumps())")
        XCTAssertEqual(audio.getPlayerState(), "Playing", "the music stopped")
    }

    func testBackOnlineASongThatMovedFarAwayIsFound() throws {
        queueHolds((0..<3000).map { "\(5000 + $0)" }.enumerated().map { $0.offset == 2600 ? "1600" : $0.element })
        try playSong600OfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "LMS was not moved to the song")
        XCTAssertTrue(jumps().first?.contains(#""jump",2600,"#) ?? false, "\(jumps())")
    }

    /// The queue was replaced by a shorter one: only then is the server followed.
    func testBackOnlineASongNoLongerQueuedIsNotJumpedTo() throws {
        queueHolds((0..<20).map { "\(5000 + $0)" })
        try playSong600OfflineAndReconnect()
        XCTAssertTrue(runMain(upTo: 10) { self.audio.getPlayerState() != "Playing" }, "the removed song plays on")
        XCTAssertEqual(jumps(), [])
    }

    /// LMS forgot the player and starts its queue from the top.
    func testAForgottenPlayerIsMovedBackToASongFarDownTheQueue() throws {
        queueHolds((0..<3000).map { "\(1000 + $0)" })
        try connect(songs: [Song(title: "Far down", duration: 300)], first: 2600)
        store.setIndex(2600)
        strm()
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the song plays")
        pass(3)
        let before = slim.connectionCount
        slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.slim.connectionCount > before && self.slim.helo(ofConnection: before) != nil },
                      "precondition: reconnected")
        speak()
        coordinator.correctForgottenRestart()
        XCTAssertTrue(runMain(upTo: 10) { self.jumps().contains { $0.contains(#""jump",2600,"#) } }, "\(jumps())")
    }

    // MARK: - A cut download

    func testADownloadCutOnALiveConnectionIsResumed() throws {
        try connect(songs: [Song(title: "Cut", duration: 60)])
        store.setIndex(0)
        web.holdRequests(containing: #"["status","-",1]"#)
        strm()   // 20 of its 60 seconds arrive
        XCTAssertTrue(runMain(upTo: 10) { self.web.heldCount(containing: #"["status","-",1]"#) == 1 }, "precondition: the cut was noticed")
        pass(3)
        web.releaseHeld(with: #"{"result":{"mode":"play","time":3,"playlist_cur_index":0,"playlist_tracks":1}}"#)
        XCTAssertTrue(runMain(upTo: 5) { !self.jumps().isEmpty }, "nothing resumes the song when its buffer ends")
        XCTAssertTrue(jumps().first?.contains(#""jump",0,1,0,"#) ?? false, "\(jumps())")
    }

    /// The same with the audio already out when the connection to the stream breaks.
    func testADownloadCutAfterItsBufferRanDryIsResumed() throws {
        let stalling = try StallingStream(audioSeconds: 4, ofSeconds: 60)
        defer { stalling.stop() }
        try connect(songs: [Song(title: "Cut", duration: 60)])
        store.setIndex(0)
        queueReply = { $0.contains(#"["status","-",1]"#) ? #"{"result":{"mode":"play","time":3,"playlist_cur_index":0,"playlist_tracks":1}}"# : nil }
        coordinator.didStartDirectStream(url: stalling.url, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" }, "precondition: the song plays")
        XCTAssertTrue(runMain(upTo: 10) { self.audio.getPlayerState() != "Playing" }, "precondition: the buffer runs dry")
        speak()
        stalling.cut()
        XCTAssertTrue(runMain(upTo: 10) { !self.jumps().isEmpty }, "nothing resumes the song")
        pass(1)
        XCTAssertEqual(web.requests(since: 0).filter { $0.contains(#"["pause","1"]"#) }, [], "resumed paused")
    }

    /// The next song's download is cut while this one plays, and its copy
    /// (another sample rate) can't continue the stream.
    private func cutTheNextSongWhileThisOnePlays(file: StaticString = #filePath, line: UInt = #line) throws {
        try connect(songs: [Song(title: "This", duration: 20), Song(title: "Next", duration: 40, copySeconds: 40, copyRate: 48_000)])
        store.setIndex(0)
        strm()
        XCTAssertTrue(runMain(upTo: 5) { self.audio.getPlayerState() == "Playing" && self.audio.pushStreamState().completedNaturally },
                      "precondition: the song plays, all of it downloaded", file: file, line: line)
        pass(6)
        speak()
        strm()
        XCTAssertTrue(runMain(upTo: 5) { self.audio.pushStreamState().decodingAhead }, "precondition: the next song is loading",
                      file: file, line: line)
        pass(1)
    }

    private func assertTheNextSongFollowsFromItsBeginning(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(store.index().value, 0, file: file, line: line)
        XCTAssertGreaterThan(audio.getAudioPlayerTimeForFallback(), 5, "this song was cut short", file: file, line: line)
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
    }

    /// Connected, LMS starts that song at the same moment and goes on as
    /// usual once it has decoded.
    func testACopyThatCannotContinueTheNextSongStartsItAtItsBeginningOnline() throws {
        try cutTheNextSongWhileThisOnePlays()
        let decodeEnds = slim.statCount("STMd")
        assertTheNextSongFollowsFromItsBeginning()
        XCTAssertTrue(runMain(upTo: 40) { self.staysLive(); return self.slim.statCount("STMd") > decodeEnds },
                      "LMS never heard that the song was decoded")
        XCTAssertEqual(store.index().value, 1)
    }
}

/// Serves the start of a WAV, then nothing until `cut` closes the connection.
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
                connection.send(content: start, completion: .idempotent)
            }
        }
        try startAndWait(listener, on: queue)
    }

    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/cut.wav" }
    func cut() { queue.sync { connections.forEach { $0.cancel() } } }
    func stop() { cut(); listener.cancel() }
}
