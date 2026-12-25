// File: MaterialFirstRender.swift
// When the "Loading Material Interface" screen may give way to the web view
// (bd 92bz.35). It used to go as soon as the page committed (first bytes of
// HTML). Material draws nothing then: its whole interface sits in
// <div id="app" v-cloak>, hidden by `[v-cloak]{display:none}` until Vue has
// mounted, which needs the 1 MB material.min.js fetched, parsed and run. Until
// then the user looked at the web view's plain gray background, for seconds
// when the web view was cold (phone opened after a CarPlay-only start).

import Foundation

enum MaterialFirstRender {
    /// What the page looks like right now (the result of `probeScript`).
    enum PageState: String, Equatable {
        /// Material's root is in the page and still cloaked: nothing is drawn.
        case cloaked
        /// The root has lost `v-cloak`: Vue mounted, the interface is drawn.
        case rendered
        /// The page is still being parsed and has no root yet: too early to tell.
        case parsing
        /// The page is parsed and has no Material root: another skin, a login
        /// page, a proxy's page. It draws as it loads, so it is shown at once.
        case other
    }

    enum Decision: Equatable {
        case keepLoadingScreen
        case showPage
    }

    /// Seconds between probes.
    static let pollInterval: TimeInterval = 0.1
    /// The longest the loading screen stays after the page committed with no
    /// render seen. The report was a gap of up to about 5 s on a cold web view;
    /// twice that covers it with room. Past it the page is shown whatever it
    /// holds (as it was at commit before), so a slow link is never left behind
    /// the loading screen by this check: at worst 10 s more of it instead of
    /// 10 s of gray. A finished or failed load takes the screen down regardless.
    static let maxWait: TimeInterval = 10

    /// Asked every `pollInterval` after the commit, until it says `showPage`.
    /// - Parameters:
    ///   - state: the probe's answer; nil when it could not be read (script error, page gone)
    ///   - elapsed: seconds since the page committed
    static func decide(state: PageState?, elapsed: TimeInterval) -> Decision {
        if elapsed >= maxWait { return .showPage }
        switch state {
        case .rendered, .other:
            return .showPage
        case .cloaked, .parsing, nil:
            return .keepLoadingScreen
        }
    }

    /// Returns a `PageState` raw value. Vue replaces the cloaked element with the
    /// rendered root (same id, no `v-cloak`), so the attribute going is the mount.
    static let probeScript = """
    (function() {
        var app = document.getElementById('app');
        if (app) { return app.hasAttribute('v-cloak') ? 'cloaked' : 'rendered'; }
        return document.readyState === 'loading' ? 'parsing' : 'other';
    })();
    """
}
