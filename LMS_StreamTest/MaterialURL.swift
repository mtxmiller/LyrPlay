// File: MaterialURL.swift
// Values LyrPlay puts into the address it loads Material with.
import Foundation

enum MaterialURL {
    /// A value for Material's query string. Material runs decodeURIComponent on
    /// `player=`, and a raw space, "&", "#" or "%" in a player name broke the
    /// address (nil URL on iOS 15–16, a cut-off name on any version; bd sjty).
    /// ASCII letters and digits only stay as they are: URL(string:) before
    /// iOS 17 also rejects unencoded non-ASCII text.
    static func queryValue(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// The server a Material address names (scheme, host, port), without its
    /// login: two servers can share a host and differ only in the port.
    /// Lowercase and with the scheme's default port, so the address WebKit
    /// reports for a committed page compares equal to the one it was given.
    static func server(of url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
        return "\(scheme)://\((url.host ?? "").lowercased()):\(port.map(String.init) ?? "")"
    }

    static func withoutLogin(_ url: URL) -> URL {
        guard url.user != nil || url.password != nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }

    /// What a Material load is for: the server, and its login as a number
    /// that changes when the login does (hashed with Swift's per-launch
    /// seed). The login itself is not kept here and must not be logged.
    struct Target: Equatable {
        let server: String
        let login: Int
    }

    static func target(of url: URL) -> Target {
        var hasher = Hasher()
        hasher.combine(url.user)
        hasher.combine(url.password)
        return Target(server: server(of: url), login: hasher.finalize())
    }

    enum Reload: Equatable {
        case none
        /// Another server: the normal cache policy (bd 92bz.22).
        case cached
        /// The same server with another login: what is cached came with the
        /// other login, and without a load Material would stay signed in as it.
        case ignoringCache
    }

    static func reload(loaded: Target, wanted: Target) -> Reload {
        if loaded.server != wanted.server { return .cached }
        return loaded.login == wanted.login ? .none : .ignoringCache
    }
}
