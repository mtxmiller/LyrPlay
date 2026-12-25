// File: RecoveryStore.swift
// The saved playback position, per server (bd LMS_StreamTest-92bz.3, part 4 of 4).
//
// The only place the `lyrplay_recovery_*` keys are read, written or removed.
//
// What is saved is a SET: playlist index, seconds into the track, when it
// was saved, and when a track boundary last moved the index. A set belongs
// to one server (its `Owner`) and is used, kept and moved as one unit.
//
// EVERYTHING SAVED is one value (`lyrplay_recovery_sets`): the sets by
// owner, and which of them is the CURRENT one, the set of the server the
// app is on. It is written in one go, so a change of server (one set stops
// being the current one, another becomes it) cannot be left half done.
// Everything that reads the store reads the current set. The other sets
// are kept, never deleted, until the app is back on their server; at most
// `maxParked` of them, the oldest going first, and never one of a server
// in Settings. Only Reset All Settings removes them all.
//
// The keys older builds used hold a COPY of the current set (same keys,
// value types and meaning of a missing value), so an older build finds this
// one's position. They are written after the value above; a copy left half
// written is finished at the next use. Values an older build wrote there
// since (an install put back and updated again) are a set with no owner.
//
// THE RULE (`decide`), for a set saved for S and the server the app is on:
//   - the web port of the current connection has answered as an LMS:
//       S is that LMS → the set is this server's;
//       S is another LMS → not used.
//   - it has not answered (not asked yet, a 401, no reply, no connection):
//       the address is recorded (ServerIdentityStore) as S, or S is this
//       same address and no other LMS has answered there → used, as builds
//       before this did (a slow or refused identity request never costs a
//       single-server user the resume);
//       the address is recorded as another LMS → not used;
//       nothing is known either way → used while there is no connection or
//       the answer is still awaited (`awaitingAnswer`). Once a connection
//       is up and the wait is over it is not used, but it is UNDECIDED
//       (`hasUndecidedPosition`): it may well be this server's, and the
//       coordinator keeps asking which LMS this is and resumes when it says.
//   - a set with no owner (saved by a build that recorded none) is used
//     until a server is established, and is that server's from then on.
//
// WRITES carry an owner too: the session's server, or for a position the
// server whose audio is playing (`Connection.playback`), or the one taken
// when the operation started (`ownerNow()`, for a reply that writes later
// or on another thread). A write goes to its owner's set, current or not: a
// late reply never lands in another server's set. A write with no owner
// taken, from another thread, is made on the main thread, where the owner
// is known.
//
// Until the web port has answered on a connection, what is written on it is
// PROVISIONAL: it goes where the record of the address says, and the store
// notes which values were written and what was there before. If the answer
// names another LMS, exactly those values move to that LMS's set and the
// set they were written into is as it was. Nothing is told apart by
// comparing values.
//
// `generation` counts the times the current set became another server's.
// An operation that reads the set and acts later (a jump's reply) keeps the
// generation, and the set's `revision` (it counts the saves), and does
// nothing to the store if either has moved on.
//
// After Reset All Settings nothing is written until the next connect
// (`close()` / `open()`).
//
// Any thread may read; the session is known on the main thread only, so the
// current set is chosen there (`settle`), before each read or write on main.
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

    /// Every set and which one is current: the store's one authoritative value.
    private static let snapshotKey = "lyrplay_recovery_sets"

    // Written by the builds of parts 2 to 4 before the value above; read once, then removed.
    private static let formerLiveOwnerKey = "lyrplay_recovery_owner"
    private static let formerParkedKey = "lyrplay_recovery_parked"
    private static let formerIndexOwnerKey = "lyrplay_recovery_index_owner"
    private static let formerPositionOwnerKey = "lyrplay_recovery_position_owner"
    private static let formerTimestampOwnerKey = "lyrplay_recovery_timestamp_owner"
    private static let formerIndexBumpedAtOwnerKey = "lyrplay_recovery_index_bumped_at_owner"

    /// The other servers' sets kept besides the current one.
    static let maxParked = 8
    /// The key of the set with no owner.
    private static let ownerless = "none"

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

        /// Where the builds of parts 2 to 4 kept the owner of the value; nil for the key that is never written.
        fileprivate var formerOwnerKey: String? {
            switch self {
            case .index: return RecoveryStore.formerIndexOwnerKey
            case .position: return RecoveryStore.formerPositionOwnerKey
            case .timestamp: return RecoveryStore.formerTimestampOwnerKey
            case .indexBumpedAt: return RecoveryStore.formerIndexBumpedAtOwnerKey
            case .backgroundedAt: return nil
            }
        }

        /// The name of the value in a stored set.
        fileprivate var name: String {
            switch self {
            case .index: return "index"
            case .position: return "position"
            case .timestamp: return "timestamp"
            case .indexBumpedAt: return "bumpedAt"
            case .backgroundedAt: return "backgroundedAt"
            }
        }

        /// The fields of a set.
        fileprivate static let ofSet: [Field] = [.index, .position, .timestamp, .indexBumpedAt]
    }

    /// Every UserDefaults key this store uses, or used.
    static let allDefaultsKeys = Set(Field.allCases.flatMap { [$0.key, $0.formerOwnerKey].compactMap { $0 } })
        .union([snapshotKey, formerLiveOwnerKey, formerParkedKey])

    // MARK: - Owner

    /// The server a set was saved for.
    enum Owner: Equatable {
        /// The LMS the web port of the connection answered as.
        case server(ServerIdentity)
        /// The address the session's connection went to; its web port had
        /// not answered (not yet, or it could not be asked).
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
    }

    /// The server of the playback session. A connection attempt changes
    /// nothing: only a connection the server has spoken on replaces the
    /// owner, and a failed attempt to another server (failover) leaves it.
    /// nil before the first connection of a launch and after Reset All
    /// Settings. Main thread only (the coordinator's).
    struct SessionOwner: Equatable {
        private(set) var owner: Owner?
        private(set) var endpoint: ServerEndpoint?

        /// The server at `endpoint` has spoken on a new SlimProto connection (nil: not known where to).
        mutating func connectionEstablished(to endpoint: ServerEndpoint?) {
            self.endpoint = endpoint
            owner = endpoint.map(Owner.endpoint)
        }

        /// The web port at `endpoint` answered as `identity` on the session's
        /// connection. Not the session's server (a reply for another address):
        /// nothing changes.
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
    struct Connection: Equatable {
        /// The session's server: what a write records.
        var owner: Owner?
        /// The address the app is on: the active server in Settings (during
        /// a failover attempt that has reached nothing, the one before it).
        /// Commands go there.
        var settings: ServerEndpoint?
        /// A connection to `settings` is up and the server has spoken on it.
        var connected = false
        /// The LMS the web port answered as on that connection.
        var answered: ServerIdentity?
        /// Asked on that connection, no answer yet, and still worth waiting for.
        var awaitingAnswer = false
        /// Counts SlimProto connects and disconnects (the coordinator's).
        var epoch = 0
        /// The server whose audio is playing, when that is not the
        /// session's (the old server's song plays on after a switch): what
        /// a position write records.
        var playback: Owner?
        /// The primary and the backup in Settings: their sets are never the ones to go.
        var configured: Set<ServerEndpoint> = []
    }

    /// The owner taken when an operation started, for its later writes.
    struct OwnerAtStart {
        let owner: Owner?
        /// The connection (`Connection.epoch`) it was taken on, if known.
        let epoch: Int?
        /// Taken on the main thread (or given by the caller): false means
        /// nobody knew, and the write finds out on main.
        let resolved: Bool

        init(owner: Owner?, epoch: Int? = nil, resolved: Bool = true) {
            self.owner = owner
            self.epoch = epoch
            self.resolved = resolved
        }
    }

    /// A value of the current set and the server the set was saved for.
    /// `owner` is nil when it is unknown: saved by a build that recorded none.
    struct Owned<Value> {
        let value: Value
        let owner: Owner?
    }

    /// A set, read in one piece.
    struct ResumeUnit: Equatable {
        /// nil when no index is saved.
        let index: Int?
        /// 0 when no position is saved.
        let position: Double
        let hasTimestamp: Bool
        /// 0 when no boundary has moved the index.
        let indexBumpedAt: Double
        let owner: Owner?
        /// `RecoveryStore.generation` when it was read.
        let generation: Int
        /// Counts the saves of this set: what a jump uses up is the save it read.
        let revision: Int
    }

    /// What became of a jump's answer.
    enum JumpOutcome: Equatable {
        /// The position is used up; the index is where the server now is.
        case used
        /// The current set is another server's than when the jump read it: nothing changed.
        case serverChanged
        /// A position was saved after the jump read its own: that one stays.
        case savedSince
    }

    // MARK: - Whose set (pure)

    /// The server the app is on, as far as it is known.
    struct Reader: Equatable {
        var endpoint: ServerEndpoint?
        var connected = false
        var answered: ServerIdentity?
        var awaitingAnswer = false
    }

    /// What ServerIdentityStore knows about an address.
    struct Book {
        /// The LMS last verified at the address.
        var recorded: (ServerEndpoint) -> ServerIdentity?
        /// Another LMS has answered there since.
        var inConflict: (ServerEndpoint) -> Bool

        func trusted(_ endpoint: ServerEndpoint) -> ServerIdentity? {
            inConflict(endpoint) ? nil : recorded(endpoint)
        }
    }

    enum Decision: Equatable {
        /// The web port answered as the set's server.
        case same
        /// Not answered; the address is the set's as far as anything recorded says.
        case provisional
        /// The set has no owner: used as builds before owners did.
        case unknownOwner
        /// Another server's. `presumed`: the owner to keep it under.
        case other(presumed: Owner)
        /// Nothing says whose address this is.
        case cannotTell

        /// The set is used on this server (see the rule at the top).
        func applies(to reader: Reader) -> Bool {
            switch self {
            case .same, .provisional, .unknownOwner: return true
            case .other: return false
            case .cannotTell: return !reader.connected || reader.awaitingAnswer
            }
        }
    }

    static func decide(saved: Owner?, reader: Reader, book: Book) -> Decision {
        guard let saved = saved else { return .unknownOwner }
        guard let endpoint = reader.endpoint else { return .provisional }  // no server set: nothing to apply it to
        if let now = reader.answered {
            switch saved {
            case .server(let was):
                return was == now ? .same : .other(presumed: saved)
            case .endpoint(let at) where at == endpoint:
                // Saved here before the web port answered. If the address is
                // recorded as another LMS than answers now, it changed hands:
                // the set is taken for the recorded one's.
                if let recorded = book.recorded(at), recorded != now { return .other(presumed: .server(recorded)) }
                return .same
            case .endpoint(let at):
                guard let recorded = book.trusted(at) else { return .cannotTell }
                return recorded == now ? .same : .other(presumed: .server(recorded))
            }
        }
        switch saved {
        case .server(let was):
            guard let recorded = book.trusted(endpoint) else { return .cannotTell }
            return recorded == was ? .provisional : .other(presumed: saved)
        case .endpoint(let at) where at == endpoint:
            return book.inConflict(at) ? .cannotTell : .provisional
        case .endpoint(let at):
            guard let a = book.trusted(at), let b = book.trusted(endpoint) else { return .cannotTell }
            return a == b ? .provisional : .other(presumed: .server(a))
        }
    }

    /// The reader as an owner: the LMS that answered, else the one recorded
    /// for the address, else the address.
    static func owner(of reader: Reader, book: Book) -> Owner? {
        if let answered = reader.answered { return .server(answered) }
        guard let endpoint = reader.endpoint else { return nil }
        return book.trusted(endpoint).map(Owner.server) ?? .endpoint(endpoint)
    }

    // MARK: - A stored set

    fileprivate struct SavedSet: Equatable {
        var index: Int?
        var position: Double?
        var timestamp: Date?
        var bumpedAt: Double?
        /// When it was last written (the oldest sets go first).
        var at = Date.distantPast
        /// Counts the saves (a timestamp written, a position used up).
        var revision = 0
        /// When its position was last used up by a jump: a position saved
        /// before that is not brought back by an older set of the same server.
        var usedAt: Date?

        /// A boundary time alone is no set.
        var isEmpty: Bool { index == nil && position == nil && timestamp == nil }

        subscript(field: Field) -> Any? {
            get {
                switch field {
                case .index: return index
                case .position: return position
                case .timestamp: return timestamp
                case .indexBumpedAt: return bumpedAt
                case .backgroundedAt: return nil
                }
            }
            set {
                switch field {
                case .index: index = newValue as? Int
                case .position: position = newValue as? Double
                case .timestamp: timestamp = newValue as? Date
                case .indexBumpedAt: bumpedAt = newValue as? Double
                case .backgroundedAt: break
                }
            }
        }

        init() {}

        init(stored: [String: Any]) {
            for field in Field.ofSet { self[field] = stored[field.name] }
            at = stored["at"] as? Date ?? .distantPast
            revision = stored["revision"] as? Int ?? 0
            usedAt = stored["usedAt"] as? Date
        }

        var stored: [String: Any] {
            var values: [String: Any] = copy
            values["at"] = at
            values["revision"] = revision
            if let usedAt = usedAt { values["usedAt"] = usedAt }
            return values
        }

        /// The values as the old keys hold them.
        var copy: [String: NSObject] {
            var values: [String: NSObject] = [:]
            if let index = index { values[Field.index.name] = NSNumber(value: index) }
            if let position = position { values[Field.position.name] = NSNumber(value: position) }
            if let timestamp = timestamp { values[Field.timestamp.name] = timestamp as NSDate }
            if let bumpedAt = bumpedAt { values[Field.indexBumpedAt.name] = NSNumber(value: bumpedAt) }
            return values
        }

        /// This set with what a later-written set of the same server has on top.
        func overlaid(by newer: SavedSet) -> SavedSet {
            var result = self
            if let used = newer.usedAt, (result.timestamp ?? .distantPast) <= used {
                // Saved before the newer set's position was used up: used up too.
                result.position = nil
                result.timestamp = nil
            }
            if let index = newer.index { result.index = index }
            if let position = newer.position { result.position = position }
            if let timestamp = newer.timestamp { result.timestamp = timestamp }
            if let bumpedAt = newer.bumpedAt { result.bumpedAt = bumpedAt }
            result.at = max(at, newer.at)
            result.revision = max(revision, newer.revision) + 1
            result.usedAt = [usedAt, newer.usedAt].compactMap { $0 }.max()
            return result
        }
    }

    /// Everything saved, as read from UserDefaults for one operation.
    fileprivate struct State: Equatable {
        var sets: [String: SavedSet] = [:]
        /// The key of the set of the server the app is on.
        var current: String?
        /// What the old keys hold now.
        var copy: [String: NSObject] = [:]

        var currentSet: SavedSet? { current.flatMap { sets[$0] } }
    }

    /// What was written into a set on a connection whose web port has not
    /// answered yet, and what each value was before (nil: nothing).
    private struct Provisional {
        let epoch: Int
        var before: [String: [Field: Any?]] = [:]      // by set key
        var revisionBefore: [String: Int] = [:]
        var usedAtBefore: [String: Date?] = [:]
    }

    // MARK: - State

    private let defaults: UserDefaults
    private let aliases: ServerIdentityStore
    private let logger = OSLog(subsystem: "com.lmsstream", category: "RecoveryStore")
    private let lock = NSRecursiveLock()
    /// What the coordinator knows now. Called on the main thread only; set once, on main.
    var connection: (() -> Connection)?
    /// What `connection()` said when the current set was last chosen.
    private var attached: Connection?
    /// The server the store is in line with (also when nothing is saved for it).
    private var settledFor: Owner?
    private var generationCount = 0
    /// Reset All Settings: no write until the next connect.
    private var closed = false
    private var provisional: Provisional?
    /// A set that may be this server's is not used: nothing says whose address this is.
    private var undecided = false

    init(defaults: UserDefaults, connection: (() -> Connection)? = nil) {
        self.defaults = defaults
        self.aliases = ServerIdentityStore(defaults: defaults)
        self.connection = connection
    }

    private var book: Book {
        Book(recorded: { [aliases] in aliases.identity(for: $0) }, inConflict: { [aliases] in aliases.inConflict($0) })
    }

    /// Counts the times the current set became another server's (and
    /// resets). On the main thread the current set is chosen first.
    var generation: Int {
        withState { _ in self.generationCount }
    }

    /// The session's owner now, for the writes of an operation that
    /// finishes later or on another thread. Take it on the main thread, when
    /// the operation starts; taken anywhere else it is unknown, and the
    /// write finds out on main.
    func ownerNow() -> OwnerAtStart {
        guard Thread.isMainThread, let now = connection?() else { return OwnerAtStart(owner: nil, resolved: false) }
        return OwnerAtStart(owner: now.owner, epoch: now.epoch)
    }

    /// The same for a playback position: the server whose audio is playing.
    func positionOwnerNow() -> OwnerAtStart {
        guard Thread.isMainThread, let now = connection?() else { return OwnerAtStart(owner: nil, resolved: false) }
        return OwnerAtStart(owner: now.playback ?? now.owner, epoch: now.epoch)
    }

    // MARK: - Reset All Settings

    /// Nothing is written from now until `open()`; what is in flight is void.
    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
        attached = nil
        settledFor = nil
        provisional = nil
        undecided = false
        generationCount += 1
    }

    /// A connect to a server: writes are taken again.
    func open() {
        lock.lock(); defer { lock.unlock() }
        closed = false
    }

    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return !closed
    }

    // MARK: - Reads (what a missing value reads as is what the direct reads gave)

    /// nil when no index is saved.
    func index() -> Owned<Int?> {
        read { $0?.index }
    }

    /// 0 when no index is saved.
    func indexOrZero() -> Owned<Int> {
        read { $0?.index ?? 0 }
    }

    /// 0 when no position is saved.
    func position() -> Owned<Double> {
        read { $0?.position ?? 0 }
    }

    /// Whether there is anything to resume.
    func hasTimestamp() -> Owned<Bool> {
        read { $0?.timestamp != nil }
    }

    /// 0 when no boundary has moved the index.
    func indexBumpedAt() -> Owned<Double> {
        read { $0?.bumpedAt ?? 0 }
    }

    /// The whole current set, read at once.
    func resumeUnit() -> ResumeUnit {
        withState { state in
            self.unit(of: state.currentSet, owner: state.current.flatMap(Owner.init(stored:)))
        }
    }

    /// A saved position that may be this server's is not used, because
    /// nothing says yet whose address this is (a connection is up, its web
    /// port has not said which LMS it is, and the address is not recorded).
    /// It is used as soon as the web port answers as its server.
    var hasUndecidedPosition: Bool {
        withState { _ in self.undecided }
    }

    /// There is a position the app may restore: the current set's, or an undecided one.
    var hasPositionToRestore: Bool {
        hasTimestamp().value || hasUndecidedPosition
    }

    /// The index and boundary time of the set a write with this owner joins
    /// (the session's when none is given): what a server's index is checked
    /// against before it is written there.
    func indexState(for owner: OwnerAtStart? = nil) -> (index: Int, bumpedAt: Double) {
        withState { state in
            let now = self.attached
            let writer = owner.map { $0.owner } ?? now?.owner
            let key = writer.map { self.key(for: $0, in: state) } ?? state.current
            let set = key.flatMap { state.sets[$0] }
            return (set?.index ?? 0, set?.bumpedAt ?? 0)
        }
    }

    /// The set kept for `owner`, current or not (tests, logs).
    func savedSet(for owner: Owner) -> ResumeUnit? {
        withState { state in
            state.sets[self.key(for: owner, in: state)].map { self.unit(of: $0, owner: owner) }
        }
    }

    /// The owners that have a set which is not the current one (tests, logs).
    var parkedOwners: [Owner] {
        withState { state in
            state.sets.keys.filter { $0 != state.current }.sorted().compactMap(Owner.init(stored:))
        }
    }

    // MARK: - Writes

    // `owner`: the one taken when the operation started (`ownerNow()`).
    // Without it: the session's server at this moment (for a position, the
    // server whose audio plays), which only the main thread knows; from
    // another thread the write is made on main. With no session yet, the
    // value joins the current set as it is.

    func setIndex(_ index: Int, owner: OwnerAtStart? = nil) { write(.index, index, owner) }
    func setPosition(_ seconds: Double, owner: OwnerAtStart? = nil) { write(.position, seconds, owner) }
    func setTimestamp(_ date: Date, owner: OwnerAtStart? = nil) { write(.timestamp, date, owner) }
    func setIndexBumpedAt(_ secondsSince1970: Double, owner: OwnerAtStart? = nil) { write(.indexBumpedAt, secondsSince1970, owner) }

    /// Removes values of the current set.
    func remove(_ fields: Field...) {
        if fields.contains(.backgroundedAt) {
            defaults.removeObject(forKey: Self.backgroundedAtKey)
        }
        let ofSet = fields.filter { Field.ofSet.contains($0) }
        guard !ofSet.isEmpty else { return }
        withState(evenClosed: true) { state in
            guard let key = state.current, var set = state.sets[key] else { return }
            for field in ofSet {
                self.noteProvisional(key, field, in: set)
                set[field] = nil
            }
            if ofSet.contains(.timestamp) || ofSet.contains(.position) {
                set.usedAt = Date()
                set.revision += 1
            }
            set.at = Date()
            state.sets[key] = set
        }
    }

    /// A recovery jump to `index`, sent at `sentAt` for the set read at
    /// `generation` and `revision`, was accepted: the position is used up,
    /// the index is where the server now is (unless a track boundary moved
    /// it since). Nothing changes if the current set is another server's by
    /// now, or a position was saved since the jump read its own.
    @discardableResult
    func jumpLanded(at index: Int, sentAt: Double, generation: Int, revision: Int) -> JumpOutcome {
        withState { state in
            guard !self.closed, generation == self.generationCount else { return .serverChanged }
            let key = state.current ?? self.attached?.owner.map { self.key(for: $0, in: state) } ?? Self.ownerless
            var set = state.sets[key] ?? SavedSet()
            guard set.revision == revision else { return .savedSince }
            for field in [Field.index, .position, .timestamp] { self.noteProvisional(key, field, in: set) }
            if (set.bumpedAt ?? 0) < sentAt { set.index = index }
            set.position = nil
            set.timestamp = nil
            set.usedAt = Date()
            set.revision += 1
            set.at = Date()
            state.sets[key] = set
            if state.current == nil { state.current = key }
            return .used
        }
    }

    // MARK: - One read path, one write path

    private func read<Value>(_ value: (SavedSet?) -> Value) -> Owned<Value> {
        withState { state in
            Owned(value: value(state.currentSet), owner: state.current.flatMap(Owner.init(stored:)))
        }
    }

    private func unit(of set: SavedSet?, owner: Owner?) -> ResumeUnit {
        ResumeUnit(index: set?.index, position: set?.position ?? 0, hasTimestamp: set?.timestamp != nil,
                   indexBumpedAt: set?.bumpedAt ?? 0, owner: owner, generation: generationCount,
                   revision: set?.revision ?? 0)
    }

    private func write(_ field: Field, _ value: Any, _ atStart: OwnerAtStart?) {
        if !Thread.isMainThread, atStart?.resolved != true {
            // Nobody on the main thread took the owner: the write is made there.
            DispatchQueue.main.async { self.write(field, value, nil) }
            return
        }
        withState { state in
            guard !self.closed else { return }
            let now = self.attached
            let isPosition = field == .position || field == .timestamp
            let writer = atStart.map { $0.owner } ?? (isPosition ? now?.playback ?? now?.owner : now?.owner)
            let key = writer.map { self.key(for: $0, in: state) } ?? state.current ?? Self.ownerless
            var set = state.sets[key] ?? SavedSet()
            if let writer = writer, case .endpoint(let at) = writer, let now = now,
               now.connected, now.answered == nil, now.settings == at, (atStart?.epoch ?? now.epoch) == now.epoch {
                // Written on a connection that has not said which LMS it is.
                self.noteProvisional(key, field, in: set, epoch: now.epoch)
            }
            set[field] = value
            set.at = Date()
            if field == .timestamp { set.revision += 1 }
            state.sets[key] = set
            if state.current == nil {
                // Nothing was current: this set is, if it is for the server the app is on.
                let here = now.flatMap { Self.owner(of: Self.reader($0), book: self.book) }
                if writer == nil || here.map({ self.sameServer(writer!, $0) }) ?? false {
                    state.current = key
                }
            }
        }
    }

    // Everything below: call with the lock held.

    /// Loads everything, chooses the current set (main thread), runs `body`
    /// and stores what changed, in one go.
    private func withState<Result>(settling: Bool = true, evenClosed: Bool = false, _ body: (inout State) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        var (state, stored) = load()
        if settling { settle(&state) }
        let result = body(&state)
        state.sets = state.sets.filter { !$0.value.isEmpty }
        if let current = state.current, state.sets[current] == nil { state.current = nil }
        if !closed || evenClosed { store(state, replacing: stored) }
        return result
    }

    private static func reader(_ now: Connection) -> Reader {
        Reader(endpoint: now.settings, connected: now.connected, answered: now.answered, awaitingAnswer: now.awaitingAnswer)
    }

    /// The set a write by `owner` joins: its own, or the one kept for the same server.
    private func key(for owner: Owner, in state: State) -> String {
        if let current = state.current, let its = Owner(stored: current), sameServer(owner, its) { return current }
        if state.sets[owner.stored] != nil { return owner.stored }
        for key in state.sets.keys.sorted() {
            if let its = Owner(stored: key), sameServer(owner, its) { return key }
        }
        return owner.stored
    }

    /// Two owners are one server: the same owner, an address and the LMS it
    /// answers as on the current connection or is recorded as, or two
    /// addresses recorded as one LMS.
    private func sameServer(_ a: Owner, _ b: Owner) -> Bool {
        if a == b { return true }
        switch (a, b) {
        case (.server, .server):
            return false
        case (.endpoint(let at), .server(let identity)), (.server(let identity), .endpoint(let at)):
            if let now = attached, now.connected, now.settings == at, now.answered == identity { return true }
            return aliases.trustedIdentity(for: at) == identity
        case (.endpoint(let one), .endpoint(let other)):
            guard let first = aliases.trustedIdentity(for: one) else { return false }
            return first == aliases.trustedIdentity(for: other)
        }
    }

    /// Notes that `field` of the set at `key` is about to be changed on a
    /// connection whose web port has not answered, with the value it had.
    /// `epoch` nil: only if the connection is in that state now (main thread).
    private func noteProvisional(_ key: String, _ field: Field, in set: SavedSet, epoch: Int? = nil) {
        var epoch = epoch
        if epoch == nil {
            guard let now = attached, now.connected, now.answered == nil else { return }
            epoch = now.epoch
        }
        guard let epoch = epoch else { return }
        var log = provisional.flatMap { $0.epoch == epoch ? $0 : nil } ?? Provisional(epoch: epoch)
        if log.before[key] == nil {
            log.before[key] = [:]
            log.revisionBefore[key] = set.revision
            log.usedAtBefore[key] = set.usedAt
        }
        if log.before[key]?.index(forKey: field) == nil {
            log.before[key]?.updateValue(set[field], forKey: field)
        }
        provisional = log
    }

    // MARK: - UserDefaults

    private func oldKeys() -> [String: NSObject] {
        var values: [String: NSObject] = [:]
        for field in Field.ofSet {
            if let value = defaults.object(forKey: field.key) as? NSObject { values[field.name] = value }
        }
        return values
    }

    /// Everything saved, and what is stored for it (`stored`: the value
    /// under `snapshotKey` matches `state`).
    private func load() -> (state: State, stored: State?) {
        var state = State()
        let old = oldKeys()
        state.copy = old
        guard let snapshot = defaults.dictionary(forKey: Self.snapshotKey) else {
            migrate(&state, old: old)
            return (state, nil)
        }
        for (key, value) in snapshot["sets"] as? [String: Any] ?? [:] {
            guard let values = value as? [String: Any] else { continue }
            state.sets[key] = SavedSet(stored: values)
        }
        state.current = (snapshot["current"] as? String).flatMap { state.sets[$0] == nil ? nil : $0 }
        let stored = state
        let copy = (snapshot["copy"] as? [String: Any] ?? [:]).compactMapValues { $0 as? NSObject }
        if old != copy {
            let before = (snapshot["copyBefore"] as? [String: Any] ?? [:]).compactMapValues { $0 as? NSObject }
            let halfWritten = Field.ofSet.allSatisfy { old[$0.name] == copy[$0.name] || old[$0.name] == before[$0.name] }
            if !halfWritten {
                // An older build wrote here since: what the old keys hold is its set.
                adopt(old, insteadOf: copy, &state)
                return (state, nil)
            }
            // A copy left half written is finished by `store`.
        }
        return (state, stored)
    }

    /// Stores `state` if it is not what is stored: the value first, then the copy in the old keys.
    private func store(_ state: State, replacing stored: State?) {
        let copy = state.currentSet?.copy ?? [:]
        if let stored = stored, state == stored, copy == state.copy { return }
        if state.sets.isEmpty && state.copy.isEmpty {
            if defaults.object(forKey: Self.snapshotKey) != nil { defaults.removeObject(forKey: Self.snapshotKey) }
            return
        }
        var snapshot: [String: Any] = ["sets": state.sets.mapValues { $0.stored }, "copy": copy, "copyBefore": state.copy]
        if let current = state.current { snapshot["current"] = current }
        defaults.set(snapshot, forKey: Self.snapshotKey)
        for field in Field.ofSet where copy[field.name] != state.copy[field.name] {
            if let value = copy[field.name] {
                defaults.set(value, forKey: field.key)
            } else {
                defaults.removeObject(forKey: field.key)
            }
        }
        if state.sets.isEmpty {
            // Nothing is saved any more: no key is left behind.
            defaults.removeObject(forKey: Self.snapshotKey)
        }
    }

    /// The first use by this build: what earlier builds left in the old keys.
    private func migrate(_ state: inout State, old: [String: NSObject]) {
        // The builds of parts 2 to 4 kept, per value, the owner it was
        // written for, with the value (a value an older build wrote since
        // does not match and has no owner). Values of different owners are
        // different servers' sets, never one position.
        var keys: [Field: String] = [:]
        for field in Field.ofSet where field != .indexBumpedAt {
            guard let value = old[field.name] else { continue }
            var key = Self.ownerless
            if let ownerKey = field.formerOwnerKey, let record = defaults.dictionary(forKey: ownerKey),
               let text = record["owner"] as? String, Owner(stored: text) != nil,
               let recorded = record["value"] as? NSObject, recorded.isEqual(value) {
                key = text
            }
            keys[field] = key
        }
        keys[.indexBumpedAt] = keys[.index]   // the boundary time is the index's
        let savedAt = old[Field.timestamp.name] as? Date ?? Date()
        for (field, key) in keys {
            var set = state.sets[key] ?? SavedSet()
            set[field] = old[field.name]
            set.at = savedAt
            state.sets[key] = set
        }
        state.current = keys[.timestamp] ?? keys[.position] ?? keys[.index]
        for (key, value) in defaults.dictionary(forKey: Self.formerParkedKey) ?? [:] where state.sets[key] == nil {
            guard Owner(stored: key) != nil, let values = value as? [String: Any] else { continue }
            state.sets[key] = SavedSet(stored: values)
        }
        state.sets = state.sets.filter { !$0.value.isEmpty }
        for key in Field.allCases.compactMap({ $0.formerOwnerKey }) + [Self.formerLiveOwnerKey, Self.formerParkedKey]
        where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }

    /// An older build wrote the old keys since this one did (`copy` is what
    /// this one left there): what they hold now is that build's set, as a
    /// whole and with no owner. The set that was current is kept as it was.
    private func adopt(_ old: [String: NSObject], insteadOf copy: [String: NSObject], _ state: inout State) {
        var set = SavedSet()
        for field in Field.ofSet { set[field] = old[field.name] }
        set.at = Date()
        set.revision = (state.currentSet?.revision ?? 0) + 1
        if copy[Field.timestamp.name] != nil, old[Field.timestamp.name] == nil { set.usedAt = Date() }
        if set.isEmpty {
            // It used the position up, or removed everything: so it is here.
            if let key = state.current, var was = state.sets[key] {
                for field in Field.ofSet where old[field.name] == nil { was[field] = nil }
                was.usedAt = Date()
                was.revision += 1
                state.sets[key] = was
            }
        } else {
            state.sets[Self.ownerless] = set
            state.current = Self.ownerless
        }
        generationCount += 1
        os_log(.default, log: logger, "🏷️ The saved position was written by an older build since: it has no owner")
    }

    // MARK: - Choosing the current set

    /// Main thread: asks the coordinator where the app is and applies the
    /// rule at the top. Anywhere else: nothing.
    private func settle(_ state: inout State) {
        guard Thread.isMainThread, !closed, let now = connection?() else { return }
        attached = now
        let reader = Self.reader(now)
        let book = self.book
        let here = Self.owner(of: reader, book: book)
        let was = state.current
        var moved = false

        // The server the store is in line with.
        if let server = settledFor {
            let decision = Self.decide(saved: server, reader: reader, book: book)
            if !decision.applies(to: reader) {
                moved = true
                settledFor = here
            } else if decision != .cannotTell, let here = here {
                if case .server = server, case .endpoint = here {} else { settledFor = here }
            }
        } else {
            settledFor = here
        }

        // What was written on a connection that is over stays where it is.
        if let log = provisional, log.epoch != now.epoch || !now.connected { provisional = nil }

        // A set with no owner is the first established server's.
        if let owner = now.owner, state.sets[Self.ownerless] != nil {
            move(Self.ownerless, to: self.key(for: owner, in: state), &state)
        }

        // The web port answered: what was written on this connection before
        // is that LMS's, wherever it went.
        if let log = provisional, let answered = now.answered {
            provisional = nil
            for key in log.before.keys.sorted() {
                let decision = Self.decide(saved: Owner(stored: key), reader: reader, book: book)
                if decision == .same || decision == .unknownOwner { continue }
                giveBack(log, key: key, to: Owner.server(answered), &state)
            }
        }

        // A set known by an address is the LMS's that the address turned out to be.
        for key in state.sets.keys.sorted() {
            guard let owner = Owner(stored: key) else { continue }
            switch Self.decide(saved: owner, reader: reader, book: book) {
            case .same:
                if case .endpoint = owner, let answered = reader.answered { move(key, to: Owner.server(answered).stored, &state) }
            case .other(let presumed) where presumed != owner:
                move(key, to: presumed.stored, &state)
            default:
                break
            }
        }
        state.sets = state.sets.filter { !$0.value.isEmpty }

        // The set of the server the app is on.
        var pick: (key: String, rank: Int, at: Date)?
        var undecided = false
        for (key, set) in state.sets {
            let decision = Self.decide(saved: Owner(stored: key), reader: reader, book: book)
            let rank: Int
            switch decision {
            case .same: rank = 4
            case .provisional: rank = 3
            case .unknownOwner: rank = 5   // only before a server is established: it is the newest there is
            case .cannotTell:
                guard decision.applies(to: reader) else {
                    if set.timestamp != nil { undecided = true }
                    continue
                }
                rank = 1
            case .other:
                continue
            }
            let candidate = (key, rank, set.at)
            if let best = pick {
                let better = (rank, key == was ? 1 : 0, set.at.timeIntervalSince1970, key)
                    > (best.rank, best.key == was ? 1 : 0, best.at.timeIntervalSince1970, best.key)
                if better { pick = candidate }
            } else {
                pick = candidate
            }
        }
        self.undecided = undecided
        state.current = pick?.key
        if was != nil, state.current != was { moved = true }
        if moved { generationCount += 1 }
        if state.current != was {
            if let was = was, let owner = Owner(stored: was) {
                os_log(.default, log: logger,
                       "🏷️ Saved position is for %{public}s, the app is on %{public}s → not used here, kept for that server",
                       owner.logDescription, here?.logDescription ?? "no server")
            }
            if let now = state.current, let owner = Owner(stored: now) {
                os_log(.default, log: logger, "🏷️ On %{public}s: its saved position is the one in use", owner.logDescription)
            }
        }

        // The oldest of the others go, never the set of a server in Settings.
        var keep: Set<String> = [state.current, here?.stored, now.owner?.stored].reduce(into: []) { if let key = $1 { $0.insert(key) } }
        for endpoint in now.configured {
            keep.insert(Owner.endpoint(endpoint).stored)
            if let identity = book.recorded(endpoint) { keep.insert(Owner.server(identity).stored) }
        }
        while state.sets.count - (state.current == nil ? 0 : 1) > Self.maxParked,
              let oldest = state.sets.filter({ !keep.contains($0.key) }).min(by: { ($0.value.at, $0.key) < ($1.value.at, $1.key) }) {
            state.sets[oldest.key] = nil
        }
    }

    /// The set at `from` is `to`'s: one set from here on (the later-written on top).
    private func move(_ from: String, to: String, _ state: inout State) {
        guard from != to, let set = state.sets[from] else { return }
        if let other = state.sets[to] {
            state.sets[to] = set.at <= other.at ? set.overlaid(by: other) : other.overlaid(by: set)
        } else {
            state.sets[to] = set
        }
        state.sets[from] = nil
        if state.current == from { state.current = to }
        if var log = provisional, let before = log.before.removeValue(forKey: from), log.before[to] == nil {
            log.before[to] = before
            log.revisionBefore[to] = log.revisionBefore.removeValue(forKey: from)
            log.usedAtBefore[to] = log.usedAtBefore.removeValue(forKey: from) ?? nil
            provisional = log
        }
    }

    /// The values noted in `log` for the set at `key` were written for
    /// `owner`: they move to its set, and the set at `key` is as it was.
    private func giveBack(_ log: Provisional, key: String, to owner: Owner, _ state: inout State) {
        guard let before = log.before[key] else { return }
        var set = state.sets[key] ?? SavedSet()
        var theirs = SavedSet()
        for (field, value) in before {
            theirs[field] = set[field]
            set[field] = value
        }
        if set.usedAt != (log.usedAtBefore[key] ?? nil) {
            // The position was used up on this connection: by that server.
            theirs.usedAt = set.usedAt
            set.usedAt = log.usedAtBefore[key] ?? nil
        }
        set.revision += 1
        theirs.at = Date()
        state.sets[key] = set
        let target = owner.stored
        guard target != key else { return }
        if !theirs.isEmpty || theirs.usedAt != nil {
            state.sets[target] = (state.sets[target] ?? SavedSet()).overlaid(by: theirs)
        }
        os_log(.default, log: logger,
               "🏷️ What was saved on this connection is %{public}s's, not %{public}s's: moved, and that one's is as it was",
               owner.logDescription, Owner(stored: key)?.logDescription ?? "nobody")
    }
}
