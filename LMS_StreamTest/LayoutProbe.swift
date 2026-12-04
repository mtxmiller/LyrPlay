// File: LayoutProbe.swift
// Debug-only test hook: measures how Material sits in the WKWebView, so a
// change to LyrPlay's Material integration can be compared with a baseline
// (bd hpqx). Used by LMS_StreamTestUITests/MaterialLayoutUITests.
//
//   launch argument  -LayoutProbeFile <path>   one JSON line is appended per probe
//   Darwin notification com.lmsstream.debug.layout.probe     take a probe
//   Darwin notification com.lmsstream.debug.layout.killweb   end the web content process
//   Darwin notification com.lmsstream.debug.layout.reload    load Material again (as Retry does)
//
// ContentView calls tick() once a second; requests are served there, on main.
#if DEBUG
import Foundation
import WebKit
import os.log

enum LayoutProbe {
    private static let logger = OSLog(subsystem: "com.lmsstream", category: "LayoutProbe")
    private static let outputPath = UserDefaults.standard.string(forKey: "LayoutProbeFile")
    private static var registered = false
    private static var probeRequested = false
    private static var killRequested = false
    private static var reloadRequested = false
    private static var sequence = 0

    /// What the page reports. Rects are [left, top, right, bottom] in CSS px.
    private static let script = """
    (function() {
        var rect = function(e) {
            if (!e) return null;
            var b = e.getBoundingClientRect();
            if (b.width === 0 && b.height === 0) return null;
            return [Math.round(b.left), Math.round(b.top), Math.round(b.right), Math.round(b.bottom)];
        };
        var q = function(s) { return document.querySelector(s); };
        var root = getComputedStyle(document.documentElement);
        var out = {
            url: location.search.replace(/player=[^&]*/, 'player=…'),
            topPadCss: root.getPropertyValue('--top-pad').trim(),
            vhCss: root.getPropertyValue('--vh').trim(),
            inner: [window.innerWidth, window.innerHeight],
            visual: window.visualViewport ? Math.round(window.visualViewport.height) : -1,
            client: [document.documentElement.clientWidth, document.documentElement.clientHeight],
            bodyScroll: [document.body.scrollWidth, document.body.scrollHeight],
            qpTopPad: (typeof queryParams !== 'undefined') ? queryParams.topPad : null,
            desktop: (typeof store !== 'undefined' && store.state) ? !!store.state.desktopLayout : null,
            page: (typeof store !== 'undefined' && store.state) ? store.state.page : null,
            settingsTitle: (typeof TB_APP_SETTINGS !== 'undefined') ? (TB_APP_SETTINGS.stitle || null) : null,
            techReplacer: !!window.lyrplayTechReplacer,
            openHooked: String(window.open).indexOf('[native code]') < 0,
            toolbar: rect(q('.lms-toolbar')),
            toolbarRow: rect(q('.lms-toolbar > .v-toolbar__content')),
            subToolbar: rect(q('.subtoolbar')),
            bottomNav: rect(q('.lms-bottom-nav')),
            npBar: rect(q('.np-bar')),
            volSlider: rect(q('.lms-toolbar .vol-full-slider'))
        };
        var tb = q('.lms-toolbar');
        if (tb) {
            var t = tb.getBoundingClientRect();
            // The first control must sit below the status bar; nothing may hang below the toolbar.
            var firstTop = null, overhang = 0;
            var all = tb.querySelectorAll('*');
            for (var i = 0; i < all.length; i++) {
                var b = all[i].getBoundingClientRect();
                if (b.width === 0 || b.height === 0) continue;
                if (b.bottom - t.bottom > overhang) overhang = b.bottom - t.bottom;
                if (all[i].matches('.v-btn') && (firstTop === null || b.top < firstTop)) firstTop = b.top;
            }
            out.firstButtonTop = firstTop === null ? null : Math.round(firstTop);
            out.toolbarOverhang = Math.round(overhang);
            // Points below the toolbar where a tap would land on the toolbar (Material #1321).
            var dead = 0;
            for (var y = Math.ceil(t.bottom) + 1; y < t.bottom + 70; y += 3) {
                for (var x = 8; x < window.innerWidth; x += 16) {
                    var hit = document.elementFromPoint(x, y);
                    if (hit && tb.contains(hit)) dead++;
                }
            }
            out.deadPointsBelowToolbar = dead;
        }
        return JSON.stringify(out);
    })();
    """

    /// Called once a second from ContentView. `native` is read only when a probe was asked for.
    static func tick(webView: WKWebView?, reload: () -> Void, native: () -> [String: Any]) {
        register()
        if reloadRequested {
            reloadRequested = false
            os_log(.default, log: logger, "🧪 Loading Material again")
            reload()
        }
        if killRequested {
            killRequested = false
            os_log(.default, log: logger, "🧪 Ending the web content process")
            let kill = Selector(("_killWebContentProcess"))
            if let webView, webView.responds(to: kill) { webView.perform(kill) }
        }
        guard probeRequested else { return }
        probeRequested = false
        sequence += 1
        var record = native()
        record["seq"] = sequence
        if let webView {
            record["bounds"] = [Int(webView.bounds.width), Int(webView.bounds.height)]
            record["windowTop"] = Int(webView.window?.safeAreaInsets.top ?? -1)
            webView.evaluateJavaScript(script) { result, error in
                if let text = result as? String, let data = text.data(using: .utf8),
                   let page = try? JSONSerialization.jsonObject(with: data) {
                    record["page"] = page
                } else {
                    record["pageError"] = error?.localizedDescription ?? "no result"
                }
                write(record)
            }
        } else {
            record["webView"] = false
            write(record)
        }
    }

    private static func write(_ record: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        os_log(.default, log: logger, "🧪 %{public}s", line)
        guard let outputPath else { return }
        let url = URL(fileURLWithPath: outputPath)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write((line + "\n").data(using: .utf8)!)
            try? handle.close()
        } else {
            try? (line + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static func register() {
        guard !registered else { return }
        registered = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in ["probe", "killweb", "reload"] {
            CFNotificationCenterAddObserver(center, nil, { _, _, cfName, _, _ in
                let command = (cfName?.rawValue as String?)?.components(separatedBy: ".").last
                DispatchQueue.main.async {
                    if command == "probe" { LayoutProbe.probeRequested = true }
                    if command == "killweb" { LayoutProbe.killRequested = true }
                    if command == "reload" { LayoutProbe.reloadRequested = true }
                }
            }, "com.lmsstream.debug.layout.\(name)" as CFString, nil, .deliverImmediately)
        }
    }
}
#endif
