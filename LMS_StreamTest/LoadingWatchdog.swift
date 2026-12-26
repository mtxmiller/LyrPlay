// File: LoadingWatchdog.swift
// The "Loading Material Interface" screen has no buttons, and only a WebView
// callback (commit, failure) takes it down. A load that never produces one left
// it up until a force-quit (bd f9r0, 2026-11-21: after a flight, music playing,
// server reachable). The watchdog bounds that time; it counts only seconds the
// phone screen is in front, so a CarPlay drive with the phone locked never trips it.

import Foundation

enum LoadingWatchdog {
    /// Show Retry / Settings on the loading screen.
    static let escapeAfter = 15
    /// Nothing in flight by now: load Material again, once.
    static let freshLoadAfter = 20
    /// Give up: show the can't-connect screen (its buttons, the saved-music offer).
    static let giveUpAfter = 60
    /// The can't-connect screen stays this long, to be read, before a connection
    /// that was already up brings Material back by itself (Settings acts at once).
    static let retryAfter: TimeInterval = 10

    /// With the player connection live: is Material worth another try? At once
    /// when the connection is newer than the failure (the server came back).
    /// One that was up all along says nothing about the web port: retrying
    /// every second would leave no time to read why it failed.
    static func leavesCantConnectScreen(shownSince: Date?, connectedAt: Date?, now: Date = Date()) -> Bool {
        guard let shownSince else { return true }
        if let connectedAt, connectedAt > shownSince { return true }
        return now.timeIntervalSince(shownSince) >= retryAfter
    }

    enum Action: Equatable {
        case none
        case showEscape
        case freshLoad
        case giveUp
    }

    /// One decision per second of loading screen in front of the user.
    /// - Parameters:
    ///   - seconds: seconds the loading screen has been visible with the phone screen active
    ///   - webViewBusy: the WKWebView reports a load in flight
    ///   - retried: the fresh load already ran for this loading screen
    ///   - escapeShown: Retry / Settings already visible
    static func action(seconds: Int, webViewBusy: Bool, retried: Bool, escapeShown: Bool) -> Action {
        if seconds >= giveUpAfter { return .giveUp }
        // A slow page that is still arriving is left alone; only an idle web view
        // (the load ended without a callback, or never started) is reloaded.
        if seconds >= freshLoadAfter && !webViewBusy && !retried { return .freshLoad }
        if seconds >= escapeAfter && !escapeShown { return .showEscape }
        return .none
    }
}

/// What the WebView does when iOS kills its content process.
enum ContentProcessRecovery: Equatable {
    /// The view was taken off screen (can't-connect screen): nothing to do, a new
    /// one loads when Material is shown again.
    case ignore
    /// It has a page: reload it.
    case reload
    /// It never committed a page (reload() would do nothing), or its page is
    /// another server's: load the URL.
    case freshLoad

    /// `pageIsCurrentServer`: the page it has is from the server Settings name
    /// now. Not so while a server switch's load has yet to commit: reload()
    /// would bring the old server's page back, so load the URL then too.
    static func decide(dismantled: Bool, hasPage: Bool, pageIsCurrentServer: Bool = true) -> ContentProcessRecovery {
        if dismantled { return .ignore }
        return hasPage && pageIsCurrentServer ? .reload : .freshLoad
    }
}
