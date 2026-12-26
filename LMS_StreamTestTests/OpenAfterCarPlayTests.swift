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

    func testOpeningThePhoneScreenKeepsTheConnectionAndFinishingSetupReplacesIt() throws {
        settings.isConfigured = true   // the host's own screen may connect here
        let coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        AudioManager.shared.setSlimClient(coordinator)
        if !coordinator.isConnected { coordinator.connect() }
        XCTAssertTrue(runMain(upTo: 5) { coordinator.isConnected }, "precondition: connected")
        runMain(upTo: 2) { false }   // a restart by the host's own screen is over
        let before = slim.connectionCount

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ContentView())
        window.makeKeyAndVisible()
        self.window = window
        XCTAssertFalse(runMain(upTo: 2) { self.slim.connectionCount != before || !coordinator.isConnected },
                       "opening the phone screen restarted the connection")

        settings.isConfigured = false
        runMain(upTo: 0.5) { false }
        settings.isConfigured = true
        XCTAssertTrue(runMain(upTo: 5) { self.slim.connectionCount > before }, "finishing setup did not reconnect")
    }
}
