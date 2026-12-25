import XCTest
import SwiftUI
import Network
@testable import LMS_StreamTest_tvOS

/// The connecting screen gives way to the tabs when the server has answered
/// on the new connection, not at the next tick of the 1 s poll. A server that
/// never answers is left to the poll.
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

    /// Shows ContentView and returns how long after the connect was reported the tabs came.
    private func timeFromConnectToTabs() throws -> TimeInterval {
        var reportedAt: Date?
        var onMain = false
        var connectedWhenReported = false
        let observer = NotificationCenter.default.addObserver(forName: .slimProtoDidConnect, object: nil, queue: nil) { _ in
            reportedAt = Date()
            onMain = Thread.isMainThread
            connectedWhenReported = AudioManager.shared.slimClient?.isConnected ?? false
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let host = UIHostingController(rootView: ContentView())
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        self.window = window

        XCTAssertTrue(runMain(upTo: 5) { reportedAt != nil }, "precondition: connected to the local listener")
        XCTAssertTrue(onMain, "the view changes its state from this notification")
        XCTAssertTrue(connectedWhenReported, "isConnected must be true by the time the connect is reported")
        XCTAssertTrue(runMain(upTo: 5) { showsTabs(host) }, "the tabs never appeared")
        return Date().timeIntervalSince(try XCTUnwrap(reportedAt))
    }

    func testTheTabsAppearWhenTheServerAnswers() throws {
        XCTAssertLessThan(try timeFromConnectToTabs(), 0.6, "waited for the poll (about 1 s)")
    }

    func testAServerThatNeverAnswersIsLeftToThePoll() throws {
        serverAnswers = false
        XCTAssertGreaterThan(try timeFromConnectToTabs(), 0.6)
    }
}
