import XCTest
import SwiftUI
@testable import LMS_StreamTest

/// The phone screen opens while the coordinator is already connected (CarPlay
/// started the app): the connection stays. Finishing setup makes a new one.
///
/// Uses listeners on 127.0.0.1. The shared SettingsManager is changed and put back.
final class OpenAfterCarPlayTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var savedDefaults: [String: Any]?
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType, configured: Bool)?
    private var slim: SlimServer!
    private var window: UIWindow?

    override func setUpWithError() throws {
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer, settings.isConfigured)
        slim = try SlimServer()
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = slim.port
        settings.serverWebPort = 1   // nothing listens: requests fail at once
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        window?.isHidden = true
        window = nil
        AudioManager.shared.slimClient?.endSessionForReset()
        slim?.stop()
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
        runMain(upTo: 2) { false }   // a restart by the host's own screen is over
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
        let coordinator = connectedCoordinator()
        coordinator.endSessionForReset()   // unlike disconnect(), no reconnect follows
        runMain(upTo: 3) { false }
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
}
