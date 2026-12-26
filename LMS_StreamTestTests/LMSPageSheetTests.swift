import SafariServices
import SwiftUI
import WebKit
import XCTest
@testable import LMS_StreamTest

/// Material opens LMS's own pages (Default skin settings) with window.open:
/// they come up in the Safari sheet, and Material stays where it is.
final class LMSPageSheetTests: XCTestCase {

    private let settings = SettingsManager.shared
    private var saved: (host: String, active: SettingsManager.ServerType)?
    private var window: UIWindow?

    override func setUp() {
        saved = (settings.serverHost, settings.currentActiveServer)
        settings.currentActiveServer = .primary
        settings.serverHost = "192.0.2.10"
    }

    override func tearDown() {
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window = nil
        if let saved {
            settings.serverHost = saved.host
            settings.currentActiveServer = saved.active
        }
    }

    func testAnLMSPageOpensInTheSheetAndMaterialStays() throws {
        let material = try XCTUnwrap(URL(string: "http://192.0.2.10:9000/material/"))
        let coordinator = WebView(url: material, topInset: 0, isLoading: .constant(false), loadError: .constant(nil),
                                  hasConnectionError: .constant(false), webViewReference: .constant(nil),
                                  onSettingsPressed: {}, onMaterialPlayerChanged: { _ in },
                                  onMaterialConnectionChanged: { _ in }).makeCoordinator()
        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.uiDelegate = coordinator

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let root = UIViewController()
        root.view.addSubview(webView)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window

        webView.loadHTMLString("<script>window.open('/Default/settings/index.html', '_blank')</script>", baseURL: material)
        let deadline = Date().addingTimeInterval(10)
        while root.presentedViewController == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(root.presentedViewController is SFSafariViewController, "the page did not open in the sheet")
        XCTAssertEqual(webView.url, material, "the page replaced Material")
    }
}
