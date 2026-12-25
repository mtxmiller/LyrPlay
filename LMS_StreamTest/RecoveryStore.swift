// File: RecoveryStore.swift
// The saved playback position, and which server it was saved for
// (bd LMS_StreamTest-92bz.3, part 2 of 4).
//
// The only place the `lyrplay_recovery_*` keys are read, written or removed.
// The keys, their value types and what a missing value reads as are what
// they were before this type existed, so an install updated over an older
// build finds its saved position and an older build finds this one's.
//
// New here: every write also records its owner, the server the value was
// saved for, under a key of its own next to the value (`…_owner`). A read
// returns the value with that owner. NOTHING decides from the owner yet: a
// read whose owner is not the current connection's server is only logged
// ("🏷️ Recovery owner"), so the rig can count what part 4 will refuse.
//
// What comes next has one place to go:
//   - part 4 refuses a read whose owner is another server (`read`) and ties
//     a write to the operation that started it (`write`);
//   - the block on recovery writes after Reset All Settings until the next
//     connect (PR #186) belongs in `write`;
//   - `allDefaultsKeys` is what Reset All Settings has to remove.
//
// The owner is the playback session's server: the one the last connection
// that was ESTABLISHED went to, not the one a later failed attempt tried
// (SessionOwner, fed by the coordinator). It is known on the main thread
// only. Work that writes later or from another thread (the position-save
// reply) takes it when it starts, on main (`ownerNow()`), and passes it to
// its writes; a write from another thread without one records no owner.
// Unknown is always safe: a wrong owner is not.
//
// Any thread: the position-save reply writes from a URLSession thread.
import Foundation
import os.log

final class RecoveryStore {

    /// The app's store. The coordinator supplies `connection`.
    static let shared = RecoveryStore(defaults: .standard)

    // MARK: - Keys

    private static let indexKey = "lyrplay_recovery_index"
    private static let positionKey = "lyrplay_recovery_position"
    private static let timestampKey = "lyrplay_recovery_timestamp"
    private static let indexBumpedAtKey = "lyrplay_recovery_index_bumped_at"
    /// Left by builds that gated recovery on background time; only ever removed.
    private static let backgroundedAtKey = "lyrplay_backgrounded_at"

    private static let indexOwnerKey = "lyrplay_recovery_index_owner"
    private static let positionOwnerKey = "lyrplay_recovery_position_owner"
    private static let timestampOwnerKey = "lyrplay_recovery_timestamp_owner"
    private static let indexBumpedAtOwnerKey = "lyrplay_recovery_index_bumped_at_owner"

    enum Field: CaseIterable {
        /// Playlist index of the track to resume (Int).
        case index
        /// Seconds into that track (Double).
        case position
        /// When the position was saved (Date); its presence means "there is something to resume".
        case timestamp
        /// When a track boundary last moved the index (Double, seconds since 1970).
        case indexBumpedAt
        case backgroundedAt

        fileprivate var key: String {
            switch self {
            case .index: return RecoveryStore.indexKey
            case .position: return RecoveryStore.positionKey
            case .timestamp: return RecoveryStore.timestampKey
            case .indexBumpedAt: return RecoveryStore.indexBumpedAtKey
            case .backgroundedAt: return RecoveryStore.backgroundedAtKey
            }
        }

        /// Where the value's owner is kept; nil for the key that is never written.
        fileprivate var ownerKey: String? {
            switch self {
            case .index: return RecoveryStore.indexOwnerKey
            case .position: return RecoveryStore.positionOwnerKey
            case .timestamp: return RecoveryStore.timestampOwnerKey
            case .indexBumpedAt: return RecoveryStore.indexBumpedAtOwnerKey
            case .backgroundedAt: return nil
            }
        }
    }

    /// Every UserDefaults key this store uses: values and owners.
    static let allDefaultsKeys = Set(Field.allCases.flatMap { [$0.key, $0.ownerKey].compactMap { $0 } })

    // MARK: - Owner

    /// The server a value was saved for.
    enum Owner: Equatable {
        /// The LMS, verified on the connection the value was saved on.
        case server(ServerIdentity)
        /// The address the session's connection went to; its LMS was not
        /// verified (not yet, or it could not be asked). ServerIdentityStore may know it.
        case endpoint(ServerEndpoint)

        /// The stored form: "uuid:<uuid>" or "endpoint:<host:port>".
        var stored: String {
            switch self {
            case .server(let identity): return "uuid:\(identity.uuid)"
            case .endpoint(let endpoint): return "endpoint:\(endpoint.key)"
            }
        }

        init?(stored: String) {
            guard let colon = stored.firstIndex(of: ":") else { return nil }
            let rest = String(stored[stored.index(after: colon)...])
            switch stored[..<colon] {
            case "uuid":
                guard let identity = ServerIdentity(uuid: rest) else { return nil }
                self = .server(identity)
            case "endpoint":
                guard let endpoint = ServerEndpoint(key: rest) else { return nil }
                self = .endpoint(endpoint)
            default:
                return nil
            }
        }

        /// `stored` for a log: the address field takes any text.
        var logDescription: String {
            switch self {
            case .server: return stored
            case .endpoint(let endpoint): return "endpoint:\(endpoint.logDescription)"
            }
        }

        fileprivate var endpoint: ServerEndpoint? {
            switch self {
            case .server: return nil
            case .endpoint(let endpoint): return endpoint
            }
        }
    }

    /// The server of the playback session. A connection attempt changes
    /// nothing: only a connection that is established replaces the owner,
    /// and a failed attempt to another server (failover) leaves it. nil
    /// before the first connection of a launch and after Reset All Settings.
    /// Main thread only (the coordinator's).
    struct SessionOwner: Equatable {
        private(set) var owner: Owner?
        private var endpoint: ServerEndpoint?

        /// A SlimProto connection to `endpoint` is up (nil: not known where to).
        mutating func connectionEstablished(to endpoint: ServerEndpoint?) {
            self.endpoint = endpoint
            owner = endpoint.map(Owner.endpoint)
        }

        /// The LMS at `endpoint` was verified on its connection. Not the
        /// session's server (a reply for another address): nothing changes.
        mutating func verified(_ identity: ServerIdentity, at endpoint: ServerEndpoint) {
            guard self.endpoint == endpoint else { return }
            owner = .server(identity)
        }

        /// Reset All Settings: what is saved after it has no owner until the next connection.
        mutating func ended() {
            endpoint = nil
            owner = nil
        }
    }

    /// What the coordinator knows now.
    struct Connection {
        /// The session's server: what a write records.
        var owner: Owner?
        /// With no session yet, the address Settings name: what a read is
        /// compared with (for the log only; never recorded).
        var settings: ServerEndpoint?

        fileprivate var reader: Owner? { owner ?? settings.map(Owner.endpoint) }
    }

    /// The owner taken when an operation started, for its later writes.
    struct OwnerAtStart {
        let owner: Owner?
    }

    /// A saved value and the server it was saved for. `owner` is nil when it
    /// is unknown: the value was saved by a build that recorded none, or
    /// changed since its owner was recorded.
    struct Owned<Value> {
        let value: Value
        let owner: Owner?
    }

    /// A recorded owner against the server of the current connection.
    enum OwnerMatch: String {
        case same = "same server"
        case otherServer = "ANOTHER SERVER"
        case unknownOwner = "owner unknown"
        /// An address on one side whose LMS is not known.
        case undecided = "cannot tell"
    }

    /// `identity` gives the LMS known at an address (ServerIdentityStore).
    static func match(recorded: Owner?, current: Owner?, identity: (ServerEndpoint) -> ServerIdentity?) -> OwnerMatch {
        guard let recorded = recorded else { return .unknownOwner }
        guard let current = current else { return .undecided }
        func resolve(_ owner: Owner) -> ServerIdentity? {
            if case .server(let found) = owner { return found }
            return owner.endpoint.flatMap(identity)
        }
        if let was = resolve(recorded), let now = resolve(current) {
            return was == now ? .same : .otherServer
        }
        if let was = recorded.endpoint, let now = current.endpoint, was == now { return .same }
        return .undecided
    }

    // MARK: - State

    private let defaults: UserDefaults
    private let aliases: ServerIdentityStore
    private let logger = OSLog(subsystem: "com.lmsstream", category: "RecoveryStore")
    private let lock = NSLock()
    /// The session's server now. Called on the main thread only; set once, on main.
    var connection: (() -> Connection)?
    /// What was last logged for a read site, so a repeated read logs once.
    private var loggedMismatches: [String: String] = [:]
    /// Reads logged because their owner was not the current connection's server.
    private(set) var ownerMismatchesLogged = 0

    init(defaults: UserDefaults, connection: (() -> Connection)? = nil) {
        self.defaults = defaults
        self.aliases = ServerIdentityStore(defaults: defaults)
        self.connection = connection
    }

    /// The session's owner now, for the writes of an operation that
    /// finishes later or on another thread. Take it on the main thread, when
    /// the operation starts; taken anywhere else it is unknown.
    func ownerNow() -> OwnerAtStart {
        OwnerAtStart(owner: Thread.isMainThread ? connection?().owner : nil)
    }

    // MARK: - Reads (what a missing value reads as is what the direct reads gave)

    /// nil when no index is saved.
    func index(file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line) -> Owned<Int?> {
        read(.index, file, function, line) { $0.object(forKey: Self.indexKey) as? Int }
    }

    /// 0 when no index is saved.
    func indexOrZero(file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line) -> Owned<Int> {
        read(.index, file, function, line) { $0.integer(forKey: Self.indexKey) }
    }

    /// 0 when no position is saved.
    func position(file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line) -> Owned<Double> {
        read(.position, file, function, line) { $0.double(forKey: Self.positionKey) }
    }

    /// Whether there is anything to resume.
    func hasTimestamp(file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line) -> Owned<Bool> {
        read(.timestamp, file, function, line) { $0.object(forKey: Self.timestampKey) != nil }
    }

    /// 0 when no boundary has moved the index.
    func indexBumpedAt(file: StaticString = #fileID, function: StaticString = #function, line: UInt = #line) -> Owned<Double> {
        read(.indexBumpedAt, file, function, line) { $0.double(forKey: Self.indexBumpedAtKey) }
    }

    // MARK: - Writes

    // `owner`: the one taken when the operation started (`ownerNow()`).
    // Without it the owner is the session's at this moment, which only the
    // main thread knows: from any other thread the value has no owner.

    func setIndex(_ index: Int, owner: OwnerAtStart? = nil) { write(.index, index, owner) }
    func setPosition(_ seconds: Double, owner: OwnerAtStart? = nil) { write(.position, seconds, owner) }
    func setTimestamp(_ date: Date, owner: OwnerAtStart? = nil) { write(.timestamp, date, owner) }
    func setIndexBumpedAt(_ secondsSince1970: Double, owner: OwnerAtStart? = nil) { write(.indexBumpedAt, secondsSince1970, owner) }

    /// Removes the values and their owners.
    func remove(_ fields: Field...) {
        lock.lock(); defer { lock.unlock() }
        for field in fields {
            defaults.removeObject(forKey: field.key)
            if let ownerKey = field.ownerKey { defaults.removeObject(forKey: ownerKey) }
        }
    }

    // MARK: - One read path, one write path

    private func read<Value>(_ field: Field, _ file: StaticString, _ function: StaticString, _ line: UInt,
                             _ value: (UserDefaults) -> Value) -> Owned<Value> {
        lock.lock()
        let found = value(defaults)
        let saved = defaults.object(forKey: field.key) != nil
        let owner = recordedOwner(of: field)
        lock.unlock()
        // Compared on the main thread only: nowhere else is the session known.
        if saved, Thread.isMainThread {
            noteOwner(of: field, recorded: owner, current: connection?().reader, site: "\(file):\(line) \(function)")
        }
        return Owned(value: found, owner: owner)
    }

    private func write(_ field: Field, _ value: Any, _ atStart: OwnerAtStart?) {
        let owner = (atStart ?? ownerNow()).owner
        lock.lock(); defer { lock.unlock() }
        defaults.set(value, forKey: field.key)
        guard let ownerKey = field.ownerKey else { return }
        if let owner = owner {
            // With the value it is the owner of: a value an older build (or
            // anything else) writes afterwards has no known owner.
            defaults.set(["owner": owner.stored, "value": value], forKey: ownerKey)
        } else {
            defaults.removeObject(forKey: ownerKey)
        }
    }

    /// Call with the lock held.
    private func recordedOwner(of field: Field) -> Owner? {
        guard let ownerKey = field.ownerKey,
              let record = defaults.dictionary(forKey: ownerKey),
              let text = record["owner"] as? String,
              let ownedValue = record["value"] as? NSObject,
              let value = defaults.object(forKey: field.key) as? NSObject,
              ownedValue.isEqual(value) else { return nil }
        return Owner(stored: text)
    }

    /// Logs a read whose owner is not the session's server: once per read
    /// site until the owner, the session or the verdict changes, or a read
    /// there matches.
    private func noteOwner(of field: Field, recorded: Owner?, current: Owner?, site: String) {
        let key = "\(field.key)@\(site)"
        let verdict = recorded != nil && recorded == current
            ? OwnerMatch.same : Self.match(recorded: recorded, current: current, identity: aliases.identity(for:))
        guard verdict != .same else {
            // A match ends the run: the same mismatch later is logged again.
            lock.lock()
            if !loggedMismatches.isEmpty { loggedMismatches[key] = nil }
            lock.unlock()
            return
        }
        let was = recorded?.logDescription ?? "nobody (saved by an older build)"
        let now = current?.logDescription ?? "none"
        let logged = "\(was)|\(now)|\(verdict.rawValue)"
        lock.lock()
        let repeated = loggedMismatches[key] == logged
        if !repeated {
            loggedMismatches[key] = logged
            ownerMismatchesLogged += 1
        }
        lock.unlock()
        guard !repeated else { return }
        os_log(.default, log: logger,
               "🏷️ Recovery owner: %{public}s saved for %{public}s, read for %{public}s → %{public}s (not enforced; %{public}s)",
               field.key, was, now, verdict.rawValue, site)
    }
}
