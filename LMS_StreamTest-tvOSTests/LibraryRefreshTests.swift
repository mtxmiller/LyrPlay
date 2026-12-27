import XCTest
import SwiftUI
@testable import LMS_StreamTest_tvOS

/// One failed shelf refresh keeps the shelves on screen and is tried again,
/// but not for a screen that was left or a server that was changed.
/// Uses the local web server of ResetEndsSessionTests; the settings are
/// changed in memory only and put back.
final class LibraryRefreshTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private var saved: (host: String, webPort: Int, https: Bool, active: SettingsManager.ServerType, browse: Bool)?
    private var savedDefaults: [String: Any]?
    private var web: WebServer!
    private var window: UIWindow?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        saved = (settings.serverHost, settings.serverWebPort, settings.serverWebUseHTTPS, settings.currentActiveServer,
                 settings.showBrowseShelf)
        web = try WebServer()
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        window?.isHidden = true
        window = nil
        web?.stop()
        if let saved {
            settings.serverHost = saved.host
            settings.serverWebPort = saved.webPort
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
            settings.showBrowseShelf = saved.browse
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

    private func shelfRequests(since mark: Int = 0) -> Int {
        web.requests(since: mark).filter { $0.contains(#""home-extra","#) }.count
    }

    /// The plain Browse menu is a List; the shelves are a ScrollView.
    private func showsBrowseMenu(_ view: UIView) -> Bool {
        (view is UICollectionView || view is UITableView) || view.subviews.contains(where: showsBrowseMenu)
    }

    func testAFailedRefreshKeepsTheShelvesAndIsTriedAgain() throws {
        let failing = NSLock()   // held while the server refuses
        web.respond { body in
            if body.contains("serverstatus") { return (200, #"{"result":{"lastscan":"1700000000"}}"#) }
            guard body.contains(#""home-extra","#) else { return nil }
            guard failing.try() else { return (500, "") }
            failing.unlock()
            return (200, #"{"result":{"material_home":1}}"#)
        }
        settings.showBrowseShelf = true   // so an empty library still shows the shelves screen
        let window = try showLibrary()
        let token = settings.serverToken
        XCTAssertTrue(runMain(upTo: 5) { self.settings.lastShelfFetchDate[token] != nil }, "precondition: the shelves were loaded")

        failing.lock()
        let mark = web.requestCount
        settings.enabledLibraryShelves.formSymmetricDifference([LibraryShelf.favorites.rawValue])   // refetches
        // The request and its one immediate repeat, then the next try.
        XCTAssertTrue(runMain(upTo: 10) { self.shelfRequests(since: mark) >= 3 }, "a failed refresh was not tried again")
        XCTAssertFalse(showsBrowseMenu(window), "the shelves were replaced by the plain Browse menu")

        failing.unlock()
        XCTAssertTrue(runMain(upTo: 10) { self.settings.lastShelfFetchDate[token] != nil }, "the shelves never came back")
    }

    private func showLibrary() throws -> UIWindow {
        let coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        let library = LibraryView(coordinator: coordinator, nowPlaying: AudioManager.shared.getNowPlayingManager(),
                                  settings: settings, retryDelay: 250_000_000, repeatDelay: 1_000_000_000)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { library })
        window.isHidden = false
        self.window = window
        return window
    }

    private func assertNoRepeat(after change: (UIWindow) -> Void, file: StaticString = #filePath, line: UInt = #line) throws {
        web.respond { $0.contains(#""home-extra","#) ? (500, "") : nil }
        let window = try showLibrary()
        XCTAssertTrue(runMain(upTo: 5) { self.shelfRequests() == 1 }, "precondition: the shelves were asked for", file: file, line: line)
        runMain(upTo: 0.5) { false }   // the failure has arrived; its repeat waits 1 s
        change(window)
        runMain(upTo: 2) { false }
        XCTAssertEqual(shelfRequests(), 1, "the shelves were asked for again", file: file, line: line)
    }

    /// What the app ships with: the tests above and below use shorter ones.
    func testTheAppsOwnWaits() {
        let coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        let library = LibraryView(coordinator: coordinator, nowPlaying: AudioManager.shared.getNowPlayingManager(), settings: settings)
        XCTAssertEqual(library.retryDelay, 30_000_000_000)
        XCTAssertEqual(library.repeatDelay, 2_000_000_000)
    }

    func testAFailedRefreshIsNotRepeatedOnceTheScreenIsLeft() throws {
        try assertNoRepeat { $0.rootViewController = UIViewController() }
    }

    func testAFailedRefreshIsNotRepeatedForAnotherServer() throws {
        try assertNoRepeat { _ in self.settings.serverHost = "localhost" }
    }
}
