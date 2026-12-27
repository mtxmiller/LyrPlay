import XCTest
import SwiftUI
@testable import LMS_StreamTest

/// The phone screen opens while the coordinator is already connected (CarPlay
/// started the app): the connection stays. Finishing setup makes a new one.
/// Also with the phone screen open: a change between primary and backup.
///
/// Uses listeners on 127.0.0.1. The shared SettingsManager is changed and put back.
final class OpenAfterCarPlayTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType, configured: Bool)?
    private var savedBackup: (host: String, slimPort: Int, webPort: Int, on: Bool, failover: Bool)?
    private let waits = AppWaits()
    private var slim: SlimServer!
    private var backup: SlimServer?
    private var window: UIWindow?

    override func setUpWithError() throws {
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer, settings.isConfigured)
        savedBackup = (settings.backupServerHost, settings.backupServerSlimProtoPort, settings.backupServerWebPort,
                       settings.isBackupServerEnabled, settings.automaticFailoverEnabled)
        slim = try SlimServer()
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = slim.port
        settings.serverWebPort = 1   // nothing listens: requests fail at once
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        waits.putBack()
        window?.isHidden = true
        window = nil
        AudioManager.shared.slimClient?.endSessionForReset()
        slim?.stop()
        backup?.stop()
        if let savedBackup {
            settings.backupServerHost = savedBackup.host
            settings.backupServerSlimProtoPort = savedBackup.slimPort
            settings.backupServerWebPort = savedBackup.webPort
            settings.isBackupServerEnabled = savedBackup.on
            settings.automaticFailoverEnabled = savedBackup.failover
        }
        if let saved {
            settings.serverHost = saved.host
            settings.serverSlimProtoPort = saved.slimPort
            settings.serverWebPort = saved.webPort
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
            settings.isConfigured = saved.configured
        }
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
    }

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func connectedCoordinator() -> SlimProtoCoordinator {
        settings.isConfigured = true   // the host's own screen may connect here
        let coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(coordinator)
        if !coordinator.isConnected { coordinator.connect() }
        XCTAssertTrue(runMain(upTo: 5) { coordinator.isConnected }, "precondition: connected")
        // A restart by the host's own screen (it takes 0.5 s) is over.
        var steady = (connections: slim.connectionCount, since: Date())
        XCTAssertTrue(runMain(upTo: 10) {
            if !coordinator.isConnected || self.slim.connectionCount != steady.connections { steady = (self.slim.connectionCount, Date()) }
            return Date().timeIntervalSince(steady.since) > 1.2
        }, "precondition: one connection that stays")
        return coordinator
    }

    private func openThePhoneScreen() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ContentView())
        window.makeKeyAndVisible()
        self.window = window
    }

    func testOpeningThePhoneScreenKeepsTheConnectionAndFinishingSetupReplacesIt() throws {
        let coordinator = connectedCoordinator()
        let before = slim.connectionCount
        try openThePhoneScreen()
        XCTAssertFalse(runMain(upTo: 2) { self.slim.connectionCount != before || !coordinator.isConnected },
                       "opening the phone screen restarted the connection")

        settings.isConfigured = false
        runMain(upTo: 0.5) { false }
        settings.isConfigured = true
        XCTAssertTrue(runMain(upTo: 5) { self.slim.connectionCount > before }, "finishing setup did not reconnect")
    }

    func testOpeningThePhoneScreenConnectsWhenNothingIsConnected() throws {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        let coordinator = connectedCoordinator()
        coordinator.endSessionForReset()   // unlike disconnect(), no reconnect follows
        runMain(upTo: 1.5) { false }
        XCTAssertFalse(coordinator.isConnected, "precondition: nothing else connects")
        let before = slim.connectionCount
        try openThePhoneScreen()
        XCTAssertTrue(runMain(upTo: 5) { self.slim.connectionCount > before && coordinator.isConnected })
    }

    /// The web interface answers 502 for a few seconds; the player connection stays up.
    func testAShortWebFailureEndsByItselfWithoutOpeningSettings() throws {
        let web = try WebServer()
        defer { web.stop() }
        web.respond { $0.isEmpty ? (502, "") : nil }   // the page; JSON-RPC requests have a body
        settings.serverWebPort = web.port
        let coordinator = connectedCoordinator()
        let alive = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            self.slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        }
        defer { alive.invalidate() }
        alive.fire()
        XCTAssertTrue(runMain(upTo: 5) { coordinator.connectionIsLive }, "precondition: the connection is live")
        let start = web.requestCount
        try openThePhoneScreen()
        XCTAssertTrue(runMain(upTo: 5) { web.requests(since: start).contains("") }, "precondition: the page is asked for")
        runMain(upTo: 5) { false }
        web.respond { _ in nil }
        let recovered = web.requestCount
        var settingsOpened = false
        XCTAssertTrue(runMain(upTo: 15) {
            settingsOpened = settingsOpened || self.window?.rootViewController?.presentedViewController != nil
            return web.requests(since: recovered).contains("")
        }, "Material was not loaded again")
        XCTAssertFalse(settingsOpened, "Settings opened by itself")
    }

    /// A song whose stream was lost is asked for again (`status`, then
    /// `time +0`). The phone screen opens between the two.
    func testOpeningThePhoneScreenKeepsAStreamReRequest() throws {
        let web = try WebServer()
        defer { web.stop() }
        settings.serverWebPort = web.port
        let coordinator = connectedCoordinator()
        defer { coordinator.didStopStream() }
        slim.send(Data([0, 9]) + Data("vers9.0.0".utf8), thenClose: false)
        XCTAssertTrue(runMain(upTo: 5) { coordinator.connectionIsLive }, "precondition: the connection is live")
        coordinator.didStartDirectStream(url: "http://127.0.0.1:\(web.port)/stream.wav", format: "WAV", startTime: 0,
                                         replayGain: 1, autostart: UInt8(ascii: "1"))
        XCTAssertTrue(runMain(upTo: 10) { AudioManager.shared.getPlayerState() == "Playing" }, "precondition: the song plays")

        let check = #""tags:"]"#   // only the re-request's status has no tags
        web.holdRequests(containing: check)
        coordinator.rerequestStreamLostToSupersededOpen()
        XCTAssertTrue(runMain(upTo: 1) { web.heldCount(containing: check) == 1 }, "precondition: LMS is asked")
        let mark = web.requestCount
        try openThePhoneScreen()
        runMain(upTo: 0.5) { false }
        web.release(containing: check, with: #"{"result":{"player_connected":1,"mode":"play","waitingToPlay":1,"time":0}}"#)
        XCTAssertTrue(runMain(upTo: 3) { web.requests(since: mark).contains { $0.contains(#"["time","+0"]"#) } },
                      "opening the phone screen cancelled the re-request")
    }

    // MARK: - Primary and backup, with the phone screen open

    private func useBackup(automaticFailover: Bool) throws -> SlimServer {
        let backup = try SlimServer()
        self.backup = backup
        settings.backupServerHost = "127.0.0.1"
        settings.backupServerSlimProtoPort = backup.port
        settings.backupServerWebPort = 2   // nothing listens
        settings.isBackupServerEnabled = true
        settings.automaticFailoverEnabled = automaticFailover
        return backup
    }

    func testAnAutomaticFailoverAndTheReturnKeepTheirFirstConnection() throws {
        SlimProtoConnectionManager.reconnectDelay = 0.3
        let backup = try useBackup(automaticFailover: true)
        let coordinator = connectedCoordinator()
        try openThePhoneScreen()

        slim.stop()
        XCTAssertTrue(runMain(upTo: 20) { backup.connectionCount > 0 && coordinator.isConnected }, "no failover")
        XCTAssertFalse(runMain(upTo: 3) { backup.connectionCount != 1 || !coordinator.isConnected },
                       "the connection the failover made was dropped")
        XCTAssertEqual(Int(coordinator.lastKnownPort), backup.port, "closing Settings would reconnect")

        let primary = try SlimServer()
        slim = primary
        settings.serverSlimProtoPort = primary.port
        backup.stop()
        XCTAssertTrue(runMain(upTo: 20) { primary.connectionCount > 0 && coordinator.isConnected }, "no return")
        XCTAssertFalse(runMain(upTo: 3) { primary.connectionCount != 1 || !coordinator.isConnected },
                       "the connection the return made was dropped")
        XCTAssertEqual(Int(coordinator.lastKnownPort), primary.port)
    }

    func testTheUsersSwitchReconnectsOnceToTheServerChosen() throws {
        let backup = try useBackup(automaticFailover: false)
        let coordinator = connectedCoordinator()
        try openThePhoneScreen()
        let before = slim.connectionCount

        coordinator.switchToOtherServer()
        XCTAssertEqual(Int(coordinator.lastKnownPort), backup.port)
        XCTAssertTrue(runMain(upTo: 5) { backup.connectionCount > 0 && coordinator.isConnected })
        runMain(upTo: 3) { false }
        XCTAssertTrue(coordinator.isConnected)
        XCTAssertEqual(backup.connectionCount, 1)
        XCTAssertEqual(slim.connectionCount, before, "it also reconnected to the server it left")

        // There and back before the first switch has connected.
        coordinator.switchToOtherServer()
        runMain(upTo: 0.2) { false }
        coordinator.switchToOtherServer()
        XCTAssertTrue(runMain(upTo: 5) { backup.connectionCount > 1 && coordinator.isConnected })
        runMain(upTo: 3) { false }
        XCTAssertTrue(coordinator.isConnected)
        XCTAssertEqual(backup.connectionCount, 2)
        XCTAssertEqual(slim.connectionCount, before, "it connected to the server switched away from")
    }
}
