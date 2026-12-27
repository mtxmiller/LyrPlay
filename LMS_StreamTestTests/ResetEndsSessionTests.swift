import XCTest
import Foundation
import Network
import CocoaAsyncSocket
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// bd 92bz.11: Reset All Settings ends the session. Nothing that was on its
/// way from the old server (a SlimProto command, a disconnect report, a
/// JSON-RPC reply, a delayed retry) may act or save anything afterwards, and
/// the next connection is a new one.
///
/// Uses listeners on 127.0.0.1. The shared SettingsManager's server address
/// is changed in memory only and put back.
final class ResetEndsSessionTests: XCTestCase {

    private let settings = SettingsManager.shared
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)?
    private let waits = AppWaits()
    private var lastStart = Date.distantPast
    private var slim: SlimServer!
    private var web: WebServer!
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private let recoveryKeys = ["lyrplay_recovery_index", "lyrplay_recovery_position", "lyrplay_recovery_timestamp"]

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        // A position the host saved before (this simulator's own) is not these tests': tearDown puts it back.
        for key in RecoveryStore.allDefaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        slim = try SlimServer()
        web = try WebServer()
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = slim.port
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        waits.putBack()
        // The host's coordinator must not stay connected to a listener that is going away.
        AudioManager.shared.slimClient?.endSessionForReset()
        slim?.stop()
        web?.stop()
        if let saved {
            settings.serverHost = saved.host
            settings.serverSlimProtoPort = saved.slimPort
            settings.serverWebPort = saved.webPort
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
        }
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
        super.tearDown()
    }

    // MARK: - Waiting on real conditions

    /// Runs the main run loop (blocks queued to main only run while it does)
    /// until `done`, at most `seconds`.
    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    /// Waits WITHOUT running main, so what is queued to main stays queued.
    private func waitOffMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            usleep(2_000)
        }
        return true
    }

    /// Everything queued to main before this call has run when it returns.
    private func drainMain() {
        var ran = false
        DispatchQueue.main.async { ran = true }
        XCTAssertTrue(runMain(upTo: 5) { ran })
    }

    // MARK: - SlimProto connection

    private final class Recorder: SlimProtoClientDelegate {
        var connects = 0
        var disconnects = 0
        var commands: [String] = []
        var payloadSizes: [Int] = []
        func slimProtoDidConnect() { connects += 1 }
        func slimProtoDidDisconnect(error: Error?) { disconnects += 1 }
        func slimProtoDidReceiveCommand(_ command: SlimProtoCommand) {
            commands.append(command.type)
            payloadSizes.append(command.payload.count)
        }
        func slimProtoShouldHeloReconnect() -> Bool { false }
    }

    private static let servPayload: [UInt8] = [127, 0, 0, 1] + Array("1234567890".utf8)

    private static func frame(_ tag: String, payload: [UInt8]) -> Data {
        let length = UInt16(4 + payload.count)
        return Data([UInt8(length >> 8), UInt8(length & 0xff)]) + Data(tag.utf8) + Data(payload)
    }

    private func connectedClient() throws -> (SlimProtoClient, Recorder) {
        let client = SlimProtoClient()
        let recorder = Recorder()
        client.delegate = recorder
        client.connect()
        XCTAssertTrue(runMain(upTo: 5) { recorder.connects == 1 }, "precondition: connected to the local listener")
        XCTAssertTrue(waitOffMain(upTo: 5) { self.slim.connectionCount == 1 })
        return (client, recorder)
    }

    /// A `serv` (it would save a sync group) arrives, then the peer closes.
    /// Returns once the socket queue has handed BOTH to main, where they
    /// wait: main has not run since.
    private func commandAndCloseQueuedToMain() throws -> (SlimProtoClient, Recorder) {
        let (client, recorder) = try connectedClient()
        let socket: GCDAsyncSocket = client.socket
        slim.send(Self.frame("serv", payload: Self.servPayload), thenClose: true)
        XCTAssertTrue(waitOffMain(upTo: 5) { socket.isDisconnected }, "the peer's close did not arrive")
        socket.delegateQueue?.sync { }   // its read and disconnect callbacks have run
        XCTAssertEqual(recorder.commands, [], "precondition: nothing delivered yet")
        XCTAssertEqual(recorder.disconnects, 0, "precondition: nothing delivered yet")
        return (client, recorder)
    }

    func testALateCommandAndDisconnectAreDeliveredNormally() throws {
        let (_, recorder) = try commandAndCloseQueuedToMain()
        drainMain()
        XCTAssertEqual(recorder.commands, ["serv"])
        XCTAssertEqual(recorder.disconnects, 1)
    }

    func testAnAbandonedConnectionDeliversNoCommandAndNoDisconnect() throws {
        let (client, recorder) = try commandAndCloseQueuedToMain()
        client.abandonConnection()   // the command and the disconnect are already queued
        drainMain()
        XCTAssertEqual(recorder.commands, [], "a command received before the reset must not act after it")
        XCTAssertEqual(recorder.disconnects, 0, "no disconnect report: it would arm a reconnect and a recovery")
    }

    /// tvOS can reset while the first connect is still under way.
    func testAbandoningASocketThatIsStillConnecting() {
        settings.serverHost = "192.0.2.1"   // documentation address: never answers
        settings.serverSlimProtoPort = 3483
        let client = SlimProtoClient()
        let recorder = Recorder()
        client.delegate = recorder
        client.connect()
        let old: GCDAsyncSocket = client.socket
        client.abandonConnection()
        XCTAssertTrue(waitOffMain(upTo: 5) { old.isDisconnected })
        drainMain()
        XCTAssertEqual(recorder.connects, 0)
        XCTAssertEqual(recorder.disconnects, 0)
        // The next connect starts a new attempt instead of keeping the old one.
        XCTAssertEqual(client.connect(), .started)
        client.abandonConnection()
    }

    /// Settings are dismissed with only the web port edited while the first
    /// connect is still under way: the attempt was opened for the other
    /// address (the server's identity is asked at the web port), so it is
    /// dropped and a new one started, not kept (bd 92bz.3, review 2).
    func testAnAttemptStillConnectingIsReplacedWhenOnlyTheWebPortChanged() {
        settings.serverHost = "192.0.2.1"   // documentation address: never answers
        settings.serverSlimProtoPort = 3483
        settings.serverWebPort = 9000
        let client = SlimProtoClient()
        let recorder = Recorder()
        client.delegate = recorder
        XCTAssertEqual(client.connect(), .started)
        let old: GCDAsyncSocket = client.socket
        XCTAssertEqual(client.connect(), .keptConnecting, "precondition: an attempt to the same address is kept")
        XCTAssertTrue(client.socket === old)

        settings.serverWebPort = 9001
        XCTAssertEqual(client.connect(), .started, "the attempt to the old web port was kept")
        XCTAssertFalse(client.socket === old)
        XCTAssertEqual(client.socketServer?.endpoint.webPort, 9001)
        XCTAssertTrue(waitOffMain(upTo: 5) { old.isDisconnected })
        drainMain()
        XCTAssertEqual(recorder.connects, 0)
        XCTAssertEqual(recorder.disconnects, 0, "the dropped attempt reported a disconnect: it would arm a reconnect")
        client.abandonConnection()
    }

    /// A read callback of the old socket that was already dispatched when the
    /// reset replaced the socket: its command is dropped…
    func testACommandFromASocketThatIsNotTheCurrentOneIsDropped() throws {
        let (client, recorder) = try connectedClient()
        let body = Self.frame("serv", payload: Self.servPayload).dropFirst(2)
        client.socket(GCDAsyncSocket(), didRead: Data(body), withTag: 1)
        drainMain()
        XCTAssertEqual(recorder.commands, [])
        client.abandonConnection()
    }

    /// …and its next read is not put on the new socket, where it would take
    /// the first bytes of the new server's frame as an old frame's payload.
    func testAHeaderFromASocketThatIsNotTheCurrentOneLeavesTheCurrentSocketAlone() throws {
        let (client, recorder) = try connectedClient()
        // The old socket's header callback: "an 8 byte message follows".
        client.socket(GCDAsyncSocket(), didRead: Data([0, 8]), withTag: 0)
        slim.send(Self.frame("serv", payload: Self.servPayload), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { !recorder.commands.isEmpty }, "the frame on the current socket was not delivered")
        XCTAssertEqual(recorder.commands, ["serv"])
        XCTAssertEqual(recorder.payloadSizes, [Self.servPayload.count], "the frame was cut by a read that belonged to another socket")
        client.abandonConnection()
    }

    // MARK: - The coordinator

    /// The test host's own coordinator. A host that was never set up has
    /// none (the configured ContentView makes it): then one is made and
    /// registered the way ContentView does, so the app would reuse it. Never
    /// a second one.
    private func hostCoordinator() -> SlimProtoCoordinator {
        if let existing = AudioManager.shared.slimClient { return existing }
        let made = SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(made)
        return made
    }

    /// A fresh session with the local listeners: connected, and heard from
    /// the server (so the connection counts as live).
    private func openSession() throws -> SlimProtoCoordinator {
        let coordinator = hostCoordinator()
        coordinator.endSessionForReset()   // whatever the host was doing
        UserDefaults.standard.removeObject(forKey: "SyncGroupID")
        UserDefaults.standard.removeObject(forKey: "SeamlessReconnect")
        recoveryKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try connect(coordinator, expectedConnections: 1)
        return coordinator
    }

    private func connect(_ coordinator: SlimProtoCoordinator, expectedConnections: Int) throws {
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { self.slim.connectionCount == expectedConnections && coordinator.isConnected },
                      "precondition: the coordinator connected to the local listener")
        XCTAssertTrue(runMain(upTo: 5) { self.slim.helo(ofConnection: expectedConnections - 1) != nil }, "no HELO")
        slim.send(Self.frame("vers", payload: Array("9.0.0".utf8)), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { coordinator.connectionIsLive }, "precondition: the connection is live")
        var open = false
        coordinator.whileSessionOpen { open = true }
        XCTAssertTrue(open, "precondition: a connect opens the session")
    }

    private func sessionIsOpen(_ coordinator: SlimProtoCoordinator) -> Bool {
        var open = false
        coordinator.whileSessionOpen { open = true }
        return open
    }

    /// The app's requests the server is holding, as the client sees them.
    private func heldTasks(containing marker: String) -> [URLSessionTask] {
        var found: [URLSessionTask] = []
        let listed = DispatchSemaphore(value: 0)
        URLSession.lms.getAllTasks { tasks in
            found = tasks.filter { task in
                task.originalRequest?.httpBody.map { String(decoding: $0, as: UTF8.self).contains(marker) } ?? false
            }
            listed.signal()
        }
        XCTAssertEqual(listed.wait(timeout: .now() + 5), .success)
        return found
    }

    /// Answers the held requests and returns once the app has handled the
    /// answers: each held request has completed on the client, the session's
    /// (serial) delegate queue has passed their completion handlers (a
    /// request made after them has run its own), and main has drained.
    private func releaseHeldAndSettle(_ coordinator: SlimProtoCoordinator, marker: String, with body: String) {
        let tasks = heldTasks(containing: marker)
        XCTAssertFalse(tasks.isEmpty, "precondition: the held request is a running task of the app's session")
        web.releaseHeld(with: body)
        XCTAssertTrue(runMain(upTo: 8) { tasks.allSatisfy { $0.state == .completed } }, "the held request did not complete")
        var done = false
        coordinator.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": ["", ["version", "?"]]]) { _ in
            DispatchQueue.main.async { done = true }
        }
        XCTAssertTrue(runMain(upTo: 8) { done }, "the settling request was not answered")
        drainMain()
    }

    func testRepliesFromAnEndedSessionAreDroppedAndSaveNothing() throws {
        let coordinator = try openSession()

        func statusReply(endSessionFirst: Bool) -> [String: Any]? {
            web.holdRequests(containing: #""status","-",1]"#)   // not the "tags:" ones the tvOS Now Playing screen polls with
            var reply: [String: Any]?
            coordinator.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": ["", ["status", "-", 1]]]) { answer in
                DispatchQueue.main.async { reply = answer }
            }
            XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount == 1 }, "the request did not reach the server")
            if endSessionFirst { coordinator.endSessionForReset() }
            web.releaseHeld(with: #"{"result":{"playlist_cur_index":7,"mode":"play"}}"#)
            XCTAssertTrue(runMain(upTo: 8) { reply != nil }, "no completion")
            return reply
        }

        // An open session: the reply arrives.
        let normal = statusReply(endSessionFirst: false)
        XCTAssertEqual((normal?["result"] as? [String: Any])?["playlist_cur_index"] as? Int, 7,
                       "precondition: a reply in the same session is delivered")

        // The reset: the reply to a request already at the server is reported as failed…
        let late = statusReply(endSessionFirst: true)
        XCTAssertEqual(late?.isEmpty, true, "a reply from before the reset must not be delivered: \(String(describing: late))")

        // …and nothing can save a position until the next connect.
        coordinator.setRecoveryIndexFromServer(7)
        XCTAssertFalse(sessionIsOpen(coordinator))
        XCTAssertNil(UserDefaults.standard.object(forKey: "lyrplay_recovery_index"))
        XCTAssertFalse(coordinator.isConnected, "the connection is closed, not left to a later disconnect")
        XCTAssertEqual(coordinator.pendingRecoveryTrigger, .none)
    }

    /// A remote Play asks LMS how to resume and takes a failed answer as
    /// "recover": reconnect, recovery trigger, outage hold.
    func testARemotePlayStillBeingDecidedStartsNothingAfterTheReset() throws {
        let coordinator = try openSession()
        web.holdRequests(containing: #""status","-",1]"#)   // not the "tags:" ones the tvOS Now Playing screen polls with
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount == 1 }, "the remote Play did not ask the server")
        XCTAssertTrue(coordinator.remotePlayPending, "precondition: the Play is waiting for the answer")

        coordinator.endSessionForReset()
        XCTAssertFalse(coordinator.remotePlayPending)
        releaseHeldAndSettle(coordinator, marker: #""status","-",1"#, with: #"{"result":{"mode":"pause","player_connected":1}}"#)

        XCTAssertEqual(coordinator.pendingRecoveryTrigger, .none, "the Play started a recovery after the reset")
        XCTAssertFalse(sessionIsOpen(coordinator), "the Play reconnected after the reset")
        XCTAssertEqual(coordinator.connectionState, "Disconnected")
        XCTAssertEqual(slim.connectionCount, 1)
        recoveryKeys.forEach { XCTAssertNil(UserDefaults.standard.object(forKey: $0), $0) }
    }

    /// Paused offline, the forgotten-restart correction goes on without an
    /// answer from LMS: it saves a position and starts a silent recovery.
    func testAForgottenRestartCorrectionWritesNothingAfterTheReset() throws {
        let coordinator = try openSession()
        web.holdRequests(containing: #""status",0,"#)
        coordinator.reconnectTarget = SlimProtoCoordinator.RecoveryTarget(index: 3, position: 42)
        coordinator.lifeboatPausedLocally = true
        coordinator.correctForgottenRestart()
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount == 1 }, "the correction did not ask the server")

        coordinator.endSessionForReset()
        let mark = web.requestCount
        releaseHeldAndSettle(coordinator, marker: #""status",0,"#, with: #"{"result":{"mode":"play","playlist_cur_index":3,"time":1}}"#)

        recoveryKeys.forEach { XCTAssertNil(UserDefaults.standard.object(forKey: $0), $0) }
        XCTAssertEqual(coordinator.pendingRecoveryTrigger, .none)
        XCTAssertFalse(sessionIsOpen(coordinator))
        XCTAssertEqual(web.requests(since: mark).filter { $0.contains("jump") || $0.contains("pause") }, [],
                       "the correction sent commands after the reset")
    }

    /// A pause LMS never confirmed holds the next unpause and is sent again.
    /// After a reset that would be the new server's unpause.
    func testAnUnconfirmedUserPauseDoesNotReachTheNextSession() throws {
        let coordinator = try openSession()
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(coordinator.holdUnpauseForPendingUserPause(),
                      "precondition: an unpause now is held and answered with a pause")
        // Both pauses belong to the old session: let them arrive before the reset.
        XCTAssertTrue(runMain(upTo: 5) { self.web.requests(since: 0).filter { $0.contains(#""pause""#) }.count == 2 })

        coordinator.endSessionForReset()
        try connect(coordinator, expectedConnections: 2)
        let mark = web.requestCount
        XCTAssertFalse(coordinator.holdUnpauseForPendingUserPause(), "the new server's unpause was held for the old pause")
        // Another send of the old pause would be out by now.
        let wait = Date().addingTimeInterval(0.8)
        runMain(upTo: 1) { Date() >= wait }
        XCTAssertEqual(web.requests(since: mark).filter { $0.contains(#""pause""#) }, [], "a pause was sent to the new server")
    }

    /// A silent (app-open) recovery that sent its jump pauses the stream when
    /// it starts playing, muted. After a reset that stream is the next
    /// session's own playback.
    func testASilentRecoveryDoesNotPauseOrMuteTheNextSession() throws {
        let coordinator = try openSession()
        let audio = AudioManager.shared
        UserDefaults.standard.set(2, forKey: "lyrplay_recovery_index")
        UserDefaults.standard.set(30.0, forKey: "lyrplay_recovery_position")
        UserDefaults.standard.set(Date(), forKey: "lyrplay_recovery_timestamp")
        audio.enableSilentRecoveryMode()
        coordinator.performPlaylistRecovery(shouldPlay: false)
        XCTAssertTrue(runMain(upTo: 8) { self.web.requests(since: 0).contains { $0.contains("jump") } },
                      "precondition: the silent recovery sent its jump")
        XCTAssertTrue(coordinator.silentRecoveryOwnsMute, "precondition: the silent recovery is armed")

        coordinator.endSessionForReset()
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
        XCTAssertFalse(audio.isSilentRecoveryMuted, "the output was left muted")

        try connect(coordinator, expectedConnections: 2)
        let mark = web.requestCount
        audio.startPushStreamPlayback(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "wav")
        XCTAssertTrue(runMain(upTo: 10) { audio.getPlayerState() == "Playing" }, "the new session's stream did not play")
        // Past the pause on playback start and its 0.5 s fallback.
        let wait = Date().addingTimeInterval(1.0)
        runMain(upTo: 2) { Date() >= wait }
        XCTAssertEqual(web.requests(since: mark).filter { $0.contains(#""pause""#) }, [], "the old recovery paused the new session")
        XCTAssertEqual(audio.getPlayerState(), "Playing")
        XCTAssertFalse(audio.isSilentRecoveryMuted, "the new session plays muted")
    }

    /// A silent recovery still waiting to hear the server goes on waiting on
    /// the next connection (by design): not across a reset.
    func testASilentRecoveryWaitingForTheServerEndsWithTheSession() throws {
        let coordinator = hostCoordinator()
        coordinator.endSessionForReset()
        recoveryKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        coordinator.connect()   // connected, but the server says nothing
        XCTAssertTrue(runMain(upTo: 5) { self.slim.connectionCount == 1 && coordinator.isConnected })
        UserDefaults.standard.set(2, forKey: "lyrplay_recovery_index")
        UserDefaults.standard.set(30.0, forKey: "lyrplay_recovery_position")
        UserDefaults.standard.set(Date(), forKey: "lyrplay_recovery_timestamp")
        coordinator.performPlaylistRecovery(shouldPlay: false)
        drainMain()
        XCTAssertTrue(coordinator.silentRecoveryOwnsMute, "precondition: the silent recovery is waiting")

        coordinator.endSessionForReset()
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
        UserDefaults.standard.set(2, forKey: "lyrplay_recovery_index")
        UserDefaults.standard.set(30.0, forKey: "lyrplay_recovery_position")
        UserDefaults.standard.set(Date(), forKey: "lyrplay_recovery_timestamp")
        try connect(coordinator, expectedConnections: 2)   // the server talks: the wait would go on now
        let wait = Date().addingTimeInterval(SlimProtoCoordinator.serverWaitInterval * 4)
        runMain(upTo: 3) { Date() >= wait }
        XCTAssertFalse(web.requests(since: 0).contains { $0.contains("jump") }, "the old recovery jumped on the new session")
        XCTAssertFalse(coordinator.silentRecoveryOwnsMute)
    }

    /// Reset with a paused push stream, then the same server is set up
    /// again: that connection must not say "reconnect" (LMS would skip its
    /// stop and restart handling and an unpause would resume the old buffer).
    func testTheNextHeloAfterAResetIsAPlainOne() throws {
        let coordinator = try openSession()
        let audio = AudioManager.shared
        audio.startPushStreamPlayback(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "wav")
        XCTAssertTrue(runMain(upTo: 10) { audio.getPlayerState() == "Playing" },
                      "precondition: the push stream plays (state \(audio.getPlayerState()))")
        audio.pause()
        XCTAssertTrue(runMain(upTo: 5) { audio.getPlayerState() == "Paused" })
        XCTAssertTrue(audio.hasPushStream())
        XCTAssertEqual(coordinator.sessionServer, "127.0.0.1:\(slim.port)")
        XCTAssertTrue(coordinator.slimProtoShouldHeloReconnect(),
                      "precondition: a reconnect now would say so (same server, paused stream)")

        coordinator.endSessionForReset()
        XCTAssertFalse(audio.hasPushStream(), "a paused push stream was left: an unpause would resume it")
        XCTAssertNil(coordinator.sessionServer)
        XCTAssertFalse(coordinator.slimProtoShouldHeloReconnect())

        // Setting up the same server again.
        try connect(coordinator, expectedConnections: 2)
        let helo = try XCTUnwrap(slim.helo(ofConnection: 1))
        XCTAssertEqual(String(decoding: helo.prefix(4), as: UTF8.self), "HELO")
        XCTAssertEqual(helo[32] & 0x40, 0, "the HELO after a reset has the reconnect bit (0x4000) set")
    }

    // MARK: - Saved copies and the server they belong to (bd 92bz.3), through the coordinator

    private static let serverA = "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa"   // made up
    private static let serverB = "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb"

    private func serverStatus(uuid: String, listsUs: Bool) -> String {
        let players = listsUs ? #","players_loop":[{"playerid":"\#(settings.playerMACAddress)","connected":1}]"# : ""
        return #"{"result":{"uuid":"\#(uuid)"\#(players)}}"#
    }

    /// The socket's server names the copies' session, not Settings as they
    /// are when it connects; and an edit of the web port alone counts as
    /// another address, so the connection is replaced.
    func testASocketOpenedBeforeSettingsChangedDoesNotNameTheNewAddressForTheCopies() throws {
        let coordinator = hostCoordinator()
        coordinator.endSessionForReset()
        let webPort = web.port
        coordinator.connect()                     // the attempt is under way, to the server in Settings now
        settings.serverWebPort = webPort + 1      // Settings move on before it connects
        XCTAssertTrue(runMain(upTo: 5) { coordinator.isConnected && self.slim.helo(ofConnection: 0) != nil }, "precondition: the socket connected")
        // The server speaks, as LMS does within milliseconds of the HELO: the
        // session is this socket's from then on (bd 92bz.20).
        slim.send(Self.frame("vers", payload: Array("9.0.0".utf8)), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { coordinator.connectionIsLive }, "precondition: the server spoke")
        XCTAssertNil(coordinator.serverConnectionToken, "the server's identity must not be asked at the new address for the old socket")
        XCTAssertNil(coordinator.lifeboatConnection.endpoint,
                     "the copies recorded for the new address would be exposed for a socket opened to the old one")
        XCTAssertTrue(coordinator.connectionIsToAnotherAddressThanSettings,
                      "an edit of the web port alone must replace the connection: no identity is asked on this one")

        // Settings name the socket's server again: it is the copies' server.
        settings.serverWebPort = webPort
        XCTAssertFalse(coordinator.connectionIsToAnotherAddressThanSettings)
        XCTAssertEqual(coordinator.lifeboatConnection.endpoint, ServerEndpoint(host: "127.0.0.1", webPort: webPort))
    }

    /// An address recorded as server A answers as B without listing us, then
    /// the probe gives up and the connection drops: A's copies are not
    /// exposed for the address again (they were, from the old record).
    func testAnAddressThatAnswersAsAnotherServerIsNotUsedForTheCopiesAfterTheConnectionDrops() throws {
        let a = try XCTUnwrap(ServerIdentity(uuid: Self.serverA))
        web.holdRequests(containing: "serverstatus")
        let coordinator = try openSession()
        coordinator.clearSavedMusic()
        defer { coordinator.clearSavedMusic() }
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount >= 1 }, "the server's identity was not asked")
        web.releaseHeld(with: serverStatus(uuid: Self.serverA, listsUs: true))
        XCTAssertTrue(runMain(upTo: 5) { coordinator.verifiedServerIdentity == a }, "precondition: A is verified")
        XCTAssertEqual(coordinator.savedCopiesServer, a)

        // The connection drops (an outage): A's copies are still this address's.
        coordinator.disconnect()
        XCTAssertTrue(runMain(upTo: 5) { !coordinator.isConnected })
        drainMain()
        XCTAssertEqual(coordinator.savedCopiesServer, a, "precondition: in an outage the session's server's copies stay exposed")

        // Reconnected: the web port answers as B and does not list us.
        web.holdRequests(containing: "serverstatus")
        try connect(coordinator, expectedConnections: 2)
        XCTAssertEqual(coordinator.savedCopiesServer, a, "precondition: while the probe is out, play only")
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount >= 1 }, "the server's identity was not asked on the new connection")
        web.releaseHeld(with: serverStatus(uuid: Self.serverB, listsUs: false))
        XCTAssertTrue(runMain(upTo: 5) { coordinator.savedCopiesServer == nil },
                      "A's copies stayed exposed at an address that answers as B")
        XCTAssertNil(coordinator.verifiedServerIdentity)

        // The probe's later attempts get nothing usable; the connection drops.
        coordinator.disconnect()
        XCTAssertTrue(runMain(upTo: 5) { !coordinator.isConnected })
        drainMain()
        XCTAssertNil(coordinator.savedCopiesServer, "the old record came back once the connection was gone")
    }

    /// A copy of a server that is not exposed any more: its push stream is
    /// freed, not paused (a pause leaves buffered audio the next unpause
    /// plays), and the stop put off to the next turn leaves alone what
    /// started in between.
    func testAStaleCopyIsFreedAndTheLateStopLeavesTheNextStreamAlone() throws {
        let coordinator = try openSession()
        let audio = AudioManager.shared
        let url = "http://127.0.0.1:\(web.port)/stream.wav"
        audio.startPushStreamPlayback(url: url, format: "wav")
        XCTAssertTrue(runMain(upTo: 10) { audio.getPlayerState() == "Playing" },
                      "precondition: the push stream plays (state \(audio.getPlayerState()))")

        // What the cache's change of server does while a copy plays.
        coordinator.copyOwnership.serverChanged(to: nil, copyInUse: true, offlineState: true)
        XCTAssertNotNil(coordinator.copyOwnership.stale)
        coordinator.stopStaleCopies()
        XCTAssertFalse(audio.hasPushStream(), "the other server's audio was left paused: an unpause would play it")
        audio.play()   // LMS's 'u', a lock-screen Play
        drainMain()
        XCTAssertFalse(audio.hasPushStream(), "an unpause resumed the other server's audio")
        XCTAssertNotEqual(audio.getPlayerState(), "Playing")

        // Marked again, stopped at once (as before any start), and then
        // another stream starts before the deferred stop has run.
        coordinator.copyOwnership.serverChanged(to: nil, copyInUse: true, offlineState: true)
        coordinator.stopStaleCopies()
        audio.startPushStreamPlayback(url: url, format: "wav")
        XCTAssertTrue(runMain(upTo: 10) { audio.getPlayerState() == "Playing" }, "precondition: the next stream plays")
        coordinator.stopStaleCopies()   // the deferred one
        drainMain()
        XCTAssertTrue(audio.hasPushStream(), "the late stop freed the stream that started after it")
        XCTAssertEqual(audio.getPlayerState(), "Playing")
        coordinator.endSessionForReset()
    }

    /// A song LMS starts with a 'u' is stopped before that came, and another
    /// one follows: it plays, or waits for its own 'u'.
    func testASongAfterOneThatNeverStartedPlays() throws {
        _ = try openSession()
        let audio = AudioManager.shared
        let url = "http://127.0.0.1:\(web.port)/stream.wav"
        for waits in [false, true] {
            audio.stopPushStreamPlayback()
            audio.startPushStreamPlayback(url: url, format: "wav", waitForUnpause: true)
            XCTAssertTrue(runMain(upTo: 10) { audio.hasPushStream() }, "precondition: the first song has opened")
            runMain(upTo: 1) { false }   // its audio is in
            XCTAssertNotEqual(audio.getPlayerState(), "Playing", "precondition: it waits for its 'u'")
            audio.stop()

            audio.startPushStreamPlayback(url: url, format: "wav", waitForUnpause: waits)
            if waits {
                XCTAssertFalse(runMain(upTo: 1) { audio.getPlayerState() == "Playing" }, "did not wait for its 'u'")
                XCTAssertTrue(audio.hasPushStream(), "its 'u' would not find it")
                audio.play()
            }
            XCTAssertTrue(runMain(upTo: 5) { audio.getPlayerState() == "Playing" }, "silent (waits: \(waits))")
        }
    }

    // MARK: - A saved copy and the connection it may start on (bd 92bz.3, review 2)

    /// LMS's answer to the `status - 2` a strm 's' is decided with: track 0
    /// (id 42, a WAV) from the start. The same on either server.
    private static let statusForStrm = #"{"result":{"mode":"play","time":0,"duration":20,"playlist_cur_index":0,"playlist_tracks":1,"playlist repeat":0,"playlist_loop":[{"playlist index":0,"id":42,"title":"t","duration":20,"type":"wav"}]}}"#
    private static let strmStatus = #""tags:o""#   // only that request has these tags
    private static var seeds: [LifeboatCache] = []

    /// A session on the local listeners, verified as server `a`, with a
    /// complete copy of track 0 (id 42) saved for it: written by a cache of
    /// its own on the app's folder, as a download of an earlier launch.
    /// Every `status`/`serverstatus` request waits for the test from here on
    /// (the plan's too: it gets no answer).
    private func sessionWithASavedCopy(of a: ServerIdentity) throws -> SlimProtoCoordinator {
        UserDefaults.standard.set(2, forKey: "Lifeboat")
        web.holdRequests(containing: "status")
        let coordinator = try openSession()
        coordinator.clearSavedMusic()

        let endpoint = ServerEndpoint(host: "127.0.0.1", webPort: web.port)
        final class Task: LifeboatDownloadTask {
            func resume() {}
            func suspend() {}
            func cancel() {}
        }
        var downloads: [(URLRequest, (URL?, URLResponse?, Error?) -> Void)] = []
        let transport = LifeboatCache.Transport(
            download: { request, finish in downloads.append((request, finish)); return Task() },
            data: { _, _ in },
            url: { URL(string: "http://127.0.0.1:\(endpoint.webPort)\($0)") })
        let seed = LifeboatCache(transport: transport, connection: {
            LifeboatCache.Connection(endpoint: endpoint,
                                     verified: LifeboatCache.Connection.Verified(identity: a, connectionEpoch: 1),
                                     configured: [endpoint])
        })
        let token = try XCTUnwrap(seed.token)
        let track = LifeboatCache.Track(index: 0, id: "42", title: "t", artist: "", album: "", duration: 20, remote: false,
                                        coverID: nil, sourceType: "wav")
        XCTAssertTrue(seed.update(upcoming: [track], elapsed: 0, streamFormat: "WAV", token: token))
        let (request, finish) = try XCTUnwrap(downloads.first, "precondition: the copy's download was started")
        let incoming = FileManager.default.temporaryDirectory.appendingPathComponent("copy-\(UUID().uuidString).wav")
        try WebServer.silentWAV(seconds: 20).write(to: incoming)
        finish(incoming, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        try? FileManager.default.removeItem(at: incoming)
        XCTAssertTrue(runMain(upTo: 5) { seed.fileURL(forIndex: 0) != nil }, "precondition: the copy is saved")
        // Kept for the rest of the run, as the app keeps its one cache:
        // releasing it here aborts on the tvOS simulator (malloc "pointer
        // being freed was not allocated" in the Swift runtime's deinit hop).
        Self.seeds.append(seed)

        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount(containing: "serverstatus") >= 1 }, "the server's identity was not asked")
        web.release(containing: "serverstatus", with: serverStatus(uuid: a.uuid, listsUs: true))
        XCTAssertTrue(runMain(upTo: 5) { coordinator.verifiedServerIdentity == a }, "precondition: A is verified")
        XCTAssertEqual(coordinator.savedCopiesServer, a)
        return coordinator
    }

    /// Leaves nothing of the test's playback for the next one: LMS's stop
    /// ends the polls a stream start begins (they would be requests of the
    /// next test's session).
    private func endPlayback(_ coordinator: SlimProtoCoordinator) {
        coordinator.didStopStream()
        coordinator.endSessionForReset()
        coordinator.clearSavedMusic()
        // A stream start asks for the song's metadata 1 s and 2 s later,
        // whatever happened since: let those go out to this test's server.
        runMain(upTo: 2.2) { Date().timeIntervalSince(self.lastStart) > 2.2 }
    }

    /// The app opens at most 6 connections to a server. The requests held
    /// for no answer (the polls, the plan) would take them all, and the one
    /// the test waits for would never leave the app.
    private func closeOtherHeldRequests() {
        web.closeHeld { !$0.contains("serverstatus") && !$0.contains(Self.strmStatus) }
    }

    /// LMS's strm 's' for track 0, and its `status - 2` answered: the song
    /// plays, from the stream or from the copy.
    private func strm(_ coordinator: SlimProtoCoordinator) {
        closeOtherHeldRequests()
        lastStart = Date()
        let asked = web.heldCount(containing: Self.strmStatus)
        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount(containing: Self.strmStatus) > asked },
                      "precondition: LMS is asked which song the strm is")
        web.release(containing: Self.strmStatus, with: Self.statusForStrm)
        XCTAssertTrue(runMain(upTo: 10) { AudioManager.shared.getPlayerState() == "Playing" },
                      "precondition: the song plays (state \(AudioManager.shared.getPlayerState()))")
    }

    /// The reply order the review named: on a reconnect, `status` for the
    /// strm arrives before the probe's `serverstatus`. Same track id, index
    /// and codec as the saved copy; the copy is the server's that was
    /// verified at this address on the connection before. It streams all
    /// the same: this connection has verified nothing yet. Once the probe
    /// has answered, the same strm plays the copy.
    func testASongStreamsUntilTheServerIsVerifiedOnThisConnection() throws {
        let a = try XCTUnwrap(ServerIdentity(uuid: Self.serverA))
        let coordinator = try sessionWithASavedCopy(of: a)
        defer { endPlayback(coordinator) }

        // Control: verified on this connection, the copy plays and nothing is fetched.
        var fetched = web.streamRequests
        strm(coordinator)
        XCTAssertEqual(coordinator.copyOwnership.current?.server, a, "precondition: on a verified connection the copy plays")
        XCTAssertEqual(web.streamRequests, fetched)
        coordinator.didStopStream()

        // The connection drops and comes back; its probe is not answered yet.
        coordinator.disconnect()
        XCTAssertTrue(runMain(upTo: 5) { !coordinator.isConnected })
        drainMain()
        closeOtherHeldRequests()
        try connect(coordinator, expectedConnections: 2)
        XCTAssertTrue(runMain(upTo: 5) { self.web.heldCount(containing: "serverstatus") >= 1 },
                      "precondition: the probe of the new connection is out")
        XCTAssertEqual(coordinator.savedCopiesServer, a, "precondition: A's copies are exposed (to play on in an outage)")
        XCTAssertNil(coordinator.verifiedServerIdentity)

        fetched = web.streamRequests
        strm(coordinator)   // its status is answered first
        XCTAssertNil(coordinator.copyOwnership.current, "a copy started on a connection that has verified nothing")
        XCTAssertNil(coordinator.copyOwnership.bufferedOwner)
        XCTAssertEqual(web.streamRequests, fetched + 1, "the song was not streamed")

        // The probe answers: the next start of the same song is the copy.
        web.release(containing: "serverstatus", with: serverStatus(uuid: a.uuid, listsUs: true))
        XCTAssertTrue(runMain(upTo: 5) { coordinator.verifiedServerIdentity == a })
        coordinator.didStopStream()
        fetched = web.streamRequests
        strm(coordinator)
        XCTAssertEqual(coordinator.copyOwnership.current?.server, a)
        XCTAssertEqual(web.streamRequests, fetched)
    }

    /// LMS stops a copy (strm q), Settings then name another server, and a
    /// 'u' arrives: nothing of the copy is left to play. The stop frees the
    /// copy's push stream (a pause would keep its audio for the unpause)
    /// and ends its claim, so a splice still under way starts nothing.
    func testACopyStoppedByLMSIsNotResumedAfterAChangeOfServer() throws {
        let a = try XCTUnwrap(ServerIdentity(uuid: Self.serverA))
        let coordinator = try sessionWithASavedCopy(of: a)
        defer { endPlayback(coordinator) }
        let audio = AudioManager.shared
        let webPort = web.port
        strm(coordinator)
        let claim = try XCTUnwrap(coordinator.copyOwnership.current, "precondition: the copy plays")
        XCTAssertEqual(coordinator.copyOwnership.bufferedOwner, a)
        XCTAssertTrue(audio.hasPushStream())

        coordinator.didStopStream()   // strm q
        XCTAssertFalse(coordinator.copyOwnership.holds(claim), "a splice into the stopped copy could still restart it")
        XCTAssertFalse(audio.hasPushStream(), "the stopped copy was left paused: an unpause would play it")
        XCTAssertNil(coordinator.copyOwnership.bufferedOwner)

        settings.serverWebPort = webPort + 1   // another server in Settings
        XCTAssertNil(coordinator.savedCopiesServer)
        drainMain()
        coordinator.didResumeStream()          // strm u
        drainMain()
        XCTAssertFalse(audio.hasPushStream())
        XCTAssertNotEqual(audio.getPlayerState(), "Playing", "the other server's copy was resumed")
        settings.serverWebPort = webPort
    }

    /// strm 'f' flushes what LMS was streaming ahead while the playing song
    /// may go on: unlike 'q', it does not free a copy's push stream.
    func testAFlushDoesNotFreeAPlayingCopysStream() throws {
        let a = try XCTUnwrap(ServerIdentity(uuid: Self.serverA))
        let coordinator = try sessionWithASavedCopy(of: a)
        defer { endPlayback(coordinator) }
        strm(coordinator)
        XCTAssertEqual(coordinator.copyOwnership.bufferedOwner, a, "precondition: the copy plays")
        coordinator.didFlushStream()   // strm f
        XCTAssertTrue(AudioManager.shared.hasPushStream(), "a flush freed the copy's push stream")
        XCTAssertEqual(coordinator.copyOwnership.bufferedOwner, a)
    }

    /// Back online after playing offline, LMS is asked where its queue is
    /// before it is moved to the phone. Leaving the car meanwhile: the move
    /// must not start the music again.
    func testAPauseWhileLMSIsAskedWhereToMoveIsNotUndoneByTheMove() throws {
        let a = try XCTUnwrap(ServerIdentity(uuid: Self.serverA))
        let coordinator = try sessionWithASavedCopy(of: a)
        defer { endPlayback(coordinator) }
        strm(coordinator)
        RecoveryStore.shared.setIndex(0)
        let at5 = Self.statusForStrm.replacingOccurrences(of: #""time":0"#, with: #""player_connected":1,"time":5"#)
        XCTAssertTrue(runMain(upTo: 10) {
            self.web.release(containing: #""status""#, with: at5)   // the clock's polls
            return coordinator.getCurrentTimeForSaving() > 5
        }, "precondition: a position to move LMS to")
        coordinator.disconnect()
        XCTAssertTrue(runMain(upTo: 5) { !coordinator.isConnected })
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(coordinator.lifeboatPausedLocally, "precondition: paused offline")
        SlimProtoCoordinator.recentStreamWindow = 1
        runMain(upTo: 1.2) { false }   // no move is sent that soon after a stream LMS started
        coordinator.sendLockScreenCommand("play")
        XCTAssertTrue(runMain(upTo: 5) { AudioManager.shared.getPlayerState() == "Playing" }, "precondition: plays offline")

        // Not `connect(_:expectedConnections:)`: the app reconnects by itself too.
        coordinator.connect()
        XCTAssertTrue(runMain(upTo: 5) { coordinator.isConnected && self.slim.helo(ofConnection: self.slim.connectionCount - 1) != nil })
        slim.send(Self.frame("vers", payload: Array("9.0.0".utf8)), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { coordinator.connectionIsLive }, "precondition: back online")
        web.release(containing: "serverstatus", with: serverStatus(uuid: a.uuid, listsUs: true))
        let lookup = #""status",0,500"#
        XCTAssertTrue(runMain(upTo: 10) { self.web.heldCount(containing: lookup) == 1 }, "precondition: LMS is asked where to move")
        let mark = web.requestCount
        coordinator.sendLockScreenCommand("pause")
        XCTAssertTrue(runMain(upTo: 5) { self.web.requests(since: mark).contains { $0.contains(#"["pause","1"]"#) } })
        web.release(containing: lookup, with: Self.statusForStrm)
        web.releaseHeld(with: Self.statusForStrm)
        XCTAssertTrue(runMain(upTo: 10) { self.web.requests(since: mark).contains { $0.contains(#""jump""#) } }, "LMS was not moved")
        XCTAssertTrue(AudioManager.shared.isSilentRecoveryMuted, "the move starts audible playback")
    }

    /// Paused, the connection is lost and both servers are unreachable:
    /// automatic failover moves Settings to the backup without connecting.
    /// The copies stay those of the server of the session (Play must still
    /// find them); the user's own switch to the backup is taken at once.
    func testAFailoverThatReachesNoServerKeepsTheSessionsCopies() throws {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        let a = try XCTUnwrap(ServerIdentity(uuid: Self.serverA))
        let before = (settings.backupServerHost, settings.backupServerSlimProtoPort, settings.backupServerWebPort,
                      settings.isBackupServerEnabled, settings.automaticFailoverEnabled)
        defer {
            (settings.backupServerHost, settings.backupServerSlimProtoPort, settings.backupServerWebPort,
             settings.isBackupServerEnabled, settings.automaticFailoverEnabled) = before
        }
        let coordinator = try sessionWithASavedCopy(of: a)
        defer { endPlayback(coordinator) }
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = 1   // nothing listens there
        settings.backupServerWebPort = 1
        settings.isBackupServerEnabled = true
        settings.automaticFailoverEnabled = true

        slim.stop()   // the server is gone: the connection closes, and no attempt connects
        XCTAssertTrue(runMain(upTo: 60) { self.settings.currentActiveServer == .backup },
                      "precondition: automatic failover moved Settings to the backup")
        XCTAssertFalse(coordinator.isConnected)
        XCTAssertEqual(coordinator.savedCopiesServer, a, "an attempt that reached no server hid the session's copies")

        settings.switchToBackupServer()   // the user's own choice
        XCTAssertNil(coordinator.savedCopiesServer, "the user's switch to the other server was not followed")
    }
}

/// The app's waits a test may shorten, as they were before it.
struct AppWaits {
    private let staleListingWindow = SlimProtoCoordinator.staleListingWindow
    private let identityWaitForPlay = SlimProtoCoordinator.identityWaitForPlay
    private let undecidedReprobeInterval = SlimProtoCoordinator.undecidedReprobeInterval
    private let pendingResumeLifetime = SlimProtoCoordinator.pendingResumeLifetime
    private let silentStreamChecks = SlimProtoCoordinator.silentStreamChecks
    private let forgottenRestartWait = SlimProtoCoordinator.forgottenRestartWait
    private let forgottenRestartMuteLimit = SlimProtoCoordinator.forgottenRestartMuteLimit
    private let queueLookupLimit = SlimProtoCoordinator.queueLookupLimit
    private let recentStreamWindow = SlimProtoCoordinator.recentStreamWindow
    private let resumedInPlaceWait = SlimProtoCoordinator.resumedInPlaceWait
    private let reconnectDelay = SlimProtoConnectionManager.reconnectDelay

    func putBack() {
        SlimProtoCoordinator.staleListingWindow = staleListingWindow
        SlimProtoCoordinator.identityWaitForPlay = identityWaitForPlay
        SlimProtoCoordinator.undecidedReprobeInterval = undecidedReprobeInterval
        SlimProtoCoordinator.pendingResumeLifetime = pendingResumeLifetime
        SlimProtoCoordinator.silentStreamChecks = silentStreamChecks
        SlimProtoCoordinator.forgottenRestartWait = forgottenRestartWait
        SlimProtoCoordinator.forgottenRestartMuteLimit = forgottenRestartMuteLimit
        SlimProtoCoordinator.queueLookupLimit = queueLookupLimit
        SlimProtoCoordinator.recentStreamWindow = recentStreamWindow
        SlimProtoCoordinator.resumedInPlaceWait = resumedInPlaceWait
        SlimProtoConnectionManager.reconnectDelay = reconnectDelay
    }
}

// MARK: - Local servers

/// Accepts SlimProto connections and keeps what each one sent.
/// (Not private: RecoveryOwnerGatingTests uses both servers too.)
final class SlimServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ResetEndsSessionTests.slim")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var received: [Data] = []

    init(port: Int = 0) throws {
        listener = try loopbackListener(port: port)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            self.lock.lock()
            let index = self.connections.count
            self.connections.append(connection)
            self.received.append(Data())
            self.lock.unlock()
            connection.start(queue: self.queue)
            self.read(connection, index: index)
        }
        try startAndWait(listener, on: queue)
    }

    var port: Int { Int(listener.port?.rawValue ?? 0) }

    var connectionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return connections.count
    }

    /// How often the newest connection sent the STAT event `code`.
    func statCount(_ code: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let data = received.last else { return 0 }
        var count = 0
        var rest = data[...]
        while let found = rest.range(of: Data("STAT".utf8)) {
            let event = rest[found.upperBound...].dropFirst(4).prefix(4)
            if event.elementsEqual(code.utf8) { count += 1 }
            rest = rest[found.upperBound...]
        }
        return count
    }

    /// The first 34 bytes a connection sent (a HELO up to its channel list), once they are in.
    func helo(ofConnection index: Int) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        guard index < received.count, received[index].count >= 34 else { return nil }
        return Array(received[index].prefix(34))
    }

    /// How often the newest connection sent `code` (a STAT's event).
    func count(of code: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard var rest = received.last else { return 0 }
        var found = 0
        while let range = rest.range(of: Data(code.utf8)) {
            found += 1
            rest = rest[range.upperBound...]
        }
        return found
    }

    /// To the newest connection.
    func send(_ data: Data, thenClose: Bool) {
        lock.lock()
        let connection = connections.last
        lock.unlock()
        connection?.send(content: data, completion: .contentProcessed { _ in
            if thenClose { connection?.cancel() }
        })
    }

    func stop() {
        dropConnections()
        listener.cancel()
    }

    /// Closes every connection; the listener goes on accepting.
    func dropConnections() {
        lock.lock()
        let all = connections
        lock.unlock()
        all.forEach { $0.cancel() }
    }

    private func read(_ connection: NWConnection, index: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data {
                self.lock.lock()
                self.received[index].append(data)
                self.lock.unlock()
            }
            if !isComplete && error == nil { self.read(connection, index: index) }
        }
    }
}

/// Answers JSON-RPC requests with an empty result, holds the ones it is
/// told to until released, and serves a few seconds of silence as a WAV.
final class WebServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ResetEndsSessionTests.web")
    private let lock = NSLock()
    private var bodies: [String] = []
    private var holdMarker: String?
    private var holdSkips = 0
    private var held: [NWConnection] = []
    private var heldBodies: [String] = []
    private var streams = 0
    private var all: [NWConnection] = []
    private var responder: ((String) -> (status: Int, json: String)?)?

    /// What a request that is not held is answered with (by its body); nil: the empty result.
    func respond(_ responder: @escaping (String) -> (status: Int, json: String)?) {
        lock.lock()
        self.responder = responder
        lock.unlock()
    }

    init() throws {
        listener = try loopbackListener()
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            self.lock.lock()
            self.all.append(connection)
            self.lock.unlock()
            connection.start(queue: self.queue)
            self.read(connection, soFar: Data())
        }
        try startAndWait(listener, on: queue)
    }

    var port: Int { Int(listener.port?.rawValue ?? 0) }

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return bodies.count
    }

    func requests(since mark: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(bodies.dropFirst(mark))
    }

    var heldCount: Int {
        lock.lock(); defer { lock.unlock() }
        return held.count
    }

    /// Requests whose body contains `marker` wait for `releaseHeld`;
    /// the first `afterFirst` of them are answered as usual.
    func holdRequests(containing marker: String, afterFirst: Int = 0) {
        lock.lock()
        holdMarker = marker
        holdSkips = afterFirst
        lock.unlock()
    }

    func releaseHeld(with body: String) {
        lock.lock()
        let waiting = held
        held = []
        heldBodies = []
        holdMarker = nil
        lock.unlock()
        waiting.forEach { answer($0, json: body) }
    }

    /// Held requests whose body contains `marker`.
    func heldCount(containing marker: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return heldBodies.filter { $0.contains(marker) }.count
    }

    /// Answers only the held requests whose body contains `marker`; the
    /// others, and requests still to come, stay held.
    func release(containing marker: String, with body: String) {
        lock.lock()
        let waiting = zip(held, heldBodies).filter { $0.1.contains(marker) }.map { $0.0 }
        let rest = zip(held, heldBodies).filter { !$0.1.contains(marker) }
        held = rest.map { $0.0 }
        heldBodies = rest.map { $0.1 }
        lock.unlock()
        waiting.forEach { answer($0, json: body) }
    }

    /// Closes the held requests whose body matches, without an answer.
    func closeHeld(where matches: (String) -> Bool) {
        lock.lock()
        let closing = zip(held, heldBodies).filter { matches($0.1) }.map { $0.0 }
        let rest = zip(held, heldBodies).filter { !matches($0.1) }
        held = rest.map { $0.0 }
        heldBodies = rest.map { $0.1 }
        lock.unlock()
        closing.forEach { $0.cancel() }
    }

    /// How often the audio stream was fetched.
    var streamRequests: Int {
        lock.lock(); defer { lock.unlock() }
        return streams
    }

    func stop() {
        lock.lock()
        let connections = all
        lock.unlock()
        connections.forEach { $0.cancel() }
        listener.cancel()
    }

    private func read(_ connection: NWConnection, soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            var buffer = soFar
            if let data = data { buffer.append(data) }
            if let request = Self.completeRequest(in: buffer) {
                self.handle(connection, head: request.head, body: request.body)
            } else if !isComplete && error == nil {
                self.read(connection, soFar: buffer)
            }
        }
    }

    private static func completeRequest(in data: Data) -> (head: String, body: String)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        var length = 0
        for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let body = data[end.upperBound...]
        guard body.count >= length else { return nil }
        return (head, String(decoding: body, as: UTF8.self))
    }

    private func handle(_ connection: NWConnection, head: String, body: String) {
        if head.hasPrefix("GET") && head.contains("stream.wav") {
            lock.lock()
            streams += 1
            lock.unlock()
            send(connection, contentType: "audio/wav", body: Self.silentWAV(seconds: head.contains("short") ? 4 : 20))
            return
        }
        lock.lock()
        bodies.append(body)
        var hold = holdMarker.map { body.contains($0) } ?? false
        if hold, holdSkips > 0 {
            holdSkips -= 1
            hold = false
        }
        if hold {
            held.append(connection)
            heldBodies.append(body)
        }
        let custom = hold ? nil : responder?(body)
        lock.unlock()
        if let custom = custom {
            send(connection, contentType: "application/json", body: Data(custom.json.utf8), status: custom.status)
        } else if !hold {
            answer(connection, json: #"{"result":{}}"#)
        }
    }

    private func answer(_ connection: NWConnection, json: String) {
        send(connection, contentType: "application/json", body: Data(json.utf8))
    }

    private func send(_ connection: NWConnection, contentType: String, body: Data, status: Int = 200) {
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Unauthorized")\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    static func silentWAV(seconds: Int, rate: UInt32 = 44_100) -> Data {
        let channels: UInt16 = 2, bits: UInt16 = 16
        let dataSize = UInt32(seconds) * rate * UInt32(channels) * UInt32(bits / 8)
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var wav = Data("RIFF".utf8) + le(36 + dataSize) + Data("WAVEfmt ".utf8)
        wav += le(UInt32(16)) + le(UInt16(1)) + le(channels) + le(rate)
        wav += le(rate * UInt32(channels) * UInt32(bits / 8)) + le(channels * (bits / 8)) + le(bits)
        wav += Data("data".utf8) + le(dataSize) + Data(count: Int(dataSize))
        return wav
    }
}

/// A TCP listener on 127.0.0.1 only, on a port the system picks.
/// (Not `NWListener(using: .tcp, on: .any)`: that one is an IPv6 listener,
/// and the system gives it a port another program may hold on IPv4. The
/// app's connection to 127.0.0.1 then reaches that program, not the test's
/// server: Tailscale's 49156 answered with a 401 and its 60640 did not
/// answer at all, bd 92bz.43.)
/// `port` 0: any free one.
func loopbackListener(port: Int = 0) throws -> NWListener {
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = port != 0   // the listener before it has just closed
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? .any)
    return try NWListener(using: parameters)
}

func startAndWait(_ listener: NWListener, on queue: DispatchQueue) throws {
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 5) == .success else {
        throw NSError(domain: "ResetEndsSessionTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "the local listener did not start"])
    }
}
