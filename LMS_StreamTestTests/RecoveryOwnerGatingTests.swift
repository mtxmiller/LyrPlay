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

        init(uuid: String, player: @escaping () -> String) throws {
            self.uuid = uuid
            slim = try SlimServer()
            web = try WebServer()
            web.respond { [weak self] body in
                guard let self = self else { return nil }
                self.lock.lock(); defer { self.lock.unlock() }
                if !body.contains("serverstatus") {
                    guard body.contains(#"["status","-",1"#), let status = self.playerStatus else { return nil }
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
        var endpoint: ServerEndpoint { ServerEndpoint(host: "127.0.0.1", webPort: web.port) }
        var sessionName: String { "127.0.0.1:\(slim.port)" }
        func jumps(since mark: Int = 0) -> [String] { web.requests(since: mark).filter { $0.contains(#""jump""#) } }
        func pauses(since mark: Int = 0) -> [String] { web.requests(since: mark).filter { $0.contains(#"["pause""#) } }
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
        SlimProtoCoordinator.undecidedReprobeInterval = 5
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

    /// The recovery found nothing to jump to and settled with a plain pause.
    private func waitForRecoveryWithoutJump(on server: Server, since mark: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(runMain(upTo: 8) { server.web.requests(since: mark).contains { $0.contains(#"["pause"#) } },
                      "the recovery did not finish", file: file, line: line)
        pass(0.3)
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
        // B's set is what happened on B: it was told to jump to its track 2
        // (that cannot be unsent, and its player is there now); no position
        // and no timestamp of A's.
        assertSet(of: Self.uuidB, index: 2, position: nil, timestamp: false, "after the jump went to B")
        XCTAssertEqual(store.resumeUnit().owner, .server(Self.uuidB))
        XCTAssertNil(coordinator.reconnectTarget)

        // Finding 3: the clock was set to A's 30 s before the jump. It is not
        // B's: a pause, the periodic save and a lost connection save nothing of it.
        XCTAssertTrue(coordinator.playbackClockIsUnknown)
        XCTAssertEqual(coordinator.getCurrentTimeForSaving(), 0, "the clock still holds the position seeded for A")
        coordinator.sendLockScreenCommand("pause")
        coordinator.saveCurrentPositionForRecovery()
        pass(1.5)                                  // the 1 Hz writer too
        assertSet(of: Self.uuidB, index: 2, position: nil, timestamp: false, "after a pause on B")
        a.slim.dropConnections()                   // the disconnect save
        XCTAssertTrue(runMain(upTo: 5) { !self.coordinator.connectionIsLive })
        pass(0.5)
        assertSet(of: Self.uuidB, index: 2, position: nil, timestamp: false, "after the connection to B was lost")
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
        SlimProtoCoordinator.undecidedReprobeInterval = 1
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        XCTAssertFalse(store.resumeUnit().hasTimestamp)
        XCTAssertTrue(store.hasUndecidedPosition)
        XCTAssertTrue(store.hasPositionToRestore, "the app-open gates see nothing to restore")

        let mark = b.web.requestCount
        recoverSilently()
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
        assertSilentRecoveryEndedPaused(on: b, since: mark, notOn: a, otherSince: a.web.requestCount)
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

    /// The same, and the user presses Play meanwhile: that wins. Nothing is
    /// restored behind their back later.
    func testAUserCommandEndsThePendingResume() {
        SlimProtoCoordinator.undecidedReprobeInterval = 1
        onAsServerAAtAnUnrecordedAddressThatAsksForALogin()
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.coordinator.silentResumeAwaitingIdentity != nil && !self.coordinator.silentRecoveryOwnsMute })
        coordinator.sendLockScreenCommand("pause")
        XCTAssertNil(coordinator.silentResumeAwaitingIdentity)
        b.asksForALogin = false
        pass(4)
        XCTAssertEqual(b.jumps(), [], "a position was restored after the user's own command")
        // Kept, for the next time the app opens.
        XCTAssertTrue(store.hasPositionToRestore)
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// The same address, and it turns out to be ANOTHER LMS: no jump, ever,
    /// and the first one's position stays its own.
    func testAnUnrecordedAddressThatTurnsOutToBeAnotherLMSGetsNoJump() {
        SlimProtoCoordinator.undecidedReprobeInterval = 1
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
        pass(2)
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
        connect(to: a)
        savePosition()
        a.web.holdRequests(containing: #"["status","-",1]"#)
        recoverSilently()
        XCTAssertTrue(runMain(upTo: 8) { self.a.web.heldCount(containing: #"["status","-",1]"#) == 1 }, "precondition: the preflight is at A")
        let markA = a.web.requestCount
        let markB = b.web.requestCount
        usePrimary(b)
        a.web.releaseHeld(with: #"{"result":{"mode":"pause"}}"#)
        pass(2)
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
        pass(2)
        XCTAssertEqual(a.jumps(), [], "a jump went out on a connection that was being closed")
        assertSet(of: Self.uuidA, index: 2, position: 30, timestamp: true)
    }

    /// Finding 5: Settings are edited to another server and the app
    /// disconnects (ContentView). The save before the disconnect asks the
    /// server Settings name NOW: its index is not the session's.
    func testTheDisconnectSaveDoesNotWriteAnotherServersIndex() {
        connect(to: a)
        savePosition()
        coordinator.updateServerTime(position: 40, isPlaying: false)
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
        coordinator.updateServerTime(position: 40, isPlaying: false)
        a.statusReply = #"{"result":{"playlist_cur_index":6,"playlist_tracks":9,"mode":"pause"}}"#
        coordinator.saveCurrentPositionForRecovery()
        XCTAssertTrue(runMain(upTo: 5) { self.store.resumeUnit().index == 6 }, "the server's index was not saved")
        assertSet(of: Self.uuidA, index: 6, position: 40, timestamp: true)
    }

    /// Finding 6: a later identity request that fails (a 401 once the phone
    /// is locked) does not erase which LMS the web port answered as on this
    /// connection, and with it this server's own saved position.
    func testAFailedLaterProbeKeepsTheIdentityAlreadyObserved() {
        connect(to: a)
        disconnect()
        a.identity = Self.uuidB
        connect(to: a, verified: false)
        XCTAssertTrue(runMain(upTo: 5) { self.coordinator.serverVerification == .conflict(Self.uuidB) })
        savePosition(index: 4, position: 44)
        a.asksForALogin = true                     // the second look, 20 s later, is refused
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
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = b.slim.port
        settings.backupServerWebPort = b.web.port
        settings.isBackupServerEnabled = true
        settings.automaticFailoverEnabled = true
        connect(to: a)
        store.setIndex(2)
        a.statusReply = #"{"result":{"playlist_cur_index":2,"playlist_tracks":9,"mode":"play"}}"#
        coordinator.updateServerTime(position: 40, isPlaying: true)
        XCTAssertTrue(runMain(upTo: 5) { self.store.position().value >= 40 }, "the 1 Hz save did not run")
        XCTAssertEqual(store.position().owner, .server(Self.uuidA))

        // The primary goes away for good.
        coordinator.updateServerTime(position: 42, isPlaying: false)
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
        coordinator.updateServerTime(position: 5, isPlaying: true)
        XCTAssertTrue(runMain(upTo: 5) { self.store.position().value >= 5 })
        XCTAssertEqual(store.position().owner, .server(Self.uuidB))
        coordinator.updateServerTime(position: 7, isPlaying: false)
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 5) { self.store.hasTimestamp().value })
        XCTAssertEqual(store.savedSet(for: .server(Self.uuidB))?.position ?? 0, 7, accuracy: 0.5)
        assertSet(of: Self.uuidA, index: 2, position: 42, timestamp: true, "after saves on the backup")
    }
}

