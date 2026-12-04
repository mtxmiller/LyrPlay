// File: MaterialLayoutUITests.swift
// Records how Material sits in the app through the events that have broken it
// before (cold launch, rotation, background/foreground, web content process
// end, relaunch in landscape), so a change to the Material integration can be
// compared with a baseline (bd hpqx). The app's debug LayoutProbe does the
// measuring; this test drives the device and saves one record and one
// screenshot per step.
//
// Run through scripts/smoke/layout.sh, which seeds the server settings (the
// app must point at the TEST server before it launches) and passes:
//   LYRPLAY_LAYOUT_OUT      directory for results.json, probe.jsonl and screenshots
//   LYRPLAY_SEEDED_SERVER   "host:webPort/slimPort" the app was seeded with
import XCTest

final class MaterialLayoutUITests: XCTestCase {

    private var outDir: String { env("LYRPLAY_LAYOUT_OUT") ?? "" }
    private var probeFile: String { outDir + "/probe.jsonl" }
    private let playerID = "02:" + (0..<5).map { _ in String(format: "%02x", Int.random(in: 0...255)) }.joined(separator: ":")
    private var results: [String: Any] = [:]
    private var order: [String] = []
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = true
        try XCTSkipIf(env("LYRPLAY_LAYOUT_OUT") == nil || env("LYRPLAY_SEEDED_SERVER") == nil,
                      "run through scripts/smoke/layout.sh")
        try? FileManager.default.removeItem(atPath: probeFile)
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDownWithError() throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
        forgetPlayer()
        guard !outDir.isEmpty else { return }
        results["_order"] = order
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: outDir + "/results.json"))
        }
    }

    func testMaterialLayoutThroughLifecycle() throws {
        launch()
        guard let first = waitForMaterial() else { return XCTFail("Material did not load") }
        // The test server only: a wrong port would put a test player on production.
        guard (first["server"] as? String) == env("LYRPLAY_SEEDED_SERVER") else {
            app.terminate()
            return XCTFail("app is on \(first["server"] ?? "?"), expected \(env("LYRPLAY_SEEDED_SERVER") ?? "?")")
        }
        record("01-cold-portrait")

        rotate(.landscapeLeft)
        record("02-landscape")
        // A run where the app did not turn measures nothing: stop it here.
        let turned = (results["02-landscape"] as? [String: Any])?["bounds"] as? [Int] ?? []
        let upright = (results["01-cold-portrait"] as? [String: Any])?["bounds"] as? [Int] ?? []
        guard turned != upright else { return XCTFail("the app did not rotate with the device") }
        rotate(.portrait)
        record("03-portrait-again")

        background(seconds: 3)
        record("04-foreground-short")
        background(seconds: 20)
        record("05-foreground-long")

        rotate(.landscapeLeft)
        background(seconds: 3)
        record("06-landscape-foreground")

        // The page reloads with the URL it was first loaded with (portrait inset).
        notify("killweb")
        Thread.sleep(forTimeInterval: 4)
        _ = waitForMaterial()
        record("07-landscape-after-process-end")
        rotate(.portrait)
        record("08-portrait-after-process-end")

        // Launched in landscape, then turned: the inset the page loaded with changes.
        app.terminate()
        XCUIDevice.shared.orientation = .landscapeLeft
        launch()
        _ = waitForMaterial()
        record("09-cold-landscape")
        rotate(.portrait)
        record("10-cold-landscape-to-portrait")

        // A fresh load (Retry, server switch) while the inset is not 0, then turned.
        freshLoad()
        record("10a-fresh-load-portrait")
        rotate(.landscapeLeft)
        background(seconds: 3)
        freshLoad()
        record("10b-fresh-load-landscape")
        rotate(.portrait)
        record("10c-fresh-load-landscape-to-portrait")

        // Material's menu row opens the app's Settings.
        let menu = app.webViews.buttons["Main Menu"].firstMatch
        if menu.waitForExistence(timeout: 5) {
            menu.tap()
            let row = app.webViews.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "LyrPlay Settings")).firstMatch
            let found = row.waitForExistence(timeout: 5)
            record("11-menu-open", extra: ["settingsRowFound": found])
            if found {
                row.tap()
                Thread.sleep(forTimeInterval: 2)
                record("12-settings-open", settle: false)
            }
        } else {
            record("11-menu-open", extra: ["menuButtonFound": false])
        }
    }

    // MARK: - Steps

    private func launch() {
        app.launchArguments = ["-PlayerMACAddress", playerID, "-LayoutProbeFile", probeFile]
        app.launch()
    }

    private func freshLoad() {
        notify("reload")
        Thread.sleep(forTimeInterval: 4)
        _ = waitForMaterial()
    }

    private func rotate(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        Thread.sleep(forTimeInterval: 2)
    }

    private func background(seconds: TimeInterval) {
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: seconds)
        app.activate()
        Thread.sleep(forTimeInterval: 2)
    }

    /// Probes until Material's toolbar is there and the loading screen is gone.
    private func waitForMaterial(timeout: TimeInterval = 60) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let probe = probe(), (probe["loading"] as? Bool) == false,
               let page = probe["page"] as? [String: Any], page["toolbar"] is [Any] {
                return probe
            }
            Thread.sleep(forTimeInterval: 1)
        }
        return nil
    }

    /// Saves the settled probe and a screenshot under `label`, and checks what must always hold.
    private func record(_ label: String, settle: Bool = true, extra: [String: Any] = [:]) {
        var last = probe()
        if settle {
            let deadline = Date().addingTimeInterval(12)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 1)
                let next = probe()
                if let a = last, let b = next, same(a, b) { last = b; break }
                last = next
            }
        }
        var entry = last ?? ["probe": "none"]
        entry["seq"] = nil
        for (key, value) in extra { entry[key] = value }
        results[label] = entry
        order.append(label)
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: outDir + "/\(label).png"))

        guard let page = entry["page"] as? [String: Any], let expected = entry["expectedTopPad"] as? Int else { return }
        XCTAssertEqual(page["topPadCss"] as? String, "\(expected)px", "\(label): --top-pad")
        if let inner = page["inner"] as? [Int], let bounds = entry["bounds"] as? [Int], inner.count == 2, bounds.count == 2 {
            XCTAssertLessThanOrEqual(abs(inner[1] - bounds[1]), 2, "\(label): page height \(inner[1]) vs web view \(bounds[1])")
            XCTAssertLessThanOrEqual(abs(inner[0] - bounds[0]), 2, "\(label): page width \(inner[0]) vs web view \(bounds[0])")
        }
        if let top = page["firstButtonTop"] as? Int {
            XCTAssertGreaterThanOrEqual(top, expected, "\(label): a toolbar button is under the status bar")
        }
        XCTAssertEqual(entry["loading"] as? Bool, false, "\(label): loading screen is up")
        XCTAssertEqual(entry["cantConnect"] as? Bool, false, "\(label): can't-connect screen is up")
    }

    private func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        var a = a, b = b
        a["seq"] = nil
        b["seq"] = nil
        return NSDictionary(dictionary: a).isEqual(to: b)
    }

    // MARK: - Probe plumbing

    private func notify(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.lmsstream.debug.layout.\(name)" as CFString),
                                             nil, nil, true)
    }

    private func probeLines() -> [String] {
        let text = (try? String(contentsOfFile: probeFile, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    /// Asks the app for one probe and returns it (nil when the app did not answer in 5 s).
    private func probe() -> [String: Any]? {
        let before = probeLines().count
        notify("probe")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let lines = probeLines()
            if lines.count > before, let data = lines.last?.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return json
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    private func env(_ key: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { return nil }
        return value
    }

    private func forgetPlayer() {
        guard let server = env("LYRPLAY_SEEDED_SERVER")?.components(separatedBy: "/").first,
              let url = URL(string: "http://\(server)/jsonrpc.js") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "id": 1, "method": "slim.request", "params": [playerID, ["client", "forget"]]
        ])
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 6)
    }
}
