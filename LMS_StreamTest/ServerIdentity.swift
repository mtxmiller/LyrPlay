// File: ServerIdentity.swift
// Which LMS the app is talking to (bd LMS_StreamTest-92bz.3, part 1 of 4).
//
// An address does not say which LMS answers at it: one LMS is reached by
// several addresses (LAN and VPN, primary and backup), and another LMS can
// take over an address (reinstall, a second server on the same host). LMS's
// own identity is its `server_uuid` pref, made at first start
// (slimserver.pl) and returned as `uuid` by `serverstatus`
// (Slim/Control/Queries.pm serverstatusQuery). SlimProto carries no server
// identity, so it is read over JSON-RPC: see ServerIdentityProbe.
//
// Nothing decides anything from these yet; later parts key the saved
// position, the download plan and the saved copies by ServerIdentity.
import Foundation

/// An LMS, by its `server_uuid`.
struct ServerIdentity: Hashable {
    /// 8-4-4-4-12 hex digits, lowercased: safe as a log value and a file name.
    let uuid: String

    /// nil unless the value is a UUID in its standard text form, which is
    /// what LMS makes (slimserver.pl: UUID::Tiny create_UUID_as_string).
    /// Anything else (null before the pref exists, text from a server that
    /// is not an LMS, a damaged stored value) is no identity.
    init?(uuid: String?) {
        guard let text = uuid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12],
              groups.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) else { return nil }
        self.uuid = text
    }
}

/// A server as the app addresses it: host and web port. The web port is the
/// one JSON-RPC, downloads and streams use, so it is the one the uuid was
/// read from.
struct ServerEndpoint: Hashable {
    /// Lowercased, without surrounding whitespace.
    let host: String
    let webPort: Int

    init(host: String, webPort: Int) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.webPort = webPort
    }

    /// "host:port"; also the key in ServerIdentityStore.
    var key: String { "\(host):\(webPort)" }

    /// `key` for a log: the address field takes any text, so a pasted
    /// "user:password@host" must not reach the log. Everything up to the last
    /// "@" is left out.
    var logDescription: String {
        guard let at = key.lastIndex(of: "@") else { return key }
        return String(key[key.index(after: at)...])
    }

    /// The inverse of `key` (the port follows the last colon, so IPv6 hosts work).
    init?(key: String) {
        guard let colon = key.lastIndex(of: ":"),
              let port = Int(key[key.index(after: colon)...]) else { return nil }
        let host = String(key[..<colon])
        guard !host.isEmpty else { return nil }
        self.init(host: host, webPort: port)
    }
}

/// Endpoint → LMS identity, kept across launches so an address is known to
/// be a certain LMS before (or without) reaching it. Several endpoints may
/// name one LMS. Main thread only.
final class ServerIdentityStore {
    static let defaultsKey = "lyrplay_server_identity_aliases"

    /// What recording an identity did to the endpoint's entry.
    enum Change: Equatable {
        /// The endpoint had no identity.
        case new
        case unchanged
        /// Another LMS answers at this endpoint now.
        case changed(from: ServerIdentity)
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func identity(for endpoint: ServerEndpoint) -> ServerIdentity? {
        ServerIdentity(uuid: aliases[endpoint.key])
    }

    /// Every endpoint recorded for this LMS, sorted by key.
    func endpoints(for identity: ServerIdentity) -> [ServerEndpoint] {
        aliases.filter { ServerIdentity(uuid: $0.value) == identity }
            .keys.sorted().compactMap(ServerEndpoint.init(key:))
    }

    /// Records that `identity` answers at `endpoint` and says what that changed.
    @discardableResult
    func record(_ identity: ServerIdentity, for endpoint: ServerEndpoint) -> Change {
        var all = aliases
        let previous = ServerIdentity(uuid: all[endpoint.key])
        if previous == identity { return .unchanged }
        all[endpoint.key] = identity.uuid
        defaults.set(all, forKey: Self.defaultsKey)
        if let previous = previous { return .changed(from: previous) }
        return .new
    }

    /// The stored map; an entry that is not text is left out, the others stay.
    private var aliases: [String: String] {
        (defaults.dictionary(forKey: Self.defaultsKey) ?? [:]).compactMapValues { $0 as? String }
    }
}
