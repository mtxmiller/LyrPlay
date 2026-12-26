import XCTest
import SwiftUI
import Network
@testable import LMS_StreamTest_tvOS

/// The connecting screen gives way to the tabs when the server sends its
/// first frame on the new connection, not at the next tick of the 1 s poll.
/// A server that never sends one is left to the poll.
///
/// No wall-clock thresholds: each test runs with one of the two paths
/// switched off (the poll set to an hour, or the server silent).
///
/// Uses a listener on 127.0.0.1. The shared SettingsManager's server address
/// is changed in memory only and put back.
final class ConnectScreenTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var saved: (host: String, slimPort: Int, webPort: Int, https: Bool, active: SettingsManager.ServerType)?
    private var savedDefaults: [String: Any]?
    private var listener: NWListener!
    private var connections: [NWConnection] = []   // touched on main only
    private var serverAnswers = true
    private var window: UIWindow?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverSlimProtoPort, settings.serverWebPort,
                 settings.serverWebUseHTTPS, settings.currentActiveServer)
        listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            self?.connections.append(connection)
            guard self?.serverAnswers == true else { return }
            let vers = Data([0, 9]) + Data("vers9.0.0".utf8)   // 2-byte length, tag, payload
            connection.send(content: vers, completion: .contentProcessed { _ in })
        }
        listener.start(queue: .main)
        wait(for: [ready], timeout: 5)
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverSlimProtoPort = Int(listener.port?.rawValue ?? 0)
        settings.serverWebPort = 1   // nothing listens: requests fail at once
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        window?.isHidden = true
        window = nil
        AudioManager.shared.slimClient?.endSessionForReset()
        connections.forEach { $0.cancel() }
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

    @discardableResult
    private func runMain(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }

    private func showsTabs(_ controller: UIViewController) -> Bool {
        controller is UITabBarController || controller.children.contains(where: showsTabs)
    }

    /// Shows ContentView and waits until the socket has connected.
    private func showContentView(pollInterval: TimeInterval) throws -> UIViewController {
        var connected = false
        let observer = NotificationCenter.default.addObserver(forName: .slimProtoDidConnect, object: nil, queue: nil) { _ in
            connected = true
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let host = UIHostingController(rootView: ContentView(pollInterval: pollInterval))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        self.window = window

        XCTAssertTrue(runMain(upTo: 5) { connected }, "precondition: connected to the local listener")
        return host
    }

    /// The poll is off (an hour), so only the server's first frame can show the tabs.
    func testTheTabsAppearWhenTheServerAnswersWithoutThePoll() throws {
        var onMain = false
        var liveWhenReported = false
        let observer = NotificationCenter.default.addObserver(forName: .slimProtoSessionEstablished, object: nil, queue: nil) { _ in
            onMain = Thread.isMainThread
            liveWhenReported = AudioManager.shared.slimClient?.connectionIsLive ?? false
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let host = try showContentView(pollInterval: 3600)
        XCTAssertTrue(runMain(upTo: 5) { showsTabs(host) }, "the tabs never appeared without the poll")
        XCTAssertTrue(onMain, "the view changes its state from this notification")
        XCTAssertTrue(liveWhenReported, "the connection must count as live by the time the first frame is reported")
    }

    /// Silent server, poll off: nothing may show the tabs (no retry loop, no connect-only switch).
    func testASilentServerDoesNotShowTheTabsWithoutThePoll() throws {
        serverAnswers = false
        let host = try showContentView(pollInterval: 3600)
        XCTAssertFalse(runMain(upTo: 1.5) { showsTabs(host) }, "the tabs came without a server frame and without the poll")
    }

    /// Silent server, fast poll: the poll is still the fallback.
    func testASilentServerIsLeftToThePoll() throws {
        serverAnswers = false
        let host = try showContentView(pollInterval: 0.05)
        XCTAssertTrue(runMain(upTo: 5) { showsTabs(host) }, "the poll no longer shows the tabs")
    }
}
