// File: RecoveryStore.swift
// The saved playback position, per server (bd LMS_StreamTest-92bz.3, part 4 of 4).
//
// The only place the `lyrplay_recovery_*` keys are read, written or removed.
//
// What is saved is a SET: playlist index, seconds into the track, when it
// was saved, and when a track boundary last moved the index. A set belongs
// to one server (its `Owner`) and is used, kept and moved as one unit.
//
// THE LIVE SET is the one in the keys older builds used (same keys, value
// types and meaning of a missing value, so an install updated over an older
// build finds its saved position and an older build finds this one's). It
// is the set of the server the app is on now. Everything that reads the
// store reads the live set.
//
// PARKED SETS are the sets of other servers (`lyrplay_recovery_parked`,
// one per owner, at most `maxParked`). Nothing reads them. A set is parked,
// never deleted, when the app turns out to be on another server than the
// one it was saved for, and it becomes the live set again when the app is
// back on its server. Only Reset All Settings removes them.
//
// THE RULE (`decide`), for a set saved for S and the server the app is on:
//   - the web port of the current connection has answered as an LMS:
//       S is that LMS → the set is this server's;
//       S is another LMS → parked.
//   - it has not answered (not asked yet, a 401, no reply, no connection):
//       the address is recorded (ServerIdentityStore) as S, or S is this
//       same address and no other LMS has answered there → used, as builds
//       before this did (a slow or refused identity request never costs a
//       single-server user the resume);
//       the address is recorded as another LMS → parked;
//       nothing is known either way → kept where it is while there is no
//       connection or the answer is still awaited (`awaitingAnswer`),
//       parked once a connection is up and the wait is over.
//   - a set with no owner (saved by a build that recorded none) is used
//     wherever the app is: it cannot be told whose it is.
// When the identity arrives later and the parked set is this server's
// after all, it comes back, unless a newer position has been saved here.
//
// WRITES carry an owner too: the session's server, or for a position the
// server whose audio is playing (`Connection.playback`), or the one taken
// when the operation started (`ownerNow()`, for a reply that writes later
// or on another thread). A write whose owner is not the live set's server
// goes to that owner's parked set: a late reply never lands in another
// server's set.
//
// `generation` counts the times the server changed under the store. An
// operation that reads the set and acts later (a jump's reply) keeps the
// generation and does nothing to the store if it has moved on.
//
// After Reset All Settings nothing is written until the next connect
// (`close()` / `open()`).
//
// Any thread may read and write; the session is known on the main thread
// only, so the live set is brought in line there (`settle`), before each
// read or write on main.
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

    /// The live set's owner ("uuid:…" / "endpoint:…").
    private static let liveOwnerKey = "lyrplay_recovery_owner"
    /// Owner → its set, for the servers the app is not on.
    private static let parkedKey = "lyrplay_recovery_parked"
    static let maxParked = 8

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

        /// Where the record of the value this build wrote is kept; nil for the key that is never written.
        fileprivate var ownerKey: String? {
            switch self {
            case .index: return RecoveryStore.indexOwnerKey
            case .position: return RecoveryStore.positionOwnerKey
            case .timestamp: return RecoveryStore.timestampOwnerKey
            case .indexBumpedAt: return RecoveryStore.indexBumpedAtOwnerKey
            case .backgroundedAt: return nil
            }
        }

        /// The key of the value in a parked set.
        fileprivate var parkedName: String? {
            switch self {
            case .index: return "index"
            case .position: return "position"
            case .timestamp: return "timestamp"
            case .indexBumpedAt: return "bumpedAt"
            case .backgroundedAt: return nil
            }
        }

        /// The fields of a set.
        fileprivate static let ofSet: [Field] = [.index, .position, .timestamp, .indexBumpedAt]
        /// The ones that say where to resume: with none of them there is no set.
        fileprivate static let ofResume: [Field] = [.index, .position, .timestamp]
    }

    /// Every UserDefaults key this store uses.
    static let allDefaultsKeys = Set(Field.allCases.flatMap { [$0.key, $0.ownerKey].compactMap { $0 } })
        .union([liveOwnerKey, parkedKey])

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
    }

    /// The owner taken when an operation started, for its later writes.
    struct OwnerAtStart {
        let owner: Owner?
    }

    /// A value of the live set and the server the set was saved for. `owner`
    /// is nil when it is unknown: saved by a build that recorded none.
    struct Owned<Value> {
        let value: Value
        let owner: Owner?
    }

    /// The live set, read in one piece.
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

    // MARK: - State

    private let defaults: UserDefaults
    private let aliases: ServerIdentityStore
    private let logger = OSLog(subsystem: "com.lmsstream", category: "RecoveryStore")
    private let lock = NSRecursiveLock()
    /// What the coordinator knows now. Called on the main thread only; set once, on main.
    var connection: (() -> Connection)?
    /// What `connection()` said when the live set was last brought in line.
    private var attached: Connection?
    /// The server the store is in line with.
    private var settledFor: Owner?
    private var generationCount = 0
    /// Reset All Settings: no write until the next connect.
    private var closed = false
    /// The live set as it was when the current connection came up, while
    /// its web port has not answered: if the answer shows another server,
    /// THIS is what is parked, and what was written since stays.
    private var beforeAnswer: (epoch: Int, set: [Field: Any], owner: Owner)?

    init(defaults: UserDefaults, connection: (() -> Connection)? = nil) {
        self.defaults = defaults
        self.aliases = ServerIdentityStore(defaults: defaults)
        self.connection = connection
    }

    private var book: Book {
        Book(recorded: { [aliases] in aliases.identity(for: $0) }, inConflict: { [aliases] in aliases.inConflict($0) })
    }

    /// Counts the times the server changed under the store (and resets).
    /// On the main thread the live set is brought in line first.
    var generation: Int {
        settle()
        lock.lock(); defer { lock.unlock() }
        return generationCount
    }

    /// The session's owner now, for the writes of an operation that
    /// finishes later or on another thread. Take it on the main thread, when
    /// the operation starts; taken anywhere else it is unknown.
    func ownerNow() -> OwnerAtStart {
        OwnerAtStart(owner: Thread.isMainThread ? connection?().owner : nil)
    }

    /// The same for a playback position: the server whose audio is playing.
    func positionOwnerNow() -> OwnerAtStart {
        guard Thread.isMainThread, let now = connection?() else { return OwnerAtStart(owner: nil) }
        return OwnerAtStart(owner: now.playback ?? now.owner)
    }

    // MARK: - Reset All Settings

    /// Nothing is written from now until `open()`; what is in flight is void.
    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
        attached = nil
        settledFor = nil
        beforeAnswer = nil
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
        read { $0.object(forKey: Self.indexKey) as? Int }
    }

    /// 0 when no index is saved.
    func indexOrZero() -> Owned<Int> {
        read { $0.integer(forKey: Self.indexKey) }
    }

    /// 0 when no position is saved.
    func position() -> Owned<Double> {
        read { $0.double(forKey: Self.positionKey) }
    }

    /// Whether there is anything to resume.
    func hasTimestamp() -> Owned<Bool> {
        read { $0.object(forKey: Self.timestampKey) != nil }
    }

    /// 0 when no boundary has moved the index.
    func indexBumpedAt() -> Owned<Double> {
        read { $0.double(forKey: Self.indexBumpedAtKey) }
    }

    /// The whole live set, read at once.
    func resumeUnit() -> ResumeUnit {
        settle()
        lock.lock(); defer { lock.unlock() }
        return ResumeUnit(index: defaults.object(forKey: Self.indexKey) as? Int,
                          position: defaults.double(forKey: Self.positionKey),
                          hasTimestamp: defaults.object(forKey: Self.timestampKey) != nil,
                          indexBumpedAt: defaults.double(forKey: Self.indexBumpedAtKey),
                          owner: liveOwner(of: liveSet()),
                          generation: generationCount)
    }

    /// The owners that have a parked set (tests, logs).
    var parkedOwners: [Owner] {
        lock.lock(); defer { lock.unlock() }
        return parkedSets.keys.sorted().compactMap(Owner.init(stored:))
    }

    // MARK: - Writes

    // `owner`: the one taken when the operation started (`ownerNow()`).
    // Without it: the session's server at this moment (for a position, the
    // server whose audio plays), which only the main thread knows. With no
    // owner known, the value joins the live set as it is.

    func setIndex(_ index: Int, owner: OwnerAtStart? = nil) { write(.index, index, owner) }
    func setPosition(_ seconds: Double, owner: OwnerAtStart? = nil) { write(.position, seconds, owner) }
    func setTimestamp(_ date: Date, owner: OwnerAtStart? = nil) { write(.timestamp, date, owner) }
    func setIndexBumpedAt(_ secondsSince1970: Double, owner: OwnerAtStart? = nil) { write(.indexBumpedAt, secondsSince1970, owner) }

    /// Removes values of the live set.
    func remove(_ fields: Field...) {
        settle()
        lock.lock(); defer { lock.unlock() }
        removeLive(fields)
    }

    /// A recovery jump to `index`, sent at `sentAt` for the set read at
    /// `generation`, was accepted: the position is used up, the index is
    /// where the server now is (unless a track boundary moved it since).
    /// False, and nothing changes, if the server changed meanwhile.
    @discardableResult
    func jumpLanded(at index: Int, sentAt: Double, generation: Int) -> Bool {
        settle()
        lock.lock(); defer { lock.unlock() }
        guard !closed, generation == generationCount else { return false }
        if defaults.double(forKey: Self.indexBumpedAtKey) < sentAt {
            let set = liveSet()
            let owner = liveOwner(of: set)
            writeLive(.index, index, owner: owner ?? attached?.owner, hadSet: !set.isEmpty, setOwnerKnown: owner != nil)
        }
        removeLive([.position, .timestamp])
        return true
    }

    // MARK: - One read path, one write path

    private func read<Value>(_ value: (UserDefaults) -> Value) -> Owned<Value> {
        settle()
        lock.lock(); defer { lock.unlock() }
        return Owned(value: value(defaults), owner: liveOwner(of: liveSet()))
    }

    private func write(_ field: Field, _ value: Any, _ atStart: OwnerAtStart?) {
        settle()
        let isPosition = field == .position || field == .timestamp
        let writer = (atStart ?? (isPosition ? positionOwnerNow() : ownerNow())).owner
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        let set = liveSet()
        let owner = liveOwner(of: set)
        // With nothing live, the live set would be this write's: only if it is
        // for the server the store is in line with.
        let liveFor = owner ?? (set.isEmpty ? settledFor : nil)
        if let writer = writer, let liveFor = liveFor, !sameServer(writer, liveFor) {
            // Not the server the live set is for: it goes to its own set.
            guard let name = field.parkedName else { return }
            var parked = parkedSets
            var its = parked[writer.stored] ?? [:]
            its[name] = value
            its["at"] = Date()
            parked[writer.stored] = its
            save(parked)
            return
        }
        writeLive(field, value, owner: writer ?? owner, hadSet: !set.isEmpty, setOwnerKnown: owner != nil)
        if let writer = writer, case .server = writer, case .endpoint? = owner {
            defaults.set(writer.stored, forKey: Self.liveOwnerKey)  // the address has answered since
        }
    }

    // Everything below: call with the lock held.

    /// The values of the live set that are there.
    private func liveSet() -> [Field: Any] {
        var set: [Field: Any] = [:]
        for field in Field.ofSet {
            if let value = defaults.object(forKey: field.key) { set[field] = value }
        }
        // A boundary time alone is no set.
        return Field.ofResume.contains(where: { set[$0] != nil }) ? set : [:]
    }

    /// The live set's owner. Unknown (nil) unless every value that says
    /// where to resume was written by this store: a value an older build
    /// wrote since makes the whole set one of unknown owner.
    private func liveOwner(of set: [Field: Any]) -> Owner? {
        var written: [Owner] = []
        for field in Field.ofResume where set[field] != nil {
            guard let owner = recordedOwner(of: field) else { return nil }
            written.append(owner)
        }
        guard let first = written.first else { return nil }
        if let text = defaults.string(forKey: Self.liveOwnerKey) { return Owner(stored: text) }
        // Saved by the builds of parts 2 and 3, which kept an owner per value.
        return written.allSatisfy { $0 == first } ? first : nil
    }

    private func recordedOwner(of field: Field) -> Owner? {
        guard let ownerKey = field.ownerKey,
              let record = defaults.dictionary(forKey: ownerKey),
              let text = record["owner"] as? String,
              let ownedValue = record["value"] as? NSObject,
              let value = defaults.object(forKey: field.key) as? NSObject,
              ownedValue.isEqual(value) else { return nil }
        return Owner(stored: text)
    }

    /// `hadSet`: the live set had values before this one; `setOwnerKnown`: and an owner.
    private func writeLive(_ field: Field, _ value: Any, owner: Owner?, hadSet: Bool, setOwnerKnown: Bool) {
        defaults.set(value, forKey: field.key)
        guard let ownerKey = field.ownerKey else { return }
        if let owner = owner {
            // With the value it is the record of: a value an older build (or
            // anything else) writes afterwards is not this store's.
            defaults.set(["owner": owner.stored, "value": value], forKey: ownerKey)
        } else {
            defaults.removeObject(forKey: ownerKey)
        }
        if !hadSet, Field.ofResume.contains(field) {
            // The first value of a new set names its owner.
            if let owner = owner {
                defaults.set(owner.stored, forKey: Self.liveOwnerKey)
            } else {
                defaults.removeObject(forKey: Self.liveOwnerKey)
            }
        } else if hadSet, !setOwnerKnown {
            // A set of unknown owner stays one until every value in it was
            // written here: an owner named earlier must not come back for it.
            defaults.removeObject(forKey: Self.liveOwnerKey)
        }
    }

    private func removeLive(_ fields: [Field]) {
        for field in fields {
            defaults.removeObject(forKey: field.key)
            if let ownerKey = field.ownerKey { defaults.removeObject(forKey: ownerKey) }
        }
        if liveSet().isEmpty { defaults.removeObject(forKey: Self.liveOwnerKey) }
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

    private var parkedSets: [String: [String: Any]] {
        (defaults.dictionary(forKey: Self.parkedKey) ?? [:]).compactMapValues { $0 as? [String: Any] }
    }

    private func save(_ parked: [String: [String: Any]]) {
        var parked = parked
        // The oldest go first; a set that says nothing about when is the oldest.
        while parked.count > Self.maxParked,
              let oldest = parked.min(by: { ($0.value["at"] as? Date ?? .distantPast) < ($1.value["at"] as? Date ?? .distantPast) }) {
            parked[oldest.key] = nil
        }
        if parked.isEmpty {
            defaults.removeObject(forKey: Self.parkedKey)
        } else {
            defaults.set(parked, forKey: Self.parkedKey)
        }
    }

    // MARK: - Bringing the live set in line with the server the app is on

    /// Main thread: asks the coordinator where the app is and, if that
    /// changed, applies the rule at the top. Anywhere else: nothing.
    private func settle() {
        guard Thread.isMainThread, let now = connection?() else { return }
        lock.lock(); defer { lock.unlock() }
        guard !closed, now != attached else { return }
        attached = now
        let reader = Reader(endpoint: now.settings, connected: now.connected, answered: now.answered,
                            awaitingAnswer: now.awaitingAnswer)
        let book = self.book
        let here = Self.owner(of: reader, book: book)
        if let kept = beforeAnswer, kept.epoch != now.epoch || !now.connected { beforeAnswer = nil }
        var moved = false

        // The server the store is in line with.
        if let was = settledFor {
            let decision = Self.decide(saved: was, reader: reader, book: book)
            if !decision.applies(to: reader) {
                moved = true
                settledFor = here
            } else if decision != .cannotTell, let here = here {
                if case .server = was, case .endpoint = here {} else { settledFor = here }
            }
        } else {
            settledFor = here
        }

        // The live set.
        let set = liveSet()
        if !set.isEmpty, let owner = liveOwner(of: set) {
            let decision = Self.decide(saved: owner, reader: reader, book: book)
            if decision.applies(to: reader) {
                if decision == .same {
                    beforeAnswer = nil
                    if case .endpoint = owner, let answered = reader.answered {
                        defaults.set(Owner.server(answered).stored, forKey: Self.liveOwnerKey)
                    }
                } else if now.connected, reader.answered == nil, beforeAnswer == nil {
                    beforeAnswer = (now.epoch, set, owner)
                }
            } else {
                var keepAs = owner
                if case .other(let presumed) = decision { keepAs = presumed }
                park(set, as: keepAs, newOwner: here)
                moved = true
                os_log(.default, log: logger,
                       "🏷️ Saved position is for %{public}s, the app is on %{public}s → not used here, kept for that server",
                       keepAs.logDescription, here?.logDescription ?? "no server")
            }
        }

        restore(for: reader, book: book)
        if moved { generationCount += 1 }
    }

    /// Moves the live set to `owner`'s parked set. With a copy from before
    /// the connection's answer, that copy is what is parked and the values
    /// written since stay, as the new server's.
    private func park(_ set: [Field: Any], as owner: Owner, newOwner: Owner?) {
        let old = beforeAnswer?.set ?? set
        var its: [String: Any] = ["at": Date()]
        for (field, value) in old {
            if let name = field.parkedName { its[name] = value }
        }
        var parked = parkedSets
        parked[owner.stored] = its
        save(parked)

        var kept = false
        for field in Field.ofSet {
            guard let now = set[field] as? NSObject else { continue }
            var writtenSince = false
            if beforeAnswer != nil {
                writtenSince = !((old[field] as? NSObject).map { $0.isEqual(now) } ?? false)
            }
            if writtenSince {
                // Written on this connection: the new server's.
                if let ownerKey = field.ownerKey, let newOwner = newOwner {
                    defaults.set(["owner": newOwner.stored, "value": now], forKey: ownerKey)
                }
                kept = kept || Field.ofResume.contains(field)
            } else {
                defaults.removeObject(forKey: field.key)
                if let ownerKey = field.ownerKey { defaults.removeObject(forKey: ownerKey) }
            }
        }
        if kept, let newOwner = newOwner {
            defaults.set(newOwner.stored, forKey: Self.liveOwnerKey)
        } else {
            defaults.removeObject(forKey: Self.liveOwnerKey)
        }
        if liveSet().isEmpty {
            // A boundary time with nothing to resume says nothing.
            removeLive([.indexBumpedAt])
        }
        beforeAnswer = nil
    }

    /// The parked set of the server the app is on becomes the live set,
    /// unless a position has been saved here since (then it is out of date
    /// and goes, once the web port has answered as its server).
    private func restore(for reader: Reader, book: Book) {
        var parked = parkedSets
        guard !parked.isEmpty else { return }
        var certain: [String] = []
        var usable: [(key: String, owner: Owner, certain: Bool, at: Date)] = []
        for (key, its) in parked {
            guard let owner = Owner(stored: key) else { continue }
            let decision = Self.decide(saved: owner, reader: reader, book: book)
            guard decision == .same || decision == .provisional else { continue }
            if decision == .same { certain.append(key) }
            usable.append((key, owner, decision == .same, its["at"] as? Date ?? .distantPast))
        }
        guard let pick = usable.max(by: { ($0.certain ? 1 : 0, $0.at) < ($1.certain ? 1 : 0, $1.at) }) else { return }
        let set = liveSet()
        if set[.position] == nil && set[.timestamp] == nil {
            // The live set, if there is one, must be this server's too.
            if !set.isEmpty {
                guard let owner = liveOwner(of: set), sameServer(owner, pick.owner) else { return }
            }
            let its = parked[pick.key] ?? [:]
            var owner = pick.owner
            if let answered = reader.answered, pick.certain { owner = .server(answered) }
            for field in Field.ofSet {
                guard let name = field.parkedName else { continue }
                if let value = its[name] {
                    defaults.set(value, forKey: field.key)
                    if let ownerKey = field.ownerKey { defaults.set(["owner": owner.stored, "value": value], forKey: ownerKey) }
                }
                // A value the parked set lacks stays as it is live (this server's index after a jump).
            }
            if liveSet().isEmpty {
                defaults.removeObject(forKey: Self.liveOwnerKey)
            } else {
                defaults.set(owner.stored, forKey: Self.liveOwnerKey)
                os_log(.default, log: logger, "🏷️ Back on %{public}s: its saved position is in use again", owner.logDescription)
            }
            parked[pick.key] = nil
            certain.removeAll { $0 == pick.key }
        }
        // Whatever else is parked for this very server is older than what is live.
        if let owner = liveOwner(of: liveSet()) {
            for key in certain where Owner(stored: key).map({ sameServer($0, owner) }) ?? false {
                parked[key] = nil
            }
        }
        save(parked)
    }
}
