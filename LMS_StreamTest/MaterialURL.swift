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
    static func server(of url: URL) -> String {
        "\(url.scheme ?? "")://\(url.host ?? ""):\(url.port.map(String.init) ?? "")"
    }
}
