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
    /// Lowercased, without surrounding whitespace; never empty.
    let uuid: String

    /// nil for an empty value (LMS answers `null` before the pref exists).
    init?(uuid: String?) {
        guard let trimmed = uuid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        self.uuid = trimmed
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

    private var aliases: [String: String] {
        defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }
}
