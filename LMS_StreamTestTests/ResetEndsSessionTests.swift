import XCTest
import Foundation
import Network
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// bd 92bz.11: Reset All Settings ends the session. Nothing that was on its
/// way from the old server (a SlimProto command, a disconnect report, a
/// JSON-RPC reply) may act or save anything afterwards.
///
/// Uses a listener on 127.0.0.1. The shared SettingsManager's server
/// address is changed in memory only and put back.
final class ResetEndsSessionTests: XCTestCase {

    private let settings = SettingsManager.shared
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)?
    private var listener: NWListener!
    private let queue = DispatchQueue(label: "ResetEndsSessionTests.listener")
    private let accepted = DispatchSemaphore(value: 0)
    private var connection: NWConnection?
    private var port: Int { Int(listener.port?.rawValue ?? 0) }
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            self.connection = connection
            connection.start(queue: self.queue)
            self.accepted.signal()
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: queue)
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success, "the local listener did not start")
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        connection?.cancel()
        listener?.cancel()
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

    /// Lets blocks queued to main run (they only run while the run loop does).
    private func runMain(for seconds: TimeInterval, until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    // MARK: - SlimProto connection

    private final class Recorder: SlimProtoClientDelegate {
        var connects = 0
        var disconnects = 0
        var commands: [String] = []
        func slimProtoDidConnect() { connects += 1 }
        func slimProtoDidDisconnect(error: Error?) { disconnects += 1 }
        func slimProtoDidReceiveCommand(_ command: SlimProtoCommand) { commands.append(command.type) }
        func slimProtoShouldHeloReconnect() -> Bool { false }
    }

    private func frame(_ tag: String, payload: [UInt8]) -> Data {
        let length = UInt16(4 + payload.count)
        return Data([UInt8(length >> 8), UInt8(length & 0xff)]) + Data(tag.utf8) + Data(payload)
    }

    /// A `serv` (it would save a sync group) arrives and its hand-over to
    /// main is queued; then the peer closes. `abandon` ends the connection
    /// in between, as the reset does.
    private func lateCommandAndClose(abandon: Bool) throws -> Recorder {
        settings.serverSlimProtoPort = port
        let client = SlimProtoClient()
        let recorder = Recorder()
        client.delegate = recorder
        client.connect()
        runMain(for: 5) { recorder.connects == 1 }
        XCTAssertEqual(recorder.connects, 1, "precondition: connected to the local listener")
        XCTAssertEqual(accepted.wait(timeout: .now() + 5), .success)

        connection?.send(content: frame("serv", payload: [127, 0, 0, 1] + Array("1234567890".utf8)),
                         completion: .contentProcessed { _ in })
        Thread.sleep(forTimeInterval: 0.4)   // read on the socket queue; main has not run it yet
        if abandon { client.abandonConnection() }
        connection?.cancel()
        runMain(for: 0.8)
        return recorder
    }

    func testALateCommandAndDisconnectAreDeliveredNormally() throws {
        let recorder = try lateCommandAndClose(abandon: false)
        XCTAssertEqual(recorder.commands, ["serv"])
        XCTAssertEqual(recorder.disconnects, 1)
    }

    func testAnAbandonedConnectionDeliversNoCommandAndNoDisconnect() throws {
        let recorder = try lateCommandAndClose(abandon: true)
        XCTAssertEqual(recorder.commands, [], "a command received before the reset must not act after it")
        XCTAssertEqual(recorder.disconnects, 0, "no disconnect report: it would arm a reconnect and a recovery")
    }

    /// tvOS can reset while the first connect is still under way.
    func testAbandoningASocketThatIsStillConnecting() {
        listener.newConnectionHandler = { $0.cancel() }
        settings.serverHost = "192.0.2.1"   // documentation address: never answers
        settings.serverSlimProtoPort = 3483
        let client = SlimProtoClient()
        let recorder = Recorder()
        client.delegate = recorder
        client.connect()
        client.abandonConnection()
        runMain(for: 0.6)
        XCTAssertEqual(recorder.connects, 0)
        XCTAssertEqual(recorder.disconnects, 0)
        // The next connect starts a new attempt instead of keeping the old one.
        XCTAssertEqual(client.connect(), .started)
        client.abandonConnection()
    }

    // MARK: - Replies from the old server

    /// Answers one HTTP request with a JSON-RPC result once `release` is signalled.
    private func answerNextRequest(after release: DispatchSemaphore) {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                DispatchQueue.global().async {
                    release.wait()
                    let body = #"{"result":{"playlist_cur_index":7,"mode":"play"}}"#
                    let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
    }

    private func statusReply(from coordinator: SlimProtoCoordinator, endSessionFirst: Bool) -> [String: Any]? {
        let release = DispatchSemaphore(value: 0)
        answerNextRequest(after: release)
        var reply: [String: Any]?
        let done = DispatchSemaphore(value: 0)
        coordinator.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": ["", ["status", "-", 1]]]) {
            reply = $0
            done.signal()
        }
        Thread.sleep(forTimeInterval: 0.3)   // the request is at the server
        if endSessionFirst { coordinator.endSessionForReset() }
        release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 8), .success, "no completion")
        return reply
    }

    func testRepliesFromAnEndedSessionAreDroppedAndSaveNothing() throws {
        // The test host's own coordinator (creating a second one is not allowed).
        let coordinator = try XCTUnwrap(AudioManager.shared.slimClient,
                                        "the test host has no coordinator (not configured)")
        settings.serverWebPort = port
        let defaults = UserDefaults.standard
        let recoveryKeys = ["lyrplay_recovery_index", "lyrplay_recovery_position", "lyrplay_recovery_timestamp"]

        // An open session: the reply arrives and a server index is saved.
        coordinator.whileSessionOpen { }
        var open = false
        coordinator.whileSessionOpen { open = true }
        try XCTSkipUnless(open, "the test host's session was already ended by an earlier test")
        let normal = statusReply(from: coordinator, endSessionFirst: false)
        XCTAssertEqual((normal?["result"] as? [String: Any])?["playlist_cur_index"] as? Int, 7,
                       "precondition: a reply in the same session is delivered")

        // The reset: the reply to a request already at the server is reported as failed…
        let late = statusReply(from: coordinator, endSessionFirst: true)
        XCTAssertEqual(late?.isEmpty, true, "a reply from before the reset must not be delivered: \(String(describing: late))")

        // …and nothing can save a position until the next connect.
        recoveryKeys.forEach { defaults.removeObject(forKey: $0) }
        coordinator.setRecoveryIndexFromServer(7)
        var ran = false
        coordinator.whileSessionOpen { ran = true }
        XCTAssertFalse(ran)
        XCTAssertNil(defaults.object(forKey: "lyrplay_recovery_index"))
        XCTAssertFalse(coordinator.isConnected, "the connection is closed, not left to a later disconnect")
        XCTAssertEqual(coordinator.pendingRecoveryTrigger, .none)
    }
}
