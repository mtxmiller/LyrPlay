import XCTest
import Foundation
import Network
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// bd 92bz.3, part 4 of 4: the saved position is only ever applied to the
/// server it was saved for, through the coordinator's real path. Two local
/// "servers" (a SlimProto listener and a web listener each, on 127.0.0.1)
/// answer `serverstatus` with their own uuid. The shared SettingsManager's
/// servers are changed in memory only and put back.
final class RecoveryOwnerGatingTests: XCTestCase {

    /// One made-up LMS.
    private final class Server {
        let slim: SlimServer
        let web: WebServer
        private let lock = NSLock()
        private var uuid: String
        private var refuses = false
        private var playerStatus: String?
        private var pollStatus: String?

        init(uuid: String, player: @escaping () -> String) throws {
            self.uuid = uuid
            slim = try SlimServer()
            web = try WebServer()
            web.respond { [weak self] body in
                guard let self = self else { return nil }
                self.lock.lock(); defer { self.lock.unlock() }
                if !body.contains("serverstatus") {
                    if body.contains(#"["status","-","1""#) { return self.pollStatus.map { (200, $0) } }
                    guard body.contains(#"["status","-",1"#) || body.contains(#"["status",0"#),
                          let status = self.playerStatus else { return nil }
                    return (200, status)
                }
                if self.refuses { return (401, "{}") }
                return (200, #"{"result":{"uuid":"\#(self.uuid)","players_loop":[{"playerid":"\#(player())","connected":1}]}}"#)
            }
        }

        /// The LMS the web port answers as.
        var identity: ServerIdentity {
            get { lock.lock(); defer { lock.unlock() }; return ServerIdentity(uuid: uuid)! }
            set { lock.lock(); uuid = newValue.uuid; lock.unlock() }
        }
        /// `serverstatus` is answered with a 401.
        var asksForALogin: Bool {
            get { lock.lock(); defer { lock.unlock() }; return refuses }
            set { lock.lock(); refuses = newValue; lock.unlock() }
        }
        /// What the player's `status` is answered with (nil: the empty result).
        var statusReply: String? {
            get { lock.lock(); defer { lock.unlock() }; return playerStatus }
            set { lock.lock(); playerStatus = newValue; lock.unlock() }
        }
        /// What the app's server-time poll is answered with.
        var pollReply: String? {
            get { lock.lock(); defer { lock.unlock() }; return pollStatus }
            set { lock.lock(); pollStatus = newValue; lock.unlock() }
        }
        var endpoint: ServerEndpoint { ServerEndpoint(host: "127.0.0.1", webPort: web.port) }
        var sessionName: String { "127.0.0.1:\(slim.port)" }
        func jumps(since mark: Int = 0) -> [String] { web.requests(since: mark).filter { $0.contains(#""jump""#) } }
        func pauses(since mark: Int = 0) -> [String] { web.requests(since: mark).filter { $0.contains(#"["pause""#) } }
        /// The plain unpause a Play sends when there is no position to jump to.
        func plainPlays(since mark: Int = 0) -> [String] {
            web.requests(since: mark).filter { $0.contains(#"["pause","0"]"#) || $0.contains(#"["play"]"#) }
        }
        var streamURL: String { "http://127.0.0.1:\(web.port)/stream.wav" }
        func stop() { slim.stop(); web.stop() }
    }

    private static let uuidA = ServerIdentity(uuid: "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa")!   // made up
    private static let uuidB = ServerIdentity(uuid: "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb")!

    private let settings = SettingsManager.shared
    private let store = RecoveryStore.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slim: Int, web: Int, https: Bool, active: SettingsManager.ServerType,
                        backupHost: String, backupSlim: Int, backupWeb: Int, backupOn: Bool, failover: Bool)?
    private let waits = AppWaits()
    private var a: Server!
    private var b: Server!

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort, settings.serverWebUseHTTPS,
                 settings.currentActiveServer, settings.backupServerHost, settings.backupServerSlimProtoPort,
                 settings.backupServerWebPort, settings.isBackupServerEnabled, settings.automaticFailoverEnabled)
        let mac = settings.playerMACAddress
        a = try Server(uuid: Self.uuidA.uuid, player: { mac })
        b = try Server(uuid: Self.uuidB.uuid, player: { mac })
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        for key in RecoveryStore.allDefaultsKeys.union(ServerIdentityStore.allDefaultsKeys).union(["SyncGroupID", "SeamlessReconnect"]) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        settings.automaticFailoverEnabled = false
        settings.isBackupServerEnabled = false
        settings.currentActiveServer = .primary
        settings.serverWebUseHTTPS = false
        usePrimary(a)
    }

    override func tearDown() {
        waits.putBack()
        settings.enableAppOpenRecovery = true
        AudioManager.shared.slimClient?.endSessionForReset()
        a?.stop()
        b?.stop()
        if let saved {
            settings.serverHost = saved.host
            settings.serverSlimProtoPort = saved.slim
            settings.serverWebPort = saved.web
            settings.serverWebUseHTTPS = saved.https
            settings.backupServerHost = saved.backupHost
            settings.backupServerSlimProtoPort = saved.backupSlim
            settings.backupServerWebPort = saved.backupWeb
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

    private static func frame(_ tag: String, payload: [UInt8]) -> Data {
        let length = UInt16(4 + payload.count)
        return Data([UInt8(length >> 8), UInt8(length & 0xff)]) + Data(tag.utf8) + Data(payload)
    }

    /// The primary server in Settings is `server`.
    private func usePrimary(_ server: Server) {
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = server.slim.port
        settings.serverWebPort = server.web.port
    }

    /// `b` is the backup server in Settings.
    private func useBackup() {
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = b.slim.port
        settings.backupServerWebPort = b.web.port
        settings.isBackupServerEnabled = true
    }

    private var coordinator: SlimProtoCoordinator {
        if let existing = AudioManager.shared.slimClient { return existing }
        let made = SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(made)
        return made
    }

    /// The server speaks on the newest connection, as LMS does right after a HELO.
    private func speak(_ server: Server) {
        server.slim.send(Self.frame("vers", payload: Array("9.0.0".utf8)), thenClose: false)
    }

    /// Connects to the server in Settings, which is `server`; it speaks.
    /// `verified`: and wait until its web port has answered and listed us.
    private func connect(to server: Server, verified: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        let before = server.slim.connectionCount
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { server.slim.connectionCount == before + 1 && self.coordinator.isConnected },
                      "precondition: connected to the local listener", file: file, line: line)
        XCTAssertTrue(runMain(upTo: 5) { server.slim.helo(ofConnection: before) != nil }, "no HELO", file: file, line: line)
        speak(server)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive }, "precondition: the connection is live",
                      file: file, line: line)
        if verified {
            let identity = server.identity
            XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .verified(identity) },
                          "precondition: the server is verified (\(coordinator.serverVerification.logDescription))",
                          file: file, line: line)
        }
    }

    private func disconnect(file: StaticString = #filePath, line: UInt = #line) {
        coordinator.disconnect()
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.isConnected && self.coordinator.connectionState == "Disconnected" },
                      "precondition: disconnected (\(coordinator.connectionState))", file: file, line: line)
        pass(0.2)   // the socket closes 0.1 s after the SHUT
    }

    /// The server says where its player is, as the app's status poll hears
    /// it: the clock is that server's from then on.
    private func serverReports(time: Double, playing: Bool, on server: Server, file: StaticString = #filePath, line: UInt = #line) {
        server.pollReply = #"{"result":{"mode":"\#(playing ? "play" : "pause")","time":\#(time),"duration":300,"player_connected":1}}"#
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 5) { abs(self.coordinator.getCurrentTimeForSaving() - time) < 0.6 },
                      "precondition: the server's time was taken (\(coordinator.getCurrentTimeForSaving()))", file: file, line: line)
    }

    /// Paused on track 2, 30 s in: saved the way the app saves it, for the server it is on.
    private func savePosition(index: Int = 2, position: Double = 30) {
        store.setIndex(index)
        store.setPosition(position)
        store.setTimestamp(Date())
    }

    /// The app-open recovery: muted first, then the saved position.
    private func recoverSilently() {
        AudioManager.shared.enableSilentRecoveryMode()
        coordinator.performPlaylistRecovery(shouldPlay: false)
    }

    private func assertJump(_ request: String?, index: Int, seconds: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard let request = request else { return XCTFail("no jump was sent", file: file, line: line) }
        XCTAssertTrue(request.contains(#""playlist","jump",\#(index),1,0,"#), "not the saved track, or not noplay=0: \(request)",
                      file: file, line: line)
        XCTAssertTrue(request.contains(#""timeOffset":\#(seconds)"#), "not the saved position: \(request)", file: file, line: line)
    }

    /// The whole set kept for `server`, current or not (nil position: none saved; nil for everything: no set).
    private func assertSet(of server: ServerIdentity, index: Int?, position: Double?, timestamp: Bool,
                           _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let set = store.savedSet(for: .server(server))
        XCTAssertEqual(set?.index, index, "index of \(server.logDescription) \(message)", file: file, line: line)
        XCTAssertEqual(set?.position ?? 0, position ?? 0, accuracy: 0.01, "position of \(server.logDescription) \(message)", file: file, line: line)
        XCTAssertEqual(set?.hasTimestamp ?? false, timestamp, "timestamp of \(server.logDescription) \(message)", file: file, line: line)
    }

    private func assertNoSet(of server: ServerIdentity, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(store.savedSet(for: .server(server)), "\(server.logDescription) has a saved position \(message)", file: file, line: line)
    }

    /// The silent recovery ended as it must: a pause went to `server` after
    /// the jump, none to the other, and nothing is left muted.
    private func assertSilentRecoveryEndedPaused(on server: Server, since mark: Int, notOn other: Server, otherSince: Int,
                                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(runMain(upTo: 15) { !server.pauses(since: mark).isEmpty && !self.coordinator.silentRecoveryOwnsMute },
                      "the silent recovery did not end with its pause", file: file, line: line)
        XCTAssertFalse(AudioManager.shared.isSilentRecoveryMuted, "left muted", file: file, line: line)
        XCTAssertEqual(other.pauses(since: otherSince), [], "a pause went to the other server", file: file, line: line)
        XCTAssertEqual(other.jumps(since: otherSince), [], "a jump went to the other server", file: file, line: line)
    }

    /// The app is opened: the real trigger (what ContentView's gate sets), not the recovery called directly.
    private func openApp() {
        coordinator.pendingRecoveryTrigger = .appOpen
        coordinator.handlePendingRecovery()
    }

    /// The silent recovery's whole ending, as with a real LMS: after the
    /// jump the server starts the stream, the app pauses it (a pause sent
    /// AFTER the jump, none before it), the server confirms, the mute lifts.
    private func assertTheJumpIsFollowedByItsPause(on server: Server, since mark: Int,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        let pause = #"["pause","1"]"#
        func afterJump() -> [String] {
            let all = server.web.requests(since: mark)
            guard let jump = all.firstIndex(where: { $0.contains(#""jump""#) }) else { return [] }
            return Array(all[(jump + 1)...])
        }
        let all = server.web.requests(since: mark)
        let jump = all.firstIndex { $0.contains(#""jump""#) } ?? all.count
        XCTAssertEqual(all[..<jump].filter { $0.contains(pause) }, [], "a pause was sent before there was anything to pause",
                       file: file, line: line)
        coordinator.didStartDirectStream(url: server.streamURL, format: "WAV", startTime: 0, replayGain: 1,
                                         autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 15) { afterJump().contains { $0.contains(pause) } },
                      "no pause after the jump: the restored position plays on", file: file, line: line)
        coordinator.didPauseStream()               // LMS's strm 'p'
        XCTAssertTrue(runMain(upTo: 8) { !self.coordinator.silentRecoveryOwnsMute && !AudioManager.shared.isSilentRecoveryMuted },
                      "left muted", file: file, line: line)
    }

    /// The recovery found nothing to jump to and settled with a plain pause.
    private func waitForRecoveryWithoutJump(on server: Server, since mark: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(runMain(upTo: 8) { server.web.requests(since: mark).contains { $0.contains(#"["pause"#) } },
                      "the recovery did not finish", file: file, line: line)
        pass(0.3)
    }

    // MARK: - The app's own waits

    /// Tests shorten these for themselves. What the app ships with:
    func testTheAppsOwnWaits() {
        XCTAssertEqual(SlimProtoCoordinator.staleListingWindow, 20)
        XCTAssertEqual(SlimProtoCoordinator.identityWaitForPlay, 10)
        XCTAssertEqual(SlimProtoCoordinator.undecidedReprobeInterval, 5)
        XCTAssertEqual(SlimProtoCoordinator.pendingResumeLifetime, 60)
        XCTAssertEqual(SlimProtoCoordinator.silentStreamChecks, 16)
        XCTAssertEqual(SlimProtoCoordinator.forgottenRestartWait, 3)
        XCTAssertEqual(SlimProtoCoordinator.forgottenRestartMuteLimit, 8)
        XCTAssertEqual(SlimProtoCoordinator.queueLookupLimit, 10)
        XCTAssertEqual(SlimProtoCoordinator.recentStreamWindow, 15)
        XCTAssertEqual(SlimProtoCoordinator.resumedInPlaceWait, 3)
        XCTAssertEqual(SlimProtoConnectionManager.reconnectDelay, 2)
    }

    // MARK: - One server: resume works as before

    func testAReconnectToTheSameServerJumpsToTheSavedPosition() {
        connect(to: a)
        savePosition()
        XCTAssertEqual(store.resumeUnit().owner, .server(Self.uuidA))
        disconnect()
        connect(to: a)

        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "no jump to the saved position")
        assertJump(a.jumps().first, index: 2, seconds: 30)
        // The jump landed: the position is used up, the index stays.
        XCTAssertTrue(runMain(upTo: 5) { !self.store.hasTimestamp().value })
        XCTAssertEqual(store.index().value, 2)
        XCTAssertEqual(store.parkedOwners, [])
    }

    /// The web port is slow to say which LMS it is: the saved position waits
    /// `identityAnswerWait` for it, no longer, and is then used on what is
    /// recorded for the address.
    func testASlowIdentityAnswerDelaysTheResumeByABoundedWaitOnly() {
        connect(to: a)
        savePosition()
        disconnect()
        a.web.holdRequests(containing: "serverstatus")
        connect(to: a, verified: false)

        let started = Date()
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "the resume was lost to a slow identity answer")
        XCTAssertEqual(coordinator.serverVerification, .pending(answered: nil), "precondition: the identity was still not answered")
        XCTAssertLessThan(Date().timeIntervalSince(started), SlimProtoCoordinator.identityAnswerWait + 2.5)
        assertJump(a.jumps().first, index: 2, seconds: 30)
        a.web.releaseHeld(with: #"{"result":{}}"#)
    }

    /// The server asks for a login the app cannot give now (a 401, as with
    /// the phone locked): nothing is awaited, and the resume works.
    func testAnIdentityRequestRefusedWithA401DoesNotCostTheResume() {
        connect(to: a)
        savePosition()
        disconnect()
        a.asksForALogin = true
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) },
                      "precondition: the identity request was refused (\(coordinator.serverVerification.logDescription))")

        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "the resume was lost to a 401 on the identity request")
        assertJump(a.jumps().first, index: 2, seconds: 30)
    }

    /// A server that never answered `serverstatus` at all: known by its address.
    func testAServerThatNeverSaidWhichLMSItIsResumesByAddress() {
        a.asksForALogin = true
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })
        savePosition()
        XCTAssertEqual(store.resumeUnit().owner, .endpoint(a.endpoint))
        disconnect()
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })

        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "no jump on a server known by its address only")
        assertJump(a.jumps().first, index: 2, seconds: 30)
    }

    // MARK: - Two servers

    func testAnotherServerAtAnotherAddressGetsNoJumpAndEachKeepsItsOwnPosition() {
        connect(to: a)
        savePosition()

        // The user points the app at another LMS.
        disconnect()
        usePrimary(b)
        connect(to: b)
        XCTAssertFalse(store.resumeUnit().hasTimestamp, "A's saved position is exposed on B")
        XCTAssertNil(store.resumeUnit().index)
        XCTAssertEqual(store.parkedOwners, [.server(Self.uuidA)], "A's saved position was not kept")
        let markA = a.web.requestCount
        recoverSilently()
        waitForRecoveryWithoutJump(on: b, since: 0)
        XCTAssertEqual(b.jumps(), [], "A's saved position was applied to B")
        XCTAssertEqual(a.jumps(since: markA), [])

        // B's own position, saved while on it.
        savePosition(index: 1, position: 10)
        XCTAssertEqual(store.resumeUnit().owner, .server(Self.uuidB), "a save on B does not record B")

        // Back to A: its position is as it was left, and it is used.
        disconnect()
        usePrimary(a)
        connect(to: a)
        XCTAssertEqual(store.resumeUnit().index, 2)
        XCTAssertEqual(store.resumeUnit().position, 30)
        XCTAssertEqual(store.parkedOwners, [.server(Self.uuidB)])
        let mark = a.web.requestCount
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps(since: mark).isEmpty }, "A's resume point did not survive the visit to B")
        assertJump(a.jumps(since: mark).first, index: 2, seconds: 30)
        XCTAssertEqual(b.jumps(), [])
    }

    func testAnotherServerAtTheSameAddressGetsNoJump() {
        connect(to: a)
        savePosition()
        disconnect()

        // The address is another LMS's now.
        a.identity = Self.uuidB
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .conflict(Self.uuidB) },
                      "the address answering as another LMS is not a conflict (\(coordinator.serverVerification.logDescription))")
        XCTAssertFalse(store.resumeUnit().hasTimestamp, "A's saved position is exposed to the LMS that took its address")
        XCTAssertEqual(store.parkedOwners, [.server(Self.uuidA)])
        let mark = a.web.requestCount
        recoverSilently()
        waitForRecoveryWithoutJump(on: a, since: mark)
        XCTAssertEqual(a.jumps(), [], "A's saved position was applied to the LMS that took its address")

        // The old LMS is back at the address: its position too.
        disconnect()
        a.identity = Self.uuidA
        connect(to: a)
        XCTAssertEqual(store.resumeUnit().index, 2)
        XCTAssertEqual(store.resumeUnit().position, 30)
    }

    /// "Our player is connected" in the other LMS's list is not proof of this
    /// socket (LMS lists a player for a while after its connection died, and
    /// a second device with our MAC is listed too): the address stays
    /// recorded as the first LMS, in conflict, until the other one has
    /// listed us twice, `staleListingWindow` apart, on one connection.
    func testAnAddressIsRecordedAsAnotherLMSOnlyAfterASecondListing() {
        SlimProtoCoordinator.staleListingWindow = 4
        connect(to: a)
        savePosition()
        disconnect()
        a.identity = Self.uuidB
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .conflict(Self.uuidB) })
        pass(3)
        XCTAssertEqual(coordinator.serverIdentityStore.identity(for: a.endpoint), Self.uuidA, "recorded anew on one listing")
        XCTAssertTrue(coordinator.serverIdentityStore.inConflict(a.endpoint))

        XCTAssertTrue(runMain(upTo: SlimProtoCoordinator.staleListingWindow + 8) {
            self.coordinator.serverVerification == .verified(Self.uuidB)
        }, "the address was never recorded as the LMS that answers there now (\(coordinator.serverVerification.logDescription))")
        XCTAssertEqual(coordinator.serverIdentityStore.identity(for: a.endpoint), Self.uuidB)
        XCTAssertFalse(coordinator.serverIdentityStore.inConflict(a.endpoint))
        // The first LMS's position is still kept, and still not this one's.
        XCTAssertEqual(store.parkedOwners, [.server(Self.uuidA)])
        XCTAssertFalse(store.resumeUnit().hasTimestamp)
    }

    /// The backup is a different LMS: after a failover to it and back, the
    /// primary's resume point is there and is used; the backup's own is kept.
    func testAFailoverToADifferentLMSAndBackKeepsThePrimarysResumePoint() {
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = b.slim.port
        settings.backupServerWebPort = b.web.port
        settings.isBackupServerEnabled = true
        connect(to: a)
        savePosition()

        disconnect()
        settings.failoverToBackupServer()
        connect(to: b)
        XCTAssertFalse(store.resumeUnit().hasTimestamp, "the primary's position is exposed on the backup")
        // What is saved after the failover records the backup.
        savePosition(index: 5, position: 50)
        XCTAssertEqual(store.resumeUnit().owner, .server(Self.uuidB))
        XCTAssertEqual(store.position().owner, .server(Self.uuidB))

        disconnect()
        settings.failoverToPrimaryServer()
        connect(to: a)
        XCTAssertEqual(store.resumeUnit().index, 2)
        XCTAssertEqual(store.resumeUnit().position, 30)
        XCTAssertEqual(store.parkedOwners, [.server(Self.uuidB)], "the backup's own position was not kept")
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "the primary's resume point was not used after the fail-back")
        assertJump(a.jumps().first, index: 2, seconds: 30)
        XCTAssertEqual(b.jumps(), [])
    }

    /// The user's own switch (Settings › Switch) and back.
    func testTheUsersSwitchAndBackKeepsEachServersPositionAndCopies() {
        useBackup()
        connect(to: a)
        savePosition()

        for (server, identity) in [(b!, Self.uuidB), (a!, Self.uuidA)] {
            let before = server.slim.connectionCount
            coordinator.switchToOtherServer()
            XCTAssertTrue(runMain(upTo: 5) { server.slim.helo(ofConnection: before) != nil && self.coordinator.isConnected })
            speak(server)
            XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification == .verified(identity) },
                          "not verified (\(coordinator.serverVerification.logDescription))")
            XCTAssertEqual(coordinator.savedCopiesServer, identity)
            if server === b {
                XCTAssertFalse(store.resumeUnit().hasTimestamp, "the primary's position is exposed on the backup")
                savePosition(index: 5, position: 50)
            }
        }
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
        assertSet(of: Self.uuidB, index: 5, position: 50, timestamp: true)
        XCTAssertEqual(a.jumps() + b.jumps(), [])
    }

    /// Tapped just before the retry that would count as the server's second failure.
    func testTheUsersSwitchIsNotUndoneByARetryForTheServerLeft() {
        useBackup()
        settings.automaticFailoverEnabled = true
        connect(to: a)
        a.slim.stop()
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionManager.getReconnectionAttempts() == 1
                                            && self.coordinator.connectionState == "Failed" }, "precondition: one retry failed")
        pass(1.7)   // the next one is due after 2 s, the switch connects after 0.5 s
        XCTAssertEqual(settings.currentActiveServer, .primary, "precondition: no failover yet")

        coordinator.switchToOtherServer()
        XCTAssertTrue(runMain(upTo: 2) { self.b.slim.connectionCount == 1 && self.coordinator.isConnected },
                      "the server chosen was not tried")
        XCTAssertEqual(settings.currentActiveServer, .backup)
    }

    private static func station(time: Int) -> String {
        #"{"result":{"mode":"play","player_connected":1,"remote":1,"time":\#(time),"playlist_cur_index":"4","playlist_tracks":5,"playlist_loop":[{"playlist index":4,"id":"-7","live_edge":"0"}]}}"#
    }

    /// `a` plays track 2 (`aPoll`: what it says about it); the user switches to `b`, which has a station loaded.
    private func playOnAAndSwitchToB(aPoll: String) {
        useBackup()
        connect(to: a)
        store.setIndex(2)
        a.pollReply = aPoll
        coordinator.didStartDirectStream(url: a.streamURL, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 5) { AudioManager.shared.getPlayerState() == "Playing" }, "precondition: A plays")
        coordinator.fetchServerTime()
        pass(0.5)
        b.statusReply = Self.station(time: 7)
        b.pollReply = Self.station(time: 7)
        coordinator.switchToOtherServer()
        XCTAssertTrue(runMain(upTo: 5) { self.b.slim.helo(ofConnection: 0) != nil && self.coordinator.isConnected })
        speak(b)
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification == .verified(Self.uuidB) }, "precondition: on B")
    }

    /// Radio's 0 is A's: nothing of it is saved for B.
    func testRadiosZeroIsNotSavedForAnotherServer() {
        playOnAAndSwitchToB(aPoll: Self.station(time: 54).replacingOccurrences(of: #""4""#, with: #""2""#))
        store.save(index: 4, position: 30, at: Date(), owner: store.ownerNow())
        coordinator.saveCurrentPositionForRecovery()
        pass(1)
        XCTAssertEqual(store.savedSet(for: .server(Self.uuidA))?.position ?? 0, 0)
        assertSet(of: Self.uuidB, index: 4, position: 30, timestamp: true)
    }

    /// B is on a station while A's song plays on: the song keeps its place.
    func testAnotherServersStationDoesNotEraseThePlaceOfTheSongPlaying() {
        playOnAAndSwitchToB(aPoll: #"{"result":{"mode":"play","time":100,"duration":300,"player_connected":1,"playlist_cur_index":"2","playlist_tracks":5}}"#)
        XCTAssertGreaterThan(coordinator.getCurrentTimeForSaving(), 90, "precondition: A's song plays on")
        coordinator.sendLockScreenCommand("pause")
        pass(1)
        XCTAssertGreaterThan(store.savedSet(for: .server(Self.uuidA))?.position ?? 0, 90)
    }

    /// `disconnect()` during the wait before a restart connects again.
    func testAnAttemptUnderWayDoesNotConnectAfterADisconnect() {
        let client = SlimProtoClient()
        client.connect()
        client.disconnect()
        XCTAssertFalse(runMain(upTo: 1) { self.a.slim.helo(ofConnection: 0) != nil }, "the server left got a HELO")
    }

    /// Nothing is heard yet, so the play/pause key means play.
    func testThePlayPauseKeyPlaysDuringASilentRecovery() {
        connect(to: a)
        savePosition()
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "precondition: the jump was sent")
        coordinator.didStartDirectStream(url: a.streamURL, format: "WAV", startTime: 0, replayGain: 1,
                                         autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 10) { AudioManager.shared.getPlayerState() == "Playing" }, "precondition: the muted stream plays")
        XCTAssertTrue(coordinator.silentRecoveryOwnsMute && AudioManager.shared.isSilentRecoveryMuted, "precondition: still muted")

        coordinator.toggleLockScreenPlayPause()
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
        XCTAssertFalse(AudioManager.shared.isSilentRecoveryMuted, "left muted")
        pass(1)   // past the pause on playback start and its 0.5 s fallback
        // The recovery's own pause may still be on its way when the key is pressed.
        XCTAssertEqual(a.pauses().last?.contains(#"["pause","0"]"#), true, "the key did not have the last word: \(a.pauses())")
        XCTAssertLessThanOrEqual(a.web.requests(since: 0).filter { $0.contains(#"["pause","1"]"#) }.count, 1, "the key paused")
        coordinator.didStopStream()
    }

    /// The silent recovery's jump is out and its stream is still opening.
    func testTheUsersSwitchEndsASilentRecovery() {
        useBackup()
        connect(to: a)
        savePosition()
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "precondition: the jump was sent")
        XCTAssertTrue(coordinator.silentRecoveryOwnsMute, "precondition: the pause is armed")
        coordinator.didStartDirectStream(url: a.streamURL, format: "WAV", startTime: 0, replayGain: 1,
                                         autostart: UInt8(ascii: "1"))

        let audio = AudioManager.shared
        coordinator.switchToOtherServer()
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
        XCTAssertFalse(audio.isSilentRecoveryMuted, "left muted")
        var oldStreamPlayed = false
        XCTAssertTrue(runMain(upTo: 5) {
            oldStreamPlayed = oldStreamPlayed || audio.getPlayerState() == "Playing"
            return self.b.slim.helo(ofConnection: 0) != nil
        }, "not connected to the new server")
        XCTAssertFalse(oldStreamPlayed, "the old server's stream became audible")
        speak(b)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive })

        coordinator.didStartDirectStream(url: b.streamURL, format: "WAV", startTime: 0, replayGain: 1,
                                         autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 10) { audio.getPlayerState() == "Playing" }, "the new server's stream did not play")
        pass(1)   // past the pause on playback start and its 0.5 s fallback
        XCTAssertEqual(b.pauses(), [], "the old recovery paused the new server")
        XCTAssertEqual(audio.getPlayerState(), "Playing")
        coordinator.didStopStream()
    }

    // MARK: - The reconnect HELO and the session's server

    private func playAndPause(on server: Server) {
        let audio = AudioManager.shared
        audio.startPushStreamPlayback(url: "http://127.0.0.1:\(server.web.port)/stream.wav", format: "wav")
        XCTAssertTrue(runMain(upTo: 10) { audio.getPlayerState() == "Playing" },
                      "precondition: the push stream plays (state \(audio.getPlayerState()))")
        audio.pause()
        XCTAssertTrue(runMain(upTo: 5) { audio.getPlayerState() == "Paused" })
    }

    private func heloSaysReconnect(_ server: Server, connection: Int) -> Bool? {
        server.slim.helo(ofConnection: connection).map { $0[32] & 0x40 != 0 }
    }

    /// A reconnect to the server that has our session says "reconnect"; a
    /// connection to another server does not; and a socket that connects to
    /// another address where nothing speaks SlimProto (a tunnel or proxy
    /// with no LMS behind it, bd 92bz.20) takes the session from nobody.
    func testTheReconnectHeloIsOnlyForTheServerThatHasTheSession() {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        connect(to: a)
        playAndPause(on: a)
        XCTAssertEqual(coordinator.sessionServer, a.sessionName)

        // The connection drops; the app reconnects by itself, to the same server.
        a.slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.heloSaysReconnect(self.a, connection: 1) != nil }, "no reconnect to the same server")
        XCTAssertEqual(heloSaysReconnect(a, connection: 1), true, "a reconnect to the session's server must say so")
        speak(a)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive })

        // It drops again, and Settings name another address by the time the
        // app reconnects. A socket connects there; nothing ever speaks on it.
        usePrimary(b)
        a.slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.heloSaysReconnect(self.b, connection: 0) != nil }, "no connection to the other address")
        XCTAssertEqual(heloSaysReconnect(b, connection: 0), false, "a HELO to another server than the session's says reconnect")
        pass(0.3)
        XCTAssertEqual(coordinator.sessionServer, a.sessionName, "a socket nothing spoke on took over the session")
        XCTAssertEqual(coordinator.recoverySession.endpoint, a.endpoint, "a socket nothing spoke on took over the saved position")

        // Back to the server that has the session: still a reconnect.
        usePrimary(a)
        b.slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.heloSaysReconnect(self.a, connection: 2) != nil }, "no reconnect to the session's server")
        XCTAssertEqual(heloSaysReconnect(a, connection: 2), true,
                       "the session's server got a plain HELO after a silent socket elsewhere: LMS restarts the song")
    }

    /// The other server does speak: the session is its own from then on, and
    /// going back to the first is a new session there.
    func testASessionOnAnotherServerEndsTheFirstOnesReconnect() {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        connect(to: a)
        playAndPause(on: a)
        usePrimary(b)
        a.slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.heloSaysReconnect(self.b, connection: 0) != nil })
        XCTAssertEqual(heloSaysReconnect(b, connection: 0), false)
        speak(b)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.sessionServer == self.b.sessionName }, "the server spoke: the session is its own")
        XCTAssertEqual(coordinator.recoverySession.endpoint, b.endpoint)
    }

    // MARK: - Settings edited, reset, and what arrives late

    /// Settings are edited while the connect is under way: the socket is the
    /// old address's, commands would go to the new one. No saved position is
    /// applied until both are one server again.
    func testNoJumpWhileSettingsNameAnotherServerThanTheSocket() {
        connect(to: a)
        savePosition()
        disconnect()

        let before = a.slim.connectionCount
        coordinator.connect()                     // the attempt is under way, to A
        settings.serverWebPort = b.web.port       // Settings move on before it connects
        XCTAssertTrue(runMain(upTo: 5) { self.a.slim.connectionCount == before + 1 && self.coordinator.isConnected })
        speak(a)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive })
        XCTAssertNil(coordinator.serverConnectionToken, "precondition: Settings name another address than the socket's")

        let markA = a.web.requestCount
        recoverSilently()
        pass(SlimProtoCoordinator.identityAnswerWait + 1)
        XCTAssertEqual(b.jumps(), [], "the saved position went to the address Settings were edited to")
        XCTAssertEqual(a.jumps(since: markA), [])
        XCTAssertTrue(store.resumeUnit().hasTimestamp, "the saved position was dropped")

        // Settings name the socket's server again: the waiting recovery goes on, there.
        settings.serverWebPort = a.web.port
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps(since: markA).isEmpty }, "the recovery did not go on")
        assertJump(a.jumps(since: markA).first, index: 2, seconds: 30)
        XCTAssertEqual(b.jumps(), [])
    }

    /// Reset All Settings while the jump is at the server: its answer writes nothing.
    func testAResetWhileTheJumpIsOutLeavesNothingSaved() {
        connect(to: a)
        savePosition()
        a.web.holdRequests(containing: #""jump""#)
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #""jump""#) == 1 }, "precondition: the jump is at the server")

        coordinator.endSessionForReset()
        for key in RecoveryStore.allDefaultsKeys { UserDefaults.standard.removeObject(forKey: key) }   // what the reset does
        XCTAssertFalse(store.isOpen)
        a.web.releaseHeld(with: #"{"result":{}}"#)
        pass(0.5)
        savePosition()   // and nothing else saves before the next connect
        for key in RecoveryStore.allDefaultsKeys {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), "\(key) was written after the reset")
        }
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
    }

    /// A recovery asks the server which track it is on (no index saved) and
    /// the app is on another server by the time the answer arrives. The
    /// silent recovery's first `status` (is the server playing us?) is
    /// answered; the SECOND one, which asks for the track, is the one held,
    /// and it is answered with a real queue.
    func testAnAnswerForTheServerBeforeDoesNothingOnTheNextOne() {
        connect(to: a)
        store.setPosition(30)
        store.setTimestamp(Date())
        a.statusReply = #"{"result":{"mode":"pause","playlist_tracks":9,"playlist_cur_index":5}}"#
        a.web.holdRequests(containing: #""status","-",1]"#, afterFirst: 1)
        let asked = a.web.requestCount
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #""status","-",1]"#) == 1 },
                      "precondition: the recovery asked A for its track")
        XCTAssertEqual(a.web.requests(since: asked).filter { $0.contains(#""status","-",1]"#) }.count, 2,
                       "precondition: the held request is the second one, after the answered preflight")
        let generation = store.generation

        disconnect()
        usePrimary(b)
        connect(to: b)
        XCTAssertNotEqual(store.generation, generation, "a change of server does not void what was in flight")
        let mark = b.web.requestCount
        a.web.releaseHeld(with: #"{"result":{"playlist_cur_index":5,"playlist_tracks":9,"mode":"pause"}}"#)
        pass(1.5)
        XCTAssertEqual(b.jumps(since: mark), [], "A's answer made the app jump on B")
        XCTAssertEqual(a.jumps(), [])
        XCTAssertNil(store.resumeUnit().index, "A's track index was saved as B's")
        XCTAssertFalse(store.resumeUnit().hasTimestamp)
        assertNoSet(of: Self.uuidB, "after A's late answer")
        // A's own: the position as saved; the late index was not written into
        // it either (the answer was for a connection that is gone).
        assertSet(of: Self.uuidA, index: nil, position: 30, timestamp: true)
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
    }

    /// The jump's answer arrives after the address turned out to be another
    /// LMS's: the jump cannot be unsent, but nothing of it is saved as that
    /// LMS's, and the old one's position is kept.
    func testAnIdentityThatArrivesAfterTheJumpKeepsTheOldServersPosition() {
        SlimProtoCoordinator.silentStreamChecks = 7   // 3.5 s: outlasts the checks before the reconnect
        connect(to: a)
        savePosition()
        disconnect()
        a.identity = Self.uuidB                   // the address is B's now, and slow to say so
        a.web.holdRequests(containing: "serverstatus")
        connect(to: a, verified: false)
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "precondition: the wait ran out and the jump went out")

        a.web.releaseHeld(with: #"{"result":{"uuid":"\#(Self.uuidB.uuid)"}}"#)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .conflict(Self.uuidB) },
                      "not a conflict (\(coordinator.serverVerification.logDescription))")
        pass(0.5)
        // A's set is exactly as it was before this connection: the jump that
        // went to B used up nothing of it.
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the jump went to B")
        // Nothing of it is B's (review round 2, B2): what was used and
        // written before the answer was kept apart, and is dropped.
        assertNoSet(of: Self.uuidB, "after the jump went to B")
        XCTAssertNil(store.resumeUnit().index)
        XCTAssertFalse(store.resumeUnit().hasTimestamp)
        XCTAssertNil(coordinator.reconnectTarget)

        // Finding 3: the clock was set to A's 30 s before the jump. It is not
        // B's: a pause, the periodic save and a lost connection save nothing of it.
        XCTAssertTrue(coordinator.playbackClockIsUnknown)
        XCTAssertEqual(coordinator.getCurrentTimeForSaving(), 0, "the clock still holds the position seeded for A")
        coordinator.sendLockScreenCommand("pause")
        coordinator.saveCurrentPositionForRecovery()
        pass(1.5)                                  // the 1 Hz writer too
        assertNoSet(of: Self.uuidB, "after a pause on B")
        a.slim.dropConnections()                   // the disconnect save
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.connectionIsLive })
        pass(0.5)
        assertNoSet(of: Self.uuidB, "after the connection to B was lost")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the connection to B was lost")
        // The silent recovery's own ending is untouched: nothing stays muted.
        XCTAssertTrue(runMain(upTo: 15) { !self.coordinator.silentRecoveryOwnsMute })
        XCTAssertFalse(AudioManager.shared.isSilentRecoveryMuted)

        coordinator.disconnect()
        pass(0.3)
        a.identity = Self.uuidA
        connect(to: a)
        XCTAssertEqual(store.resumeUnit().index, 2)
        XCTAssertEqual(store.resumeUnit().position, 30, "A's position was used up by a jump that went to B")
        XCTAssertTrue(store.resumeUnit().hasTimestamp)
    }

    // MARK: - Review round 1

    /// The LMS the position was saved for, at an address the app has no
    /// record of (a new DHCP lease, an edited web port), asking for a login.
    private func onAsServerAAtAnUnrecordedAddressThatAsksForALogin() {
        connect(to: a)
        savePosition()
        disconnect()
        b.identity = Self.uuidA
        b.asksForALogin = true
        usePrimary(b)
        connect(to: b, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) },
                      "precondition: the identity request was refused")
        XCTAssertNil(coordinator.serverIdentityStore.identity(for: b.endpoint), "precondition: nothing is recorded for the address")
    }

    /// Finding 1: no blind jump while the server refuses to say which LMS
    /// it is, and the resume is not lost: the app keeps asking, and the
    /// position is restored (silently, ending paused) when it answers.
    func testAPositionAtAnUnrecordedAddressIsRestoredOnceTheServerSaysWhichLMSItIs() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        XCTAssertFalse(store.resumeUnit().hasTimestamp)
        XCTAssertTrue(store.hasUndecidedPosition)
        XCTAssertTrue(store.hasPositionToRestore, "the app-open gates see nothing to restore")

        let mark = b.web.requestCount
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute },
                      "the recovery did not settle and keep the resume pending")
        XCTAssertEqual(b.jumps(), [], "a blind jump at an address nothing is known about")
        XCTAssertFalse(AudioManager.shared.isSilentRecoveryMuted)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "while the server refuses")
        XCTAssertTrue(runMain(upTo: 6) { !self.b.web.requests(since: mark).filter { $0.contains("serverstatus") }.isEmpty },
                      "the server was not asked again which LMS it is")
        XCTAssertEqual(b.jumps(), [])

        b.asksForALogin = false                    // the keychain unlocked, or the server stopped refusing
        XCTAssertTrue(runMain(upTo: 15) { !self.b.jumps().isEmpty },
                      "the resume was lost: nothing restarted it when the server said which LMS it is")
        assertJump(b.jumps().first, index: 2, seconds: 30)
        XCTAssertEqual(b.jumps().count, 1)
        XCTAssertNil(coordinator.silentResumeAwaitingIdentity)
        let markA = a.web.requestCount
        assertTheJumpIsFollowedByItsPause(on: b, since: mark)
        XCTAssertEqual(a.pauses(since: markA) + a.jumps(since: markA), [], "something went to the other server")
        XCTAssertTrue(runMain(upTo: 5) { !self.store.hasTimestamp().value }, "the position was not used up")
        assertSet(of: Self.uuidA, index: 2, position: nil, timestamp: false, "after its jump landed")
        XCTAssertEqual(store.parkedOwners, [])
    }

    /// The same, and what was in the way was the login: saving it asks at once.
    func testALoginEnteredAfterTheRefusalRestoresThePosition() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25   // not by the periodic asking
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute })
        XCTAssertEqual(b.jumps(), [])

        b.asksForALogin = false
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)   // what saving the login in Settings posts
        XCTAssertTrue(runMain(upTo: 8) { !self.b.jumps().isEmpty }, "the login arrived and the position was not restored")
        assertJump(b.jumps().first, index: 2, seconds: 30)
        XCTAssertTrue(runMain(upTo: 5) { !self.store.hasTimestamp().value }, "the position was not used up")
        assertSet(of: Self.uuidA, index: 2, position: nil, timestamp: false, "after its jump landed")
    }

    /// The same, and the user presses Pause meanwhile: that wins. Nothing is
    /// restored behind their back later. (Play: see the round 2 tests.)
    func testAUserPauseEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute })
        coordinator.sendLockScreenCommand("pause")
        XCTAssertNil(coordinator.silentResumeAwaitingIdentity)
        b.asksForALogin = false
        pass(2)
        XCTAssertEqual(b.jumps(), [], "a position was restored after the user's own command")
        // Kept, for the next time the app opens.
        XCTAssertTrue(store.hasPositionToRestore)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// The same address, and it turns out to be ANOTHER LMS: no jump, ever,
    /// and the first one's position stays its own.
    func testAnUnrecordedAddressThatTurnsOutToBeAnotherLMSGetsNoJump() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        connect(to: a)
        savePosition()
        disconnect()
        b.asksForALogin = true                     // B's own uuid
        usePrimary(b)
        connect(to: b, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute })

        b.asksForALogin = false
        XCTAssertTrue(runMain(upTo: 10) { self.coordinator.serverVerification.answered == Self.uuidB })
        pass(1)
        XCTAssertEqual(b.jumps(), [], "A's position was applied to B")
        XCTAssertNil(coordinator.silentResumeAwaitingIdentity)
        XCTAssertFalse(store.hasPositionToRestore)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
        assertNoSet(of: Self.uuidB)
    }

    /// Finding 2: the silent recovery's `status` reply arrives after Settings
    /// moved to another server (the store has not seen a new server yet).
    /// Nothing is sent to that server; the recovery goes on when commands
    /// reach the position's server again.
    func testADelayedStatusReplyDoesNotSendTheJumpToTheServerSettingsMovedTo() {
        SlimProtoCoordinator.silentStreamChecks = 4
        connect(to: a)
        savePosition()
        a.web.holdRequests(containing: #"["status","-",1]"#)
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #"["status","-",1]"#) == 1 }, "precondition: the preflight is at A")
        let markA = a.web.requestCount
        let markB = b.web.requestCount
        usePrimary(b)
        a.web.releaseHeld(with: #"{"result":{"mode":"pause"}}"#)
        pass(1)
        XCTAssertEqual(b.jumps(), [], "A's position was sent to B")
        XCTAssertEqual(b.pauses(since: markB), [])
        XCTAssertEqual(a.jumps(), [])
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "while Settings name B")
        assertNoSet(of: Self.uuidB)
        XCTAssertTrue(coordinator.silentRecoveryOwnsMute, "the suspended recovery gave the mute up")

        usePrimary(a)                              // commands reach A again
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "the suspended recovery did not go on")
        assertJump(a.jumps().first, index: 2, seconds: 30)
        assertSilentRecoveryEndedPaused(on: a, since: markA, notOn: b, otherSince: markB)
        assertSet(of: Self.uuidA, index: 2, position: nil, timestamp: false, "after its jump landed")
        assertNoSet(of: Self.uuidB)
    }

    /// The same gap during a deliberate disconnect: the reply arrives while
    /// the connection is being closed.
    func testAStatusReplyDuringADisconnectSendsNoJump() {
        connect(to: a)
        savePosition()
        a.web.holdRequests(containing: #"["status","-",1]"#)
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #"["status","-",1]"#) >= 1 })
        coordinator.disconnect()
        a.web.releaseHeld(with: #"{"result":{"mode":"pause"}}"#)
        pass(1)
        XCTAssertEqual(a.jumps(), [], "a jump went out on a connection that was being closed")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// Finding 5: Settings are edited to another server and the app
    /// disconnects (ContentView). The save before the disconnect asks the
    /// server Settings name NOW: its index is not the session's.
    func testTheDisconnectSaveDoesNotWriteAnotherServersIndex() {
        connect(to: a)
        savePosition()
        serverReports(time: 40, playing: false, on: a)
        b.statusReply = #"{"result":{"playlist_cur_index":7,"playlist_tracks":9,"mode":"pause"}}"#
        usePrimary(b)
        let mark = b.web.requestCount
        disconnect()
        pass(1.0)
        XCTAssertEqual(b.web.requests(since: mark).filter { $0.contains(#"["status""#) }, [], "the save asked B for its index")
        // A's set: its own index, the position the app had.
        assertSet(of: Self.uuidA, index: 2, position: 40, timestamp: true, "after the disconnect save")
        assertNoSet(of: Self.uuidB)
        usePrimary(a)
        connect(to: a)
        XCTAssertEqual(store.resumeUnit().index, 2, "B's index was written into A's position")
        XCTAssertEqual(store.resumeUnit().position, 40)
    }

    /// The round trip is still made on the session's own server, and its index is taken.
    func testTheSaveStillAsksTheSessionsOwnServerForItsIndex() {
        connect(to: a)
        savePosition()
        serverReports(time: 40, playing: false, on: a)
        a.statusReply = #"{"result":{"playlist_cur_index":6,"playlist_tracks":9,"mode":"pause"}}"#
        coordinator.saveCurrentPositionForRecovery()
        XCTAssertTrue(runMain(upTo: 5) { self.store.resumeUnit().index == 6 }, "the server's index was not saved")
        assertSet(of: Self.uuidA, index: 6, position: 40, timestamp: true)
    }

    /// Finding 6: a later identity request that fails (a 401 once the phone
    /// is locked) does not erase which LMS the web port answered as on this
    /// connection, and with it this server's own saved position.
    func testAFailedLaterProbeKeepsTheIdentityAlreadyObserved() {
        SlimProtoCoordinator.staleListingWindow = 2
        connect(to: a)
        disconnect()
        a.identity = Self.uuidB
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .conflict(Self.uuidB) })
        savePosition(index: 4, position: 44)
        a.asksForALogin = true                     // the second look is refused
        let asked = a.web.requests(since: 0).filter { $0.contains("serverstatus") }.count
        XCTAssertTrue(runMain(upTo: SlimProtoCoordinator.staleListingWindow + 8) {
            self.a.web.requests(since: 0).filter { $0.contains("serverstatus") }.count > asked
        }, "precondition: the second look was sent")
        pass(1)
        XCTAssertEqual(coordinator.serverVerification, .conflict(Self.uuidB), "the identity observed on this connection was erased")
        XCTAssertEqual(store.resumeUnit().index, 4, "this server's own position is gone")
        XCTAssertEqual(store.resumeUnit().owner, .server(Self.uuidB))
        assertSet(of: Self.uuidB, index: 4, position: 44, timestamp: true)
    }

    /// Finding 10: AUTOMATIC failover (the app's own, after two failed
    /// reconnects), with the position written by the real writers: the 1 Hz
    /// save while playing and the save when the connection is lost.
    func testAnAutomaticFailoverKeepsThePrimarysPositionAndSavesTheBackupsOwn() {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = b.slim.port
        settings.backupServerWebPort = b.web.port
        settings.isBackupServerEnabled = true
        settings.automaticFailoverEnabled = true
        connect(to: a)
        store.setIndex(2)
        a.statusReply = #"{"result":{"playlist_cur_index":2,"playlist_tracks":9,"mode":"play"}}"#
        serverReports(time: 40, playing: true, on: a)
        XCTAssertTrue(runMain(upTo: 5) { self.store.position().value >= 40 }, "the 1 Hz save did not run")
        XCTAssertEqual(store.position().owner, .server(Self.uuidA))

        // The primary goes away for good.
        serverReports(time: 42, playing: false, on: a)
        a.slim.stop()
        XCTAssertTrue(runMain(upTo: 90) { self.b.slim.connectionCount >= 1 && self.settings.currentActiveServer == .backup },
                      "no automatic failover to the backup")
        // An attempt that has reached nothing changes nothing.
        XCTAssertEqual(store.resumeUnit().owner, .server(Self.uuidA), "a failover attempt took the primary's position away")
        XCTAssertTrue(store.resumeUnit().hasTimestamp)
        speak(b)
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification == .verified(Self.uuidB) },
                      "the backup was not verified (\(coordinator.serverVerification.logDescription))")
        XCTAssertFalse(store.resumeUnit().hasTimestamp, "the primary's position is exposed on the backup")
        XCTAssertNil(store.resumeUnit().index)
        assertSet(of: Self.uuidA, index: 2, position: 42, timestamp: true, "after the failover")
        assertNoSet(of: Self.uuidB, "before anything played on the backup")
        XCTAssertEqual(b.jumps(), [])

        // Playing on the backup: the same writers save for the backup.
        serverReports(time: 5, playing: true, on: b)
        XCTAssertTrue(runMain(upTo: 5) { self.store.position().value >= 5 })
        XCTAssertEqual(store.position().owner, .server(Self.uuidB))
        serverReports(time: 7, playing: false, on: b)
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 5) { self.store.hasTimestamp().value })
        XCTAssertEqual(store.savedSet(for: .server(Self.uuidB))?.position ?? 0, 7, accuracy: 0.5)
        assertSet(of: Self.uuidA, index: 2, position: 42, timestamp: true, "after saves on the backup")
    }

    // MARK: - Review round 2

    /// B1: Play on the lock screen at an address nothing is recorded for,
    /// while the server does not say which LMS it is. A plain unpause would
    /// start the track from its beginning and the position would be gone:
    /// the play waits for the answer and jumps.
    func testALockScreenPlayWaitsForTheServersIdentityAndJumpsToThePosition() {
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        let mark = b.web.requestCount
        coordinator.sendLockScreenCommand("play")
        pass(SlimProtoCoordinator.identityAnswerWait + 1)
        XCTAssertEqual(b.plainPlays(since: mark), [], "a plain play went out while it was not known whose position this is")
        XCTAssertEqual(b.jumps(), [])
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "while the play waits")

        b.asksForALogin = false
        XCTAssertTrue(runMain(upTo: 6) { !self.b.jumps().isEmpty }, "the play did not jump once the server said which LMS it is")
        assertJump(b.jumps().first, index: 2, seconds: 30)
        XCTAssertEqual(b.plainPlays(since: mark), [])
    }

    /// B1, the CarPlay app-open branch (`performPlaylistRecovery(shouldPlay: true)`
    /// with no hold of its own before it; the route check needs a car).
    func testACarPlayResumeWaitsForTheServersIdentityAndJumpsToThePosition() {
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        let mark = b.web.requestCount
        coordinator.performPlaylistRecovery(shouldPlay: true)
        pass(SlimProtoCoordinator.identityAnswerWait + 1)
        XCTAssertEqual(b.plainPlays(since: mark), [], "a plain play went out while it was not known whose position this is")
        b.asksForALogin = false
        XCTAssertTrue(runMain(upTo: 6) { !self.b.jumps().isEmpty }, "the resume did not jump once the server said which LMS it is")
        assertJump(b.jumps().first, index: 2, seconds: 30)
        XCTAssertEqual(b.plainPlays(since: mark), [])
    }

    /// B1: the wait is bounded. A server that never says which LMS it is
    /// gets the plain play after the recovery's wait for a server, and the
    /// position stays stored.
    func testAPlayThatWaitedAsLongAsItMayGoesAheadAsAPlainPlay() {
        SlimProtoCoordinator.identityWaitForPlay = 3
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        let mark = b.web.requestCount
        let started = Date()
        coordinator.sendLockScreenCommand("play")
        let limit = SlimProtoCoordinator.identityWaitForPlay
        XCTAssertTrue(runMain(upTo: limit + 8) { !self.b.plainPlays(since: mark).isEmpty }, "the play never went ahead")
        XCTAssertGreaterThan(Date().timeIntervalSince(started), limit - 1, "it did not wait for the server's identity")
        XCTAssertEqual(b.jumps(), [])
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the plain play")
    }

    /// B1: a play at an address that turns out to be ANOTHER LMS gets the
    /// plain play as soon as that is known, and no jump.
    func testAPlayOnWhatTurnsOutToBeAnotherLMSIsAPlainPlay() {
        connect(to: a)
        savePosition()
        disconnect()
        b.asksForALogin = true
        usePrimary(b)
        connect(to: b, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })
        let mark = b.web.requestCount
        coordinator.sendLockScreenCommand("play")
        pass(2)
        XCTAssertEqual(b.plainPlays(since: mark), [])
        b.asksForALogin = false
        XCTAssertTrue(runMain(upTo: 6) { !self.b.plainPlays(since: mark).isEmpty }, "the play did not go ahead on the other LMS")
        XCTAssertEqual(b.jumps(), [], "A's position was applied to B")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// B3: the clock carries its owner. After a change of server nothing is
    /// saved from it until the new server gives it a source, whichever way
    /// the old value got there (here: an automatic failover with the
    /// primary's 42 s still on the clock).
    func testASaveRightAfterAChangeOfServerSavesNothingOfTheOldClock() {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = b.slim.port
        settings.backupServerWebPort = b.web.port
        settings.isBackupServerEnabled = true
        settings.automaticFailoverEnabled = true
        connect(to: a)
        store.setIndex(2)
        serverReports(time: 42, playing: false, on: a)
        b.web.holdRequests(containing: #"["status""#)          // the backup's own time does not arrive yet
        a.slim.stop()
        XCTAssertTrue(runMain(upTo: 90) { self.b.slim.connectionCount >= 1 && self.settings.currentActiveServer == .backup },
                      "no automatic failover to the backup")
        speak(b)
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification == .verified(Self.uuidB) })

        XCTAssertEqual(coordinator.getCurrentTimeForSaving(), 0, "the clock still holds the primary's position")
        coordinator.sendLockScreenCommand("pause")
        coordinator.saveCurrentPositionForRecovery()
        pass(1.5)                                              // the 1 Hz writer too
        assertNoSet(of: Self.uuidB, "the primary's 42 s was saved as the backup's")
        assertSet(of: Self.uuidA, index: 2, position: 42, timestamp: true, "after saves on the backup")

        // The backup reports its own time: that is saved as its.
        b.web.holdRequests(containing: "nothing more")
        b.web.releaseHeld(with: #"{"result":{}}"#)
        coordinator.didPauseStream()                           // LMS confirms the pause
        b.statusReply = #"{"result":{"mode":"pause","playlist_cur_index":1,"playlist_tracks":9}}"#
        serverReports(time: 12, playing: false, on: b)
        coordinator.saveCurrentPositionForRecovery()
        XCTAssertTrue(runMain(upTo: 5) { self.store.savedSet(for: .server(Self.uuidB))?.hasTimestamp == true })
        XCTAssertEqual(store.savedSet(for: .server(Self.uuidB))?.position ?? 0, 12, accuracy: 1)
        assertSet(of: Self.uuidA, index: 2, position: 42, timestamp: true, "after the backup's own save")
    }

    /// R7: whose a stream is, by identity (and by address only when one of
    /// the two connections never said which LMS it is).
    func testAStreamIsAnotherServersByIdentityNotByConnection() {
        let here = ServerEndpoint(host: "10.0.0.1", webPort: 9000)
        let there = ServerEndpoint(host: "10.0.0.2", webPort: 9000)
        func other(_ stream: ServerIdentity?, _ at: ServerEndpoint, _ owner: RecoveryStore.Owner?, conflict: Bool = false) -> Bool {
            SlimProtoCoordinator.isAnotherServer(streamVerifiedAs: stream, arrivedAt: at,
                                                 session: RecoveryStore.SessionOwner(owner: owner, endpoint: here),
                                                 addressInConflict: conflict)
        }
        XCTAssertFalse(other(Self.uuidA, here, .server(Self.uuidA)), "a new connection to the same LMS")
        XCTAssertFalse(other(Self.uuidA, there, .server(Self.uuidA)), "the same LMS at a new address")
        XCTAssertTrue(other(Self.uuidA, here, .server(Self.uuidB)), "another LMS at the same address")
        XCTAssertTrue(other(Self.uuidA, there, .server(Self.uuidB)))
        XCTAssertFalse(other(nil, here, .server(Self.uuidA)), "an unidentified stream from the session's own address")
        XCTAssertFalse(other(Self.uuidA, here, .endpoint(here)), "the session's server has not answered yet")
        XCTAssertTrue(other(nil, there, .server(Self.uuidA)))
        XCTAssertTrue(other(Self.uuidA, here, .endpoint(here), conflict: true), "another LMS has answered at the address since")
        XCTAssertFalse(other(Self.uuidA, here, nil), "no session")
    }

    /// A's song plays (track 2, 40 s in), over the push stream or the URL
    /// player, and the connection is lost and made again while it plays on.
    private func playOnAThenReconnect(push: Bool, answeringAs identity: ServerIdentity,
                                      file: StaticString = #filePath, line: UInt = #line) {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        connect(to: a)
        store.setIndex(2)
        if push {
            coordinator.didStartDirectStream(url: a.streamURL, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        } else {
            coordinator.didStartStream(url: a.streamURL, format: "WAV", startTime: 0, replayGain: 1)
        }
        XCTAssertTrue(runMain(upTo: 10) { AudioManager.shared.getPlayerState() == "Playing" },
                      "precondition: the song plays (\(AudioManager.shared.getPlayerState()))", file: file, line: line)
        serverReports(time: 40, playing: true, on: a)
        XCTAssertTrue(runMain(upTo: 5) { self.store.position().value >= 40 }, "precondition: the 1 Hz save runs", file: file, line: line)

        a.identity = identity
        let before = a.slim.connectionCount
        a.slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.a.slim.connectionCount > before && self.a.slim.helo(ofConnection: before) != nil },
                      "precondition: the app reconnected", file: file, line: line)
        speak(a)
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification.answered == identity },
                      "precondition: the server answered (\(coordinator.serverVerification.logDescription))", file: file, line: line)
        XCTAssertEqual(AudioManager.shared.getPlayerState(), "Playing", "precondition: the song played on", file: file, line: line)
    }

    /// R7, the one-server case: a reconnect to the SAME server is no change
    /// of server. The song's boundary moves this server's index on, and its
    /// time is taken.
    private func assertARetainedStreamOfTheSameServerIsTheSessions(push: Bool) {
        playOnAThenReconnect(push: push, answeringAs: Self.uuidA)
        XCTAssertEqual(store.positionOwnerNow().owner, .server(Self.uuidA))
        XCTAssertEqual(store.resumeUnit().index, 2)
        coordinator.bumpRecoveryIndexAtBoundary()
        XCTAssertEqual(store.resumeUnit().index, 3, "the track boundary after a reconnect to the same server was not counted")
        assertNoSet(of: Self.uuidB)
    }

    /// R7: the address answers as ANOTHER LMS on the new connection while
    /// A's song plays on. The position saved is A's, B's time does not
    /// replace the clock, and the song's boundary is not B's.
    private func assertARetainedStreamOfAnotherServerStaysItsOwn(push: Bool) {
        playOnAThenReconnect(push: push, answeringAs: Self.uuidB)
        XCTAssertEqual(store.positionOwnerNow().owner, .server(Self.uuidA), "the old song's position is not its server's")
        a.pollReply = #"{"result":{"mode":"play","time":5,"duration":200,"player_connected":1}}"#   // B says 5 s into its own track
        coordinator.fetchServerTime()
        pass(1.5)
        XCTAssertGreaterThan(coordinator.getCurrentTimeForSaving(), 39, "B's time replaced the clock of A's song")
        XCTAssertEqual(store.savedSet(for: .server(Self.uuidA))?.position ?? 0, 41, accuracy: 3)
        XCTAssertNil(store.savedSet(for: .server(Self.uuidB))?.position, "A's position was saved as B's")
        let indexOfB = store.resumeUnit().index
        coordinator.bumpRecoveryIndexAtBoundary()
        XCTAssertEqual(store.resumeUnit().index, indexOfB, "the end of A's song moved B's index")
        XCTAssertEqual(store.savedSet(for: .server(Self.uuidA))?.index, 2)
    }

    func testARetainedPushStreamOfTheSameServerIsTheSessions() { assertARetainedStreamOfTheSameServerIsTheSessions(push: true) }
    func testARetainedURLStreamOfTheSameServerIsTheSessions() { assertARetainedStreamOfTheSameServerIsTheSessions(push: false) }
    func testARetainedPushStreamOfAnotherServerStaysItsOwn() { assertARetainedStreamOfAnotherServerStaysItsOwn(push: true) }
    func testARetainedURLStreamOfAnotherServerStaysItsOwn() { assertARetainedStreamOfAnotherServerStaysItsOwn(push: false) }

    private static let restartedAtZero = #"{"result":{"mode":"play","time":1,"playlist_cur_index":2,"playlist_tracks":9}}"#

    /// R6: the reconnect's own jumps (here the forgotten-restart correction)
    /// go to the server and over the connection their status was asked on.
    func testTheForgottenRestartCorrectionJumpsOnTheServerItAsked() {
        SlimProtoCoordinator.forgottenRestartWait = 0.3
        connect(to: a)
        coordinator.reconnectTarget = .init(index: 2, position: 30)
        a.statusReply = Self.restartedAtZero
        coordinator.correctForgottenRestart()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "precondition of the next test: this reply makes it jump")
        assertJump(a.jumps().first, index: 2, seconds: 30)
    }

    /// Leaving the car while the server is asked: the correction must land paused.
    func testAPauseDuringTheForgottenRestartCorrectionIsKept() {
        SlimProtoCoordinator.forgottenRestartWait = 0.3
        connect(to: a)
        coordinator.reconnectTarget = .init(index: 2, position: 30)
        a.web.holdRequests(containing: #"["status",0"#)
        coordinator.correctForgottenRestart()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #"["status",0"#) == 1 }, "precondition: the status is at A")
        coordinator.sendLockScreenCommand("pause")
        a.web.releaseHeld(with: Self.restartedAtZero)
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "precondition: LMS is moved")
        XCTAssertTrue(AudioManager.shared.isSilentRecoveryMuted, "the correction starts audible playback")
    }

    func testAForgottenRestartReplyAfterSettingsMovedSendsNoJump() {
        SlimProtoCoordinator.forgottenRestartWait = 0.3
        connect(to: a)
        coordinator.reconnectTarget = .init(index: 2, position: 30)
        a.web.holdRequests(containing: #"["status",0"#)
        coordinator.correctForgottenRestart()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #"["status",0"#) == 1 }, "precondition: the status is at A")
        usePrimary(b)                               // Settings name B; the store has not seen a new server yet
        let markB = b.web.requestCount
        a.web.releaseHeld(with: Self.restartedAtZero)
        pass(1)
        XCTAssertEqual(b.jumps(since: markB), [], "the correction for A's queue was sent to B")
        XCTAssertEqual(a.jumps(), [])
    }

    func testAForgottenRestartReplyOnALaterConnectionSendsNoJump() {
        SlimProtoCoordinator.forgottenRestartWait = 0.3
        SlimProtoConnectionManager.reconnectDelay = 0.3
        connect(to: a)
        coordinator.reconnectTarget = .init(index: 2, position: 30)
        a.web.holdRequests(containing: #"["status",0"#)
        coordinator.correctForgottenRestart()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #"["status",0"#) == 1 })
        let before = a.slim.connectionCount
        a.slim.dropConnections()
        XCTAssertTrue(runMain(upTo: 30) { self.a.slim.connectionCount > before }, "precondition: the app reconnected")
        speak(a)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.connectionIsLive })
        a.web.releaseHeld(with: Self.restartedAtZero)
        pass(1)
        XCTAssertEqual(a.jumps(), [], "a reply asked on the connection before sent a jump on this one")
    }

    /// The silent resume waits for the server's identity (see round 1).
    private func aSilentResumeWaitsForTheServersIdentity(file: StaticString = #filePath, line: UInt = #line) {
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute },
                      "precondition: the resume is pending", file: file, line: line)
    }

    /// Nothing was restored, and the position is still there for the next time the app opens.
    private func assertNothingWasRestored(_ why: String, file: StaticString = #filePath, line: UInt = #line) {
        b.asksForALogin = false
        // The resume is over, and nothing asks for its sake any more: the
        // server says which LMS it is when a login is saved in Settings.
        speak(b)
        XCTAssertTrue(runMain(upTo: 8) {
            NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
            return self.coordinator.serverVerification.answered == Self.uuidA
        }, "precondition: the server said which LMS it is", file: file, line: line)
        XCTAssertTrue(store.resumeUnit().hasTimestamp, "precondition: the position is this server's now", file: file, line: line)
        pass(1)   // a restore is three requests to the local server, one after the other
        XCTAssertEqual(b.jumps(), [], "the position was restored \(why)", file: file, line: line)
        XCTAssertNil(coordinator.silentResumeAwaitingIdentity, file: file, line: line)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, why, file: file, line: line)
        XCTAssertFalse(AudioManager.shared.isSilentRecoveryMuted, file: file, line: line)
    }

    /// R4: no pause goes to a server merely because it has not said which LMS it is.
    func testNothingIsPausedWhileTheResumeWaitsForTheIdentity() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        connect(to: a)
        savePosition()
        disconnect()
        b.identity = Self.uuidA
        b.asksForALogin = true
        usePrimary(b)
        connect(to: b, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })
        let mark = b.web.requestCount
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute })
        pass(1.5)
        XCTAssertEqual(b.pauses(since: mark), [], "the server's player was paused only because its identity is not known")
    }

    /// R4: the pending resume is not for ever.
    func testThePendingResumeExpires() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        SlimProtoCoordinator.pendingResumeLifetime = 1
        aSilentResumeWaitsForTheServersIdentity()
        pass(1.2)
        assertNothingWasRestored("after the resume's time was up")
    }

    /// R4: a stream the server starts over the URL player ends it, as one over the push stream does.
    func testAURLStreamTheServerStartsEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        aSilentResumeWaitsForTheServersIdentity()
        coordinator.didStartStream(url: b.streamURL, format: "WAV", startTime: 0, replayGain: 1)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.silentResumeAwaitingIdentity == nil }, "the stream did not end the pending resume")
        assertNothingWasRestored("over a stream the server started")
    }

    func testAPushStreamTheServerStartsEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        aSilentResumeWaitsForTheServersIdentity()
        coordinator.didStartDirectStream(url: b.streamURL, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.silentResumeAwaitingIdentity == nil }, "the stream did not end the pending resume")
        assertNothingWasRestored("over a stream the server started")
    }

    /// R4: another controller moved the player or changed its queue while
    /// the resume waited (the app saw no stream of it: it is paused there).
    func testAnotherControllersChangeEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        b.statusReply = #"{"result":{"mode":"pause","time":30,"playlist_cur_index":2,"playlist_tracks":9,"playlist_timestamp":100}}"#
        aSilentResumeWaitsForTheServersIdentity()
        b.statusReply = #"{"result":{"mode":"pause","time":0,"playlist_cur_index":5,"playlist_tracks":12,"playlist_timestamp":200}}"#
        assertNothingWasRestored("over what another controller did")
    }

    /// R4: the same server state, and it IS restored (the check above is not what stops everything).
    func testAnUnchangedPlayerIsRestoredOnceTheServerSaysWhichLMSItIs() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        b.statusReply = #"{"result":{"mode":"pause","time":30,"playlist_cur_index":2,"playlist_tracks":9,"playlist_timestamp":100}}"#
        aSilentResumeWaitsForTheServersIdentity()
        b.asksForALogin = false
        XCTAssertTrue(runMain(upTo: 15) { !self.b.jumps().isEmpty }, "the position was not restored")
        assertJump(b.jumps().first, index: 2, seconds: 30)
    }

    /// R4: "Resume position on app open" switched off while it waited.
    func testSwitchingAppOpenRecoveryOffEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        aSilentResumeWaitsForTheServersIdentity()
        settings.enableAppOpenRecovery = false
        assertNothingWasRestored("with app-open recovery switched off")
    }

    /// R4: Settings name another server while it waited.
    func testAnotherServerInSettingsEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        aSilentResumeWaitsForTheServersIdentity()
        let waited = b
        usePrimary(a)
        waited?.asksForALogin = false
        pass(2)
        XCTAssertEqual(b.jumps() + a.jumps(), [], "the position was restored after Settings moved to another server")
        XCTAssertNil(coordinator.silentResumeAwaitingIdentity)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// R4/R10: Reset All Settings while it waited.
    func testAResetEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 0.25
        aSilentResumeWaitsForTheServersIdentity()
        let mark = b.web.requestCount
        coordinator.endSessionForReset()
        b.asksForALogin = false
        pass(2)
        XCTAssertEqual(b.jumps(), [], "a position was restored after Reset All Settings")
        XCTAssertEqual(b.pauses(since: mark), [])
        XCTAssertFalse(AudioManager.shared.isSilentRecoveryMuted)
    }

    // MARK: - Review round 3

    private static let pausedOnTrack2 = #"{"result":{"mode":"pause","time":30,"playlist_cur_index":2,"playlist_tracks":9,"playlist_timestamp":100}}"#
    private static let playerStatus = #"["status","-",1]"#

    /// B1: the server's status poll (here the one that sets the clock on a
    /// new connection) reports another track than the saved one. The saved
    /// target is one unit: its index is not replaced while its position
    /// and timestamp wait to be restored.
    func testAPollDoesNotReplaceTheIndexOfAPositionThatWaitsToBeRestored() {
        connect(to: a)
        savePosition(index: 7, position: 90)
        disconnect()
        a.pollReply = #"{"result":{"mode":"stop","time":0,"playlist_cur_index":2,"playlist_tracks":9,"player_connected":1}}"#
        connect(to: a)
        coordinator.fetchServerTime()
        pass(1.5)
        assertSet(of: Self.uuidA, index: 7, position: 90, timestamp: true, "after the server's poll said track 2")
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "no jump to the saved position")
        assertJump(a.jumps().first, index: 7, seconds: 90)
    }

    /// B1, at a new address of the same LMS: what the poll says before the
    /// server is identified does not end up in its saved target either.
    func testAPollAtAnUnidentifiedAddressDoesNotReplaceTheIndexOnceTheServerAnswers() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        b.pollReply = #"{"result":{"mode":"stop","time":0,"playlist_cur_index":5,"playlist_tracks":9,"player_connected":1}}"#
        coordinator.fetchServerTime()
        pass(1.5)
        b.asksForALogin = false
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification.answered == Self.uuidA })
        pass(0.5)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the server's poll said track 5")
    }

    /// With nothing waiting to be restored the poll keeps the index current, as before.
    func testThePollStillFollowsTheServersTrackWhenNothingWaitsToBeRestored() {
        connect(to: a)
        store.setIndex(2)
        a.pollReply = #"{"result":{"mode":"play","time":3,"playlist_cur_index":4,"playlist_tracks":9,"player_connected":1}}"#
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 5) { self.store.resumeUnit().index == 4 }, "the server's track was not taken")
    }

    /// B2: at an address nothing is recorded for, a new identity request
    /// (a login was saved) is under way when the silent recovery's status
    /// comes back. The position is no more this server's to use than
    /// before the request: no jump on what then answers as another LMS.
    func testAnIdentityRequestUnderWayDoesNotMakeAnUndecidedPositionUsable() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        connect(to: a)
        savePosition()
        disconnect()
        b.asksForALogin = true                     // B's own uuid
        usePrimary(b)
        connect(to: b, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })
        b.web.holdRequests(containing: "status")   // the player's status and the identity request
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { self.b.web.heldCount(containing: Self.playerStatus) >= 1 }, "precondition: the preflight is out")
        let asked = b.web.heldCount(containing: "serverstatus")
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
        XCTAssertTrue(runMain(upTo: 5) { self.b.web.heldCount(containing: "serverstatus") > asked }, "precondition: the identity is being asked")
        XCTAssertFalse(store.resumeUnit().hasTimestamp, "an undecided position is exposed while the identity is asked")
        XCTAssertTrue(store.hasUndecidedPosition)
        b.web.release(containing: Self.playerStatus, with: Self.pausedOnTrack2)
        pass(2)
        XCTAssertEqual(b.jumps(), [], "A's position was sent to a server that had not said which LMS it is")
        b.web.holdRequests(containing: "nothing more")
        b.asksForALogin = false
        b.web.releaseHeld(with: #"{"result":{"uuid":"\#(Self.uuidB.uuid)"}}"#)
        pass(1)
        XCTAssertEqual(b.jumps(), [], "A's position was applied to B")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// B3: the server said which LMS it is and the pending resume goes on
    /// (its status recheck, then the recovery's own). Until its jump is
    /// sent, `cancel` ends it. `window` 1: during the recheck; 2: during
    /// the recovery's own status request.
    private func assertThePendingResumeIsCancelled(inWindow window: Int, by cancel: () -> Void,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        b.statusReply = Self.pausedOnTrack2
        aSilentResumeWaitsForTheServersIdentity()
        b.web.holdRequests(containing: Self.playerStatus)
        b.asksForALogin = false
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
        for step in 1...window {
            XCTAssertTrue(runMain(upTo: 8) { self.b.web.heldCount(containing: Self.playerStatus) >= 1 },
                          "precondition: status request \(step) is out", file: file, line: line)
            if step < window { b.web.release(containing: Self.playerStatus, with: Self.pausedOnTrack2) }
        }
        XCTAssertEqual(b.jumps(), [], file: file, line: line)
        cancel()
        b.web.holdRequests(containing: "nothing more")
        b.web.release(containing: Self.playerStatus, with: Self.pausedOnTrack2)
        pass(1)
        XCTAssertEqual(b.jumps(), [], "the position was restored after it was cancelled", file: file, line: line)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, file: file, line: line)
        XCTAssertTrue(runMain(upTo: 12) { !AudioManager.shared.isSilentRecoveryMuted }, "left muted", file: file, line: line)
    }

    func testAPauseDuringTheResumesStatusRecheckCancelsIt() {
        assertThePendingResumeIsCancelled(inWindow: 1) { coordinator.sendLockScreenCommand("pause") }
    }
    func testAStopDuringTheResumesStatusRecheckCancelsIt() {
        assertThePendingResumeIsCancelled(inWindow: 1) { coordinator.sendLockScreenCommand("stop") }
    }
    func testSwitchingAppOpenRecoveryOffDuringTheStatusRecheckCancelsIt() {
        assertThePendingResumeIsCancelled(inWindow: 1) { settings.enableAppOpenRecovery = false }
    }
    func testAPauseJustBeforeTheResumesJumpCancelsIt() {
        assertThePendingResumeIsCancelled(inWindow: 2) { coordinator.sendLockScreenCommand("pause") }
    }
    func testSwitchingAppOpenRecoveryOffJustBeforeTheJumpCancelsIt() {
        assertThePendingResumeIsCancelled(inWindow: 2) { settings.enableAppOpenRecovery = false }
    }
    /// A newer save in the window: the resume was for the one before it.
    func testANewerSaveJustBeforeTheResumesJumpCancelsIt() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        b.statusReply = Self.pausedOnTrack2
        aSilentResumeWaitsForTheServersIdentity()
        b.web.holdRequests(containing: Self.playerStatus)
        b.asksForALogin = false
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
        XCTAssertTrue(runMain(upTo: 8) { self.b.web.heldCount(containing: Self.playerStatus) >= 1 })
        savePosition(index: 4, position: 44)
        b.web.holdRequests(containing: "nothing more")
        b.web.release(containing: Self.playerStatus, with: Self.pausedOnTrack2)
        pass(1)
        XCTAssertEqual(b.jumps(), [], "the resume jumped although a position was saved after it was put off")
        assertSet(of: Self.uuidA, index: 4, position: 44, timestamp: true)
    }

    /// S1: the wait's time is up while yet another identity request is
    /// under way (the web port does not answer at all): the play goes ahead.
    func testAPlayGoesAheadWhenItsWaitEndsDuringAnIdentityRequest() {
        SlimProtoCoordinator.identityWaitForPlay = 3
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        b.web.holdRequests(containing: "serverstatus")
        let mark = b.web.requestCount
        coordinator.sendLockScreenCommand("play")
        let limit = SlimProtoCoordinator.identityWaitForPlay
        XCTAssertTrue(runMain(upTo: limit + 8) { !self.b.plainPlays(since: mark).isEmpty }, "the play never went ahead")
        XCTAssertEqual(b.jumps(), [])
    }

    /// S2: the silent recovery sends no pause while it waits for the
    /// identity only when nothing arrived to pause. A stream the server
    /// started on this connection is paused as ever.
    func testAStreamThatArrivedIsPausedThoughTheResumeWaitsForTheIdentity() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        b.statusReply = Self.pausedOnTrack2
        coordinator.didStartDirectStream(url: b.streamURL, format: "WAV", startTime: 0, replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 10) { AudioManager.shared.getPlayerState() == "Playing" }, "precondition: the stream plays")
        let mark = b.web.requestCount
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.b.web.requests(since: mark).contains { $0.contains(#"["pause","1"]"#) } },
                      "a stream that arrived was left playing")
        XCTAssertEqual(b.jumps(), [])
    }

    /// S3: Play pressed again during the wait joins it: one wait, one play at its end.
    func testASecondPlayDuringTheWaitJoinsIt() {
        SlimProtoCoordinator.identityWaitForPlay = 3.5
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        let mark = b.web.requestCount
        let started = Date()
        coordinator.sendLockScreenCommand("play")
        pass(2)
        coordinator.sendLockScreenCommand("play")
        let limit = SlimProtoCoordinator.identityWaitForPlay
        XCTAssertTrue(runMain(upTo: limit + 8) { !self.b.plainPlays(since: mark).isEmpty }, "the play never went ahead")
        XCTAssertLessThan(Date().timeIntervalSince(started), limit + 1.5, "the second Play started the wait over")
        pass(4)   // a wait of its own would have ended 2 s after the first
        XCTAssertEqual(b.plainPlays(since: mark).count, 1, "two waits ran side by side")
        XCTAssertEqual(b.jumps(), [])
    }

    /// S3: Pause during the wait ends it.
    func testAPauseDuringThePlaysWaitCancelsIt() {
        SlimProtoCoordinator.identityWaitForPlay = 2.5
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        let mark = b.web.requestCount
        coordinator.sendLockScreenCommand("play")
        pass(1)
        coordinator.sendLockScreenCommand("pause")
        b.asksForALogin = false
        pass(SlimProtoCoordinator.identityWaitForPlay + 1)
        XCTAssertEqual(b.plainPlays(since: mark), [], "the play went ahead after Pause")
        XCTAssertEqual(b.jumps(), [], "the play jumped after Pause")
    }

    /// The same, with Pause between the wait's check and its next try.
    func testAPauseJustBeforeTheWaitsNextTryCancelsIt() {
        SlimProtoCoordinator.identityWaitForPlay = 2.5
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        coordinator.sendLockScreenCommand("play")
        pass(1)
        b.asksForALogin = false
        coordinator.performPlaylistRecovery(shouldPlay: true, serverWaitAttempt: 1)
        coordinator.sendLockScreenCommand("pause")
        pass(SlimProtoCoordinator.identityWaitForPlay + 1)
        XCTAssertEqual(b.jumps(), [], "the play jumped after Pause")
    }

    // MARK: - Review round 4

    private static let pollSaysTrack2At30 =
        #"{"result":{"mode":"pause","time":30,"duration":300,"playlist_cur_index":2,"playlist_tracks":9,"player_connected":1}}"#

    /// Settings are moved to another server and the app disconnects: the
    /// save before it takes the clock's seconds and asks no server for the track.
    private func disconnectWithoutAskingForTheTrack(elsewhere: Server) {
        usePrimary(elsewhere)
        disconnect()
        pass(0.5)
    }

    /// F1 (a): the saved target is track 7 at 90 s, app-open recovery is
    /// switched off, and the paused player is on track 2 at 30 s by the
    /// server's poll. Recovery has decided (it does not run): the poll is
    /// followed again, track and seconds together. Never 7 at 30 s.
    func testWithRecoveryOffThePollIsFollowedAsAPair() {
        connect(to: a)
        savePosition(index: 7, position: 90)
        settings.enableAppOpenRecovery = false
        openApp()
        a.pollReply = Self.pollSaysTrack2At30
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 5) { abs(self.coordinator.getCurrentTimeForSaving() - 30) < 1 }, "precondition: the poll set the clock")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the poll")
        disconnectWithoutAskingForTheTrack(elsewhere: b)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the disconnect save")
    }

    /// F1 (b): the recovery ran and decided not to restore (the server says it plays).
    func testAfterARecoveryThatDidNotRestoreThePollIsFollowedAsAPair() {
        connect(to: a)
        savePosition(index: 7, position: 90)
        a.statusReply = #"{"result":{"mode":"play","time":12,"playlist_cur_index":2,"playlist_tracks":9}}"#
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { !self.coordinator.silentRecoveryOwnsMute && !AudioManager.shared.isSilentRecoveryMuted },
                      "precondition: the recovery decided")
        pass(0.3)
        XCTAssertEqual(a.jumps(), [])
        a.pollReply = Self.pollSaysTrack2At30
        coordinator.fetchServerTime()
        XCTAssertTrue(runMain(upTo: 5) { abs(self.coordinator.getCurrentTimeForSaving() - 30) < 1 }, "precondition: the poll set the clock")
        disconnectWithoutAskingForTheTrack(elsewhere: b)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true, "after the disconnect save")
    }

    /// F1 (c): the recovery has not decided (the silent resume waits for the
    /// server's identity): the target stays whole, 7 at 90 s, whatever the
    /// poll says and whatever is saved meanwhile.
    func testWhileARecoveryIsUndecidedTheSavedTargetStaysWhole() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        connect(to: a)
        savePosition(index: 7, position: 90)
        disconnect()
        b.identity = Self.uuidA
        b.asksForALogin = true
        usePrimary(b)
        connect(to: b, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .failed(answered: nil) })
        openApp()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute })
        b.pollReply = Self.pollSaysTrack2At30
        coordinator.fetchServerTime()
        pass(1.5)
        XCTAssertEqual(coordinator.getCurrentTimeForSaving(), 0, "the poll moved the clock while the saved target waits for its recovery")
        coordinator.saveCurrentPositionForRecovery()
        pass(1.5)
        // The server says which LMS it is: its target is as it was saved.
        b.asksForALogin = false
        b.web.holdRequests(containing: Self.playerStatus)     // the resume goes no further than its recheck
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.serverVerification.answered == Self.uuidA })
        pass(0.5)
        assertSet(of: Self.uuidA, index: 7, position: 90, timestamp: true, "while its recovery was undecided")
    }

    /// F2: another controller moves the paused player between the resume's
    /// status recheck and the recovery's own status request: no jump.
    func testAnotherControllersChangeJustBeforeTheResumesJumpCancelsIt() {
        SlimProtoCoordinator.undecidedReprobeInterval = 25
        b.statusReply = Self.pausedOnTrack2
        aSilentResumeWaitsForTheServersIdentity()
        b.web.holdRequests(containing: Self.playerStatus)
        b.asksForALogin = false
        NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
        XCTAssertTrue(runMain(upTo: 8) { self.b.web.heldCount(containing: Self.playerStatus) >= 1 }, "precondition: the recheck is out")
        b.web.release(containing: Self.playerStatus, with: Self.pausedOnTrack2)
        XCTAssertTrue(runMain(upTo: 8) { self.b.web.heldCount(containing: Self.playerStatus) >= 1 }, "precondition: the recovery's status is out")
        XCTAssertEqual(b.jumps(), [])
        b.web.holdRequests(containing: "nothing more")
        b.web.release(containing: Self.playerStatus,
                      with: #"{"result":{"mode":"pause","time":0,"playlist_cur_index":5,"playlist_tracks":12,"playlist_timestamp":200}}"#)
        pass(1)
        XCTAssertEqual(b.jumps(), [], "the position was restored over what another controller did")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
        XCTAssertTrue(runMain(upTo: 12) { !AudioManager.shared.isSilentRecoveryMuted }, "left muted")
    }

    /// F3: Reset All Settings during a play's wait for the identity. A Play
    /// in the session after it is not taken for one that joins that wait.
    func testAPlayAfterAResetDoesNotJoinTheWaitOfTheSessionBefore() {
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        coordinator.sendLockScreenCommand("play")
        pass(0.6)
        coordinator.endSessionForReset()
        pass(0.3)
        b.asksForALogin = false                    // the new session has nothing to wait for
        connect(to: b)
        let mark = b.web.requestCount
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 4) { !self.b.plainPlays(since: mark).isEmpty || !self.b.jumps(since: mark).isEmpty },
                      "the new session's Play did nothing: it joined a wait that no longer exists")
    }

    /// bd 92bz.43: a stream the server started in a session that Reset All
    /// Settings ended is not a restart still opening in the next session,
    /// and the resume there is not held back for it. (The app the tests run
    /// in is started by its own server at launch, so the first resume of the
    /// class was skipped as "server started a stream recently".)
    func testAStreamStartedBeforeAResetDoesNotHoldBackTheNextSessionsResume() {
        connect(to: a)
        coordinator.didStartDirectStream(url: a.streamURL, format: "WAV", startTime: 0, replayGain: 1,
                                         autostart: UInt8(ascii: "1"))
        coordinator.endSessionForReset()
        pass(0.3)
        connect(to: a)
        savePosition()
        disconnect()
        connect(to: a)

        coordinator.performPlaylistRecovery(shouldPlay: true)
        XCTAssertTrue(runMain(upTo: 8) { !self.a.jumps().isEmpty }, "the resume was held back for a stream of the session before the reset")
        assertJump(a.jumps().first, index: 2, seconds: 30)
    }
}
