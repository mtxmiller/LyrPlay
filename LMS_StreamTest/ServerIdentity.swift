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
// The saved copies (LifeboatCache) and the saved playback position
// (RecoveryStore) are kept per ServerIdentity.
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

    /// The first group of the uuid: enough to tell servers apart in a log
    /// without writing an installation's whole identifier there.
    var logDescription: String { String(uuid.prefix(8)) }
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

    /// `key` for a log. The address field takes any text, so a pasted
    /// "user:password@host" or "host/path?token=…" must not reach the log:
    /// everything up to the last "@" is left out, and what remains is shown
    /// only if it is a host name or an IP address.
    var logDescription: String {
        let name = host.lastIndex(of: "@").map { String(host[host.index(after: $0)...]) } ?? host
        return "\(Self.isHostNameOrAddress(name) ? name : "<invalid address>"):\(webPort)"
    }

    /// Letters, digits, "." and "-" (a host name or an IPv4 address), or an
    /// IPv6 address, bracketed or not, with an optional zone ("%en0").
    static func isHostNameOrAddress(_ text: String) -> Bool {
        func all(_ part: Substring, _ allowed: (UInt8) -> Bool) -> Bool { !part.isEmpty && part.utf8.allSatisfy(allowed) }
        func alphanumeric(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
        if all(text[...], { alphanumeric($0) || $0 == 46 || $0 == 45 }) { return true }
        var address = text[...]
        if address.hasPrefix("[") && address.hasSuffix("]") { address = address.dropFirst().dropLast() }
        let parts = address.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts[0].contains(":"), parts.count == 1 || all(parts[1], alphanumeric) else { return false }
        return all(parts[0], { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 58 || $0 == 46 })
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

/// What is known about the LMS behind one SlimProto connection (bd 92bz.3,
/// part 4). It belongs to that connection: `none` again as soon as the
/// connection's teardown starts, and before the server has spoken on a new one.
enum ServerVerification: Equatable {
    /// No connection the server has spoken on (or it is being closed).
    case none
    /// Asked. `answered`: the LMS the web port has answered as so far (it
    /// does not list our player yet, and is asked again).
    case pending(answered: ServerIdentity?)
    /// The web port answers as this LMS, which lists our player as
    /// connected, and it is the LMS recorded for the address (or the
    /// address had none, or it listed us twice, `staleListingWindow` apart).
    case verified(ServerIdentity)
    /// The web port answers as another LMS than the one recorded for the
    /// address: the address changed hands, or its web port leads elsewhere.
    case conflict(ServerIdentity)
    /// Gave up for now: a 401 or no usable answer (nil), or an answer that
    /// never listed our player. Asked again later on the same connection.
    case failed(answered: ServerIdentity?)

    /// The LMS the web port answered as on this connection, listed or not.
    var answered: ServerIdentity? {
        switch self {
        case .none: return nil
        case .pending(let identity), .failed(let identity): return identity
        case .verified(let identity), .conflict(let identity): return identity
        }
    }

    var logDescription: String {
        switch self {
        case .none: return "none"
        case .pending(let identity): return "pending" + (identity.map { " (answers as \($0.logDescription))" } ?? "")
        case .verified(let identity): return "verified \(identity.logDescription)"
        case .conflict(let identity): return "CONFLICT (answers as \(identity.logDescription))"
        case .failed(let identity): return "failed" + (identity.map { " (answers as \($0.logDescription))" } ?? "")
        }
    }
}

/// Endpoint → LMS identity, kept across launches so an address is known to
/// be a certain LMS before (or without) reaching it. Several endpoints may
/// name one LMS.
///
/// An entry is written when an LMS was verified at the address (it listed
/// our player as connected). An address in CONFLICT is one whose web port
/// has since answered as another LMS: it is trusted for nobody
/// (`trustedIdentity`) until an LMS is verified there again. The entry of
/// an address is replaced by another LMS only by the coordinator's second
/// look (`SlimProtoCoordinator.staleListingWindow`): LMS lists a player as
/// connected for a while after its connection died, and so does a second
/// device with our MAC.
///
/// Kept under a key of its own since part 4: entries written by the builds
/// of parts 1 to 3 (one listing was enough to replace an entry) are not
/// read. At most `maxEntries` addresses; see `record`. Reads UserDefaults
/// only, so any thread may ask; written on the main thread.
final class ServerIdentityStore {
    static let defaultsKey = "lyrplay_server_identity_book"
    /// Address → the LMS that answered there instead of the recorded one.
    static let conflictsKey = "lyrplay_server_identity_conflicts"
    /// The map of the builds of parts 1 to 3; only ever removed.
    static let legacyDefaultsKey = "lyrplay_server_identity_aliases"
    /// What Reset All Settings removes.
    static let allDefaultsKeys: Set<String> = [defaultsKey, conflictsKey, legacyDefaultsKey]
    static let maxEntries = 32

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

    /// The LMS last verified at the address, also while it is in conflict.
    func identity(for endpoint: ServerEndpoint) -> ServerIdentity? {
        ServerIdentity(uuid: aliases[endpoint.key])
    }

    /// The LMS the address may be taken for without asking it: the one last
    /// verified there, unless another has answered there since.
    func trustedIdentity(for endpoint: ServerEndpoint) -> ServerIdentity? {
        inConflict(endpoint) ? nil : identity(for: endpoint)
    }

    /// Another LMS than the recorded one has answered at the address, and none was verified there since.
    func inConflict(_ endpoint: ServerEndpoint) -> Bool {
        conflicts[endpoint.key] != nil
    }

    /// Every endpoint recorded for this LMS, sorted by key.
    func endpoints(for identity: ServerIdentity) -> [ServerEndpoint] {
        aliases.filter { ServerIdentity(uuid: $0.value) == identity }
            .keys.sorted().compactMap(ServerEndpoint.init(key:))
    }

    /// The web port at `endpoint` answered as `identity` (listing our player
    /// or not). Returns true if that is another LMS than the one recorded
    /// for the address: the address is in conflict from now on.
    @discardableResult
    func noteAnswer(_ identity: ServerIdentity, at endpoint: ServerEndpoint) -> Bool {
        guard let recorded = self.identity(for: endpoint), recorded != identity else { return false }
        var all = conflicts
        if all[endpoint.key] != identity.uuid {
            all[endpoint.key] = identity.uuid
            defaults.set(all, forKey: Self.conflictsKey)
        }
        return true
    }

    /// Records that `identity` was verified at `endpoint`, which ends a
    /// conflict there, and says what that changed. A new address in a full
    /// book replaces the others, except those in `keeping` (the servers in
    /// Settings): which of the rest were used last is not known.
    @discardableResult
    func record(_ identity: ServerIdentity, for endpoint: ServerEndpoint, keeping: Set<ServerEndpoint> = []) -> Change {
        var open = conflicts
        if open.removeValue(forKey: endpoint.key) != nil {
            defaults.set(open, forKey: Self.conflictsKey)
        }
        var all = aliases
        let previous = ServerIdentity(uuid: all[endpoint.key])
        if previous == identity { return .unchanged }
        if previous == nil, all.count >= Self.maxEntries {
            let kept = Set(keeping.map(\.key))
            all = all.filter { kept.contains($0.key) }
        }
        all[endpoint.key] = identity.uuid
        defaults.set(all, forKey: Self.defaultsKey)
        if defaults.object(forKey: Self.legacyDefaultsKey) != nil {
            defaults.removeObject(forKey: Self.legacyDefaultsKey)
        }
        if let previous = previous { return .changed(from: previous) }
        return .new
    }

    /// The stored map; an entry that is not text is left out, the others stay.
    private var aliases: [String: String] {
        (defaults.dictionary(forKey: Self.defaultsKey) ?? [:]).compactMapValues { $0 as? String }
    }

    private var conflicts: [String: String] {
        (defaults.dictionary(forKey: Self.conflictsKey) ?? [:]).compactMapValues { $0 as? String }
    }
}
