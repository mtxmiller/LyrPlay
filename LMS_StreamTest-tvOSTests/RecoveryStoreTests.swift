// File: RecoveryStoreTests.swift
// The saved playback position goes through RecoveryStore, which keeps one
// per server and exposes only the one of the server the app is on
// (bd LMS_StreamTest-92bz.3, parts 2 and 4 of 4).
import Foundation
import Testing
@testable import LMS_StreamTest_tvOS

@MainActor
struct RecoveryStoreTests {

    private static let lmsTest = ServerIdentity(uuid: "d71510ba-4436-4eaa-b612-c536c0fe77e9")!
    private static let lmsTest2 = ServerIdentity(uuid: "cbd154e6-251a-41fe-b584-e386ac870b80")!
    private static let address = ServerEndpoint(host: "192.168.1.8", webPort: 9010)
    private static let address2 = ServerEndpoint(host: "192.168.1.8", webPort: 9020)

    /// Where the app is, as the coordinator tells the store; changed during a test.
    private final class Where {
        var owner: RecoveryStore.Owner?
        var settings: ServerEndpoint?
        var connected = false
        var answered: ServerIdentity?
        var awaiting = false
        var epoch = 0
        var playback: RecoveryStore.Owner?

        /// The server at `address` spoke on a new connection; its web port has been asked.
        func connect(to address: ServerEndpoint) {
            epoch += 1
            owner = .endpoint(address)
            settings = address
            connected = true
            answered = nil
            awaiting = true
        }
        /// The web port answered.
        func answers(as identity: ServerIdentity) {
            answered = identity
            owner = .server(identity)
            awaiting = false
        }
        /// A 401, or no answer in time.
        func noAnswer() { awaiting = false }
        /// The connection is lost; the session stays its server's.
        func drop() {
            epoch += 1
            connected = false
            answered = nil
            awaiting = false
        }

        var connection: RecoveryStore.Connection {
            RecoveryStore.Connection(owner: owner, settings: settings, connected: connected, answered: answered,
                                     awaitingAnswer: awaiting, epoch: epoch, playback: playback)
        }
    }

    private let suiteName = "RecoveryStoreTests-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: suiteName)!
    }

    private func makeStore(_ place: Where) -> RecoveryStore {
        RecoveryStore(defaults: defaults, connection: { place.connection })
    }

    private var book: ServerIdentityStore { ServerIdentityStore(defaults: defaults) }

    /// On lms-test at `address`, verified and recorded, as a single-server user is.
    private func onLmsTest() -> (Where, RecoveryStore) {
        let place = Where()
        place.connect(to: Self.address)
        place.answers(as: Self.lmsTest)
        book.record(Self.lmsTest, for: Self.address)
        return (place, makeStore(place))
    }

    private static let savedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func save(_ store: RecoveryStore, index: Int, position: Double) {
        store.setIndex(index)
        store.setPosition(position)
        store.setTimestamp(Self.savedAt)
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Values: the same keys, types and defaults as the direct reads

    @Test func everyKeyRoundTripsWithItsOwner() {
        defer { cleanUp() }
        let owner = RecoveryStore.Owner.server(Self.lmsTest)
        let (_, store) = onLmsTest()

        store.setIndex(7)
        store.setPosition(123.45)
        store.setTimestamp(Self.savedAt)
        store.setIndexBumpedAt(1_800_000_123.5)

        #expect(store.index().value == 7)
        #expect(store.index().owner == owner)
        #expect(store.indexOrZero().value == 7)
        #expect(store.position().value == 123.45)
        #expect(store.position().owner == owner)
        #expect(store.hasTimestamp().value)
        #expect(store.indexBumpedAt().value == 1_800_000_123.5)
        let unit = store.resumeUnit()
        #expect(unit.index == 7)
        #expect(unit.position == 123.45)
        #expect(unit.hasTimestamp)
        #expect(unit.indexBumpedAt == 1_800_000_123.5)
        #expect(unit.owner == owner)
        #expect(store.parkedOwners.isEmpty)
    }

    @Test func valuesAreStoredUnderTheOldKeysWithTheOldTypes() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        store.setIndex(7)
        store.setPosition(123.45)
        store.setTimestamp(Self.savedAt)
        store.setIndexBumpedAt(1_800_000_123.5)

        // What a build without the store reads.
        #expect(defaults.object(forKey: "lyrplay_recovery_index") as? Int == 7)
        #expect(defaults.integer(forKey: "lyrplay_recovery_index") == 7)
        #expect(defaults.double(forKey: "lyrplay_recovery_position") == 123.45)
        #expect(defaults.object(forKey: "lyrplay_recovery_timestamp") as? Date == Self.savedAt)
        #expect(defaults.double(forKey: "lyrplay_recovery_index_bumped_at") == 1_800_000_123.5)
        #expect(defaults.string(forKey: "lyrplay_recovery_owner") == "uuid:d71510ba-4436-4eaa-b612-c536c0fe77e9")
    }

    @Test func nothingSavedReadsAsItAlwaysDid() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        #expect(store.index().value == nil)
        #expect(store.indexOrZero().value == 0)
        #expect(store.position().value == 0)
        #expect(store.hasTimestamp().value == false)
        #expect(store.indexBumpedAt().value == 0)
        #expect(store.index().owner == nil)
        #expect(store.resumeUnit().owner == nil)
    }

    private func saveAsAnOlderBuild() {
        defaults.set(3, forKey: "lyrplay_recovery_index")
        defaults.set(42.5, forKey: "lyrplay_recovery_position")
        defaults.set(Self.savedAt, forKey: "lyrplay_recovery_timestamp")
        defaults.set(1_800_000_000.0, forKey: "lyrplay_recovery_index_bumped_at")
    }

    @Test func valuesOfAnOlderBuildReadTheSameWithNoOwner() {
        defer { cleanUp() }
        saveAsAnOlderBuild()
        let (_, store) = onLmsTest()

        #expect(store.index().value == 3)
        #expect(store.index().owner == nil)
        #expect(store.indexOrZero().value == 3)
        #expect(store.position().value == 42.5)
        #expect(store.hasTimestamp().value)
        #expect(store.indexBumpedAt().value == 1_800_000_000.0)
    }

    /// The update itself: whatever an older build saved is used wherever the
    /// app connects first, as that build would have used it.
    @Test func aSetWithNoOwnerIsUsedOnWhateverServerTheAppIsOn() {
        defer { cleanUp() }
        saveAsAnOlderBuild()
        let place = Where()
        let store = makeStore(place)
        place.settings = Self.address2
        #expect(store.resumeUnit().hasTimestamp)
        place.connect(to: Self.address2)
        #expect(store.resumeUnit().hasTimestamp)
        place.noAnswer()
        #expect(store.resumeUnit().hasTimestamp)
        place.answers(as: Self.lmsTest2)
        let unit = store.resumeUnit()
        #expect(unit.index == 3)
        #expect(unit.position == 42.5)
        #expect(unit.owner == nil)
        #expect(store.parkedOwners.isEmpty)

        // It becomes this server's once every value in it was saved here.
        store.setPosition(50)
        #expect(store.resumeUnit().owner == nil)
        store.setIndex(4)
        store.setTimestamp(Date())
        #expect(store.resumeUnit().owner == .server(Self.lmsTest2))
    }

    @Test func aValueChangedBehindTheStoreMakesTheSetOneOfNoOwner() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        // A downgrade: the older build saves a position, on whatever server it is on.
        defaults.set(4, forKey: "lyrplay_recovery_index")
        defaults.set(17.0, forKey: "lyrplay_recovery_position")

        #expect(store.index().value == 4)
        #expect(store.index().owner == nil)
        #expect(store.position().value == 17.0)
        #expect(store.resumeUnit().owner == nil)
    }

    // MARK: - Owner

    @Test func theSessionOwnerIsTheServerOfTheLastEstablishedConnection() {
        var session = RecoveryStore.SessionOwner()
        #expect(session.owner == nil)                      // nothing connected in this launch: unknown

        session.connectionEstablished(to: Self.address)
        #expect(session.owner == .endpoint(Self.address))  // connected, not answered yet
        #expect(session.endpoint == Self.address)
        session.verified(Self.lmsTest, at: Self.address)
        #expect(session.owner == .server(Self.lmsTest))

        // The connection drops, reconnects fail, failover tries lms-test2 and
        // that fails too: nothing is established, nothing changes.
        #expect(session.owner == .server(Self.lmsTest))
        // A late identity reply for another address is not this session's.
        session.verified(Self.lmsTest2, at: Self.address2)
        #expect(session.owner == .server(Self.lmsTest))

        session.connectionEstablished(to: Self.address2)   // the failover connects
        #expect(session.owner == .endpoint(Self.address2))
        session.verified(Self.lmsTest2, at: Self.address2)
        #expect(session.owner == .server(Self.lmsTest2))

        session.connectionEstablished(to: nil)             // connected, nobody knows where to
        #expect(session.owner == nil)
        session.connectionEstablished(to: Self.address)
        session.ended()                                    // Reset All Settings
        #expect(session.owner == nil)
        session.verified(Self.lmsTest, at: Self.address)   // a reply after the reset
        #expect(session.owner == nil)
    }

    @Test func ownersSurviveTheirStoredForm() {
        let ipv6 = ServerEndpoint(host: "fe80::1", webPort: 9000)
        for owner in [RecoveryStore.Owner.server(Self.lmsTest), .endpoint(Self.address), .endpoint(ipv6)] {
            #expect(RecoveryStore.Owner(stored: owner.stored) == owner)
        }
        for bad in ["", "uuid:", "uuid:not-a-uuid", "endpoint:", "endpoint:nohost", "server:192.168.1.8:9010",
                    "settings:192.168.1.8:9010", "192.168.1.8:9010"] {
            #expect(RecoveryStore.Owner(stored: bad) == nil)
        }
    }

    @Test func onlyAHostNameOrAddressReachesTheLog() {
        func logged(_ host: String) -> String { ServerEndpoint(host: host, webPort: 9000).logDescription }
        // What a server address is.
        #expect(logged("192.168.1.8") == "192.168.1.8:9000")
        #expect(logged("Music-Box.local") == "music-box.local:9000")
        #expect(logged("fd00::8") == "fd00::8:9000")
        #expect(logged("[fe80::1%en0]") == "[fe80::1%en0]:9000")
        #expect(logged("::ffff:192.168.1.8") == "::ffff:192.168.1.8:9000")
        // A login: left out, the host stays.
        #expect(logged("alice:secret@server.example") == "server.example:9000")
        // Anything else the field was given: not shown at all.
        for pasted in ["host/path?token=secret", "http://host", "host?token=secret", "host name", "host#secret",
                       "alice:secret@", "alice:secret@host/path", "", "a%b", "[fe80::1", "fe80::1%en0/secret",
                       "hôst.example"] {
            #expect(logged(pasted) == "<invalid address>:9000", "\(pasted)")
        }
        let owner = RecoveryStore.Owner.endpoint(ServerEndpoint(host: "host/path?token=secret", webPort: 9000))
        #expect(owner.logDescription == "endpoint:<invalid address>:9000")
        #expect(RecoveryStore.Owner.endpoint(ServerEndpoint(host: "user:secret@host", webPort: 9000)).logDescription
                == "endpoint:host:9000")
        #expect(RecoveryStore.Owner.server(Self.lmsTest).logDescription == "uuid:d71510ba-4436-4eaa-b612-c536c0fe77e9")
    }

    @Test func removingEverythingLeavesNoKey() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        save(store, index: 7, position: 123.45)
        store.setIndexBumpedAt(1_800_000_000)
        defaults.set(Date(), forKey: "lyrplay_backgrounded_at")

        store.remove(.position, .timestamp)
        #expect(defaults.object(forKey: "lyrplay_recovery_position") == nil)
        #expect(defaults.object(forKey: "lyrplay_recovery_position_owner") == nil)
        #expect(defaults.object(forKey: "lyrplay_recovery_timestamp") == nil)
        #expect(defaults.object(forKey: "lyrplay_recovery_timestamp_owner") == nil)
        #expect(store.index().value == 7)                  // the index stays, with its owner
        #expect(store.index().owner == .server(Self.lmsTest))

        store.remove(.index, .indexBumpedAt, .backgroundedAt)
        for key in RecoveryStore.allDefaultsKeys {
            #expect(defaults.object(forKey: key) == nil, "\(key) is still there")
        }
    }

    @Test func theKeyListNamesEveryKeyTheStoreUses() {
        #expect(RecoveryStore.allDefaultsKeys == [
            "lyrplay_recovery_index", "lyrplay_recovery_position", "lyrplay_recovery_timestamp",
            "lyrplay_recovery_index_bumped_at", "lyrplay_backgrounded_at",
            "lyrplay_recovery_index_owner", "lyrplay_recovery_position_owner", "lyrplay_recovery_timestamp_owner",
            "lyrplay_recovery_index_bumped_at_owner",
            "lyrplay_recovery_owner", "lyrplay_recovery_parked",
        ])
    }

    @Test func resetAllSettingsRemovesEveryKeyOfTheStoreAndOfTheAddressBook() {
        #expect(SettingsManager.keysResetByResetAll.isSuperset(of: RecoveryStore.allDefaultsKeys))
        #expect(SettingsManager.keysResetByResetAll.isSuperset(of: ServerIdentityStore.allDefaultsKeys))
    }

    // MARK: - The rule (pure)

    @Test func whoseSetItIs() {
        let a = Self.lmsTest, b = Self.lmsTest2
        let here = Self.address, there = Self.address2
        typealias Reader = RecoveryStore.Reader
        typealias Decision = RecoveryStore.Decision
        func decide(_ saved: RecoveryStore.Owner?, _ reader: Reader,
                    recorded: [ServerEndpoint: ServerIdentity] = [:], conflicts: Set<ServerEndpoint> = []) -> Decision {
            RecoveryStore.decide(saved: saved, reader: reader,
                                 book: RecoveryStore.Book(recorded: { recorded[$0] }, inConflict: { conflicts.contains($0) }))
        }
        let offline = Reader(endpoint: here)
        let waiting = Reader(endpoint: here, connected: true, awaitingAnswer: true)
        let silent = Reader(endpoint: here, connected: true)               // a 401, or no answer in time
        func answered(_ identity: ServerIdentity) -> Reader { Reader(endpoint: here, connected: true, answered: identity) }

        // No owner: used anywhere.
        for reader in [offline, waiting, silent, answered(b)] {
            #expect(decide(nil, reader) == .unknownOwner)
            #expect(Decision.unknownOwner.applies(to: reader))
        }

        // The web port answered: only its own LMS's set, whatever is recorded.
        #expect(decide(.server(a), answered(a)) == .same)
        #expect(decide(.server(a), answered(b)) == .other(presumed: .server(a)))
        #expect(decide(.server(a), answered(b), recorded: [here: a]) == .other(presumed: .server(a)))
        #expect(decide(.endpoint(here), answered(a)) == .same)             // saved here before it answered
        #expect(decide(.endpoint(here), answered(a), recorded: [here: a]) == .same)
        // Saved at this address before it answered, and the address was A's: A's set, not B's.
        #expect(decide(.endpoint(here), answered(b), recorded: [here: a]) == .other(presumed: .server(a)))
        // Saved at another address: by what that address is recorded as.
        #expect(decide(.endpoint(there), answered(a), recorded: [there: a]) == .same)
        #expect(decide(.endpoint(there), answered(a), recorded: [there: b]) == .other(presumed: .server(b)))
        #expect(decide(.endpoint(there), answered(a)) == .cannotTell)
        #expect(decide(.endpoint(there), answered(a), recorded: [there: a], conflicts: [there]) == .cannotTell)

        // Not answered: by what is recorded for this address.
        for reader in [offline, waiting, silent] {
            #expect(decide(.server(a), reader, recorded: [here: a]) == .provisional)
            #expect(decide(.server(a), reader, recorded: [here: b]) == .other(presumed: .server(a)))
            #expect(decide(.server(a), reader) == .cannotTell)
            #expect(decide(.server(a), reader, recorded: [here: a], conflicts: [here]) == .cannotTell)
            #expect(decide(.endpoint(here), reader) == .provisional)       // the same address, nothing against it
            #expect(decide(.endpoint(here), reader, recorded: [here: a]) == .provisional)
            #expect(decide(.endpoint(here), reader, recorded: [here: a], conflicts: [here]) == .cannotTell)
            #expect(decide(.endpoint(there), reader, recorded: [here: a, there: a]) == .provisional)
            #expect(decide(.endpoint(there), reader, recorded: [here: a, there: b]) == .other(presumed: .server(b)))
            #expect(decide(.endpoint(there), reader, recorded: [here: a]) == .cannotTell)
            #expect(decide(.endpoint(there), reader) == .cannotTell)
        }

        // What "cannot tell" means: kept in place while nothing can be asked
        // or the answer is on its way, not used once a connection is up without one.
        #expect(Decision.cannotTell.applies(to: offline))
        #expect(Decision.cannotTell.applies(to: waiting))
        #expect(!Decision.cannotTell.applies(to: silent))
        #expect(!Decision.cannotTell.applies(to: answered(a)))
        for reader in [offline, waiting, silent, answered(a)] {
            #expect(Decision.same.applies(to: reader))
            #expect(Decision.provisional.applies(to: reader))
            #expect(!Decision.other(presumed: .server(a)).applies(to: reader))
        }

        // No server set at all: nothing to apply it to, nothing moves.
        #expect(decide(.server(a), Reader()) == .provisional)
    }

    // MARK: - One server (what must never get worse)

    @Test func aReconnectToTheSameServerKeepsTheSavedPosition() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        let generation = store.generation

        place.drop()
        #expect(store.resumeUnit().hasTimestamp)
        place.connect(to: Self.address)                    // the server spoke; its web port has not answered
        var unit = store.resumeUnit()
        #expect(unit.index == 3)
        #expect(unit.position == 42.5)
        #expect(unit.hasTimestamp)
        place.answers(as: Self.lmsTest)
        unit = store.resumeUnit()
        #expect(unit.index == 3)
        #expect(unit.position == 42.5)
        #expect(unit.owner == .server(Self.lmsTest))
        #expect(store.generation == generation)            // nothing in flight is void
        #expect(store.parkedOwners.isEmpty)
    }

    /// The identity request is slow, is refused (401 with the phone locked) or
    /// times out: the saved position is used as it always was.
    @Test func aWebPortThatDoesNotAnswerCostsASingleServerUserNothing() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        let generation = store.generation

        for _ in 0..<3 {
            place.drop()
            place.connect(to: Self.address)
            #expect(store.resumeUnit().hasTimestamp)       // slow: still asked
            place.noAnswer()                               // 401 or timeout
            let unit = store.resumeUnit()
            #expect(unit.index == 3)
            #expect(unit.position == 42.5)
            #expect(unit.hasTimestamp)
            store.setPosition(42.5)                        // the 1 Hz save goes on
            store.setTimestamp(Self.savedAt)
        }
        #expect(store.generation == generation)
        #expect(store.parkedOwners.isEmpty)
    }

    /// A server whose web port never answered (a password the app has no
    /// login for): saved and used by address.
    @Test func aServerThatNeverAnswersIsKnownByItsAddress() {
        defer { cleanUp() }
        let place = Where()
        let store = makeStore(place)
        place.connect(to: Self.address)
        place.noAnswer()
        save(store, index: 3, position: 42.5)
        #expect(store.resumeUnit().owner == .endpoint(Self.address))

        place.drop()
        place.connect(to: Self.address)
        place.noAnswer()
        #expect(store.resumeUnit().index == 3)
        #expect(store.resumeUnit().position == 42.5)

        // The day it answers, the set is that LMS's.
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().position == 42.5)
        #expect(store.resumeUnit().owner == .server(Self.lmsTest))
    }

    /// A launch: Settings name the server, nothing is connected yet.
    @Test func aLaunchReadsTheSavedPositionBeforeAnythingConnects() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        save(store, index: 3, position: 42.5)

        let launched = Where()
        launched.settings = Self.address
        let later = makeStore(launched)
        #expect(later.resumeUnit().index == 3)
        #expect(later.resumeUnit().hasTimestamp)
        launched.connect(to: Self.address)
        launched.answers(as: Self.lmsTest)
        #expect(later.resumeUnit().position == 42.5)
    }

    /// The same LMS at a second address (LAN and VPN), both recorded.
    @Test func aSecondAddressOfTheSameServerUsesTheSamePosition() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        book.record(Self.lmsTest, for: Self.address2)
        save(store, index: 3, position: 42.5)
        let generation = store.generation

        place.drop()
        place.settings = Self.address2
        #expect(store.resumeUnit().hasTimestamp)
        place.connect(to: Self.address2)
        place.noAnswer()
        #expect(store.resumeUnit().position == 42.5)
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().position == 42.5)
        #expect(store.generation == generation)
    }

    /// The limit of "not answered": an address nothing is recorded for, and a
    /// set saved for an LMS. It is not used while the web port is silent, and
    /// is back the moment it answers as that LMS.
    @Test func anUnknownAddressThatDoesNotAnswerWaitsForItsAnswer() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)

        place.drop()
        place.settings = Self.address2                     // same LMS, a new address
        #expect(store.resumeUnit().hasTimestamp)           // nothing can be asked: stays
        place.connect(to: Self.address2)
        #expect(store.resumeUnit().hasTimestamp)           // asked: stays while the answer is awaited
        place.noAnswer()
        #expect(!store.resumeUnit().hasTimestamp)
        #expect(store.parkedOwners == [.server(Self.lmsTest)])   // kept, not deleted
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().index == 3)
        #expect(store.resumeUnit().position == 42.5)
        #expect(store.parkedOwners.isEmpty)
    }

    // MARK: - Two servers

    @Test func anotherServerAtAnotherAddressDoesNotGetTheSavedPositionAndBothAreKept() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        let generation = store.generation

        // The user switches to lms-test2.
        place.drop()
        place.settings = Self.address2
        place.connect(to: Self.address2)
        place.answers(as: Self.lmsTest2)
        var unit = store.resumeUnit()
        #expect(unit.index == nil)
        #expect(unit.position == 0)
        #expect(!unit.hasTimestamp)
        #expect(store.index().value == nil)
        #expect(store.parkedOwners == [.server(Self.lmsTest)])
        #expect(store.generation != generation)            // what was in flight for lms-test is void
        book.record(Self.lmsTest2, for: Self.address2)

        save(store, index: 1, position: 10)                // lms-test2's own
        #expect(store.resumeUnit().owner == .server(Self.lmsTest2))

        // Back to lms-test: its position, as it was left.
        place.drop()
        place.settings = Self.address
        unit = store.resumeUnit()                          // before anything connects
        #expect(unit.index == 3)
        #expect(unit.position == 42.5)
        #expect(unit.hasTimestamp)
        #expect(store.parkedOwners == [.server(Self.lmsTest2)])
        place.connect(to: Self.address)
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().position == 42.5)

        // And lms-test2's is still its own.
        place.drop()
        place.settings = Self.address2
        place.connect(to: Self.address2)
        place.answers(as: Self.lmsTest2)
        #expect(store.resumeUnit().index == 1)
        #expect(store.resumeUnit().position == 10)
        #expect(store.parkedOwners == [.server(Self.lmsTest)])
    }

    @Test func anotherServerAtTheSameAddressDoesNotGetTheSavedPosition() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)

        // The address is another LMS's now (a new install, a reused IP).
        place.drop()
        place.connect(to: Self.address)
        #expect(store.resumeUnit().hasTimestamp)           // not known yet: as recorded
        #expect(book.noteAnswer(Self.lmsTest2, at: Self.address))
        place.answers(as: Self.lmsTest2)
        #expect(!store.resumeUnit().hasTimestamp)
        #expect(store.resumeUnit().index == nil)
        #expect(store.parkedOwners == [.server(Self.lmsTest)])

        save(store, index: 1, position: 10)
        // Offline at an address in conflict: what is live stays, nothing comes back unasked.
        place.drop()
        #expect(store.resumeUnit().position == 10)

        // The old LMS is back at the address.
        place.connect(to: Self.address)
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().index == 3)
        #expect(store.resumeUnit().position == 42.5)
        #expect(store.parkedOwners == [.server(Self.lmsTest2)])
    }

    /// The answer arrives after the saved position was read for a jump (the
    /// wait for it ran out) and shows another server.
    @Test func anAnswerThatArrivesAfterTheJumpWentOutLeavesTheOldServersPositionAlone() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)

        place.drop()
        place.connect(to: Self.address)
        place.noAnswer()
        let unit = store.resumeUnit()                      // the jump goes out with this
        #expect(unit.hasTimestamp)
        store.setPosition(44)                              // and the 1 Hz save runs on this connection
        store.setTimestamp(Self.savedAt.addingTimeInterval(60))

        #expect(book.noteAnswer(Self.lmsTest2, at: Self.address))
        place.answers(as: Self.lmsTest2)
        // The jump's bookkeeping is refused, and nothing of it is written here.
        #expect(!store.jumpLanded(at: 3, sentAt: Date().timeIntervalSince1970, generation: unit.generation))
        #expect(store.resumeUnit().index == nil)
        // What was saved on this connection is this server's.
        #expect(store.resumeUnit().position == 44)
        #expect(store.resumeUnit().owner == .server(Self.lmsTest2))
        #expect(store.parkedOwners == [.server(Self.lmsTest)])

        // lms-test's own position is as it was before this connection.
        place.drop()
        place.connect(to: Self.address)
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().index == 3)
        #expect(store.resumeUnit().position == 42.5)
    }

    @Test func aJumpThatLandedUsesUpThePositionAndKeepsTheIndex() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        let unit = store.resumeUnit()
        #expect(store.jumpLanded(at: 3, sentAt: Date().timeIntervalSince1970, generation: unit.generation))
        #expect(store.index().value == 3)
        #expect(store.index().owner == .server(Self.lmsTest))
        #expect(!store.hasTimestamp().value)
        #expect(store.position().value == 0)

        // A track boundary since the jump went out wins.
        save(store, index: 3, position: 42.5)
        store.setIndex(4)
        store.setIndexBumpedAt(Date().timeIntervalSince1970)
        #expect(store.jumpLanded(at: 3, sentAt: Date().timeIntervalSince1970 - 5, generation: store.generation))
        #expect(store.index().value == 4)
    }

    // MARK: - Writes carry their owner

    /// Runs `work` on another thread and waits for it.
    private func offMain(_ work: @escaping () -> Void) -> Bool {
        final class Result { var wasOnMain = true }
        let result = Result()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            result.wasOnMain = Thread.isMainThread
            work()
            done.signal()
        }
        done.wait()
        return !result.wasOnMain
    }

    @Test func aReplyThatLandsAfterASwitchSavesForTheServerItWasAskedOn() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        // The position save is sent on lms-test: the owner is taken then, on main.
        let owner = store.ownerNow()
        // The user switches to lms-test2; it connects and answers, and main reads there.
        place.drop()
        place.settings = Self.address2
        place.connect(to: Self.address2)
        place.answers(as: Self.lmsTest2)
        _ = store.index()

        // lms-test's reply lands, on a URLSession thread, as the save's reply does.
        let reply = {
            store.setIndex(4, owner: owner)
            store.setPosition(88.25, owner: owner)
            store.setTimestamp(Self.savedAt, owner: owner)
        }
        #expect(offMain(reply))

        // Nothing of it on lms-test2 (which has saved nothing yet, or has):
        #expect(store.resumeUnit().index == nil)
        #expect(!store.resumeUnit().hasTimestamp)
        #expect(store.parkedOwners == [.server(Self.lmsTest)])
        save(store, index: 1, position: 10)
        #expect(offMain(reply))
        #expect(store.resumeUnit().index == 1)
        #expect(store.resumeUnit().position == 10)

        // It is lms-test's.
        place.drop()
        place.settings = Self.address
        place.connect(to: Self.address)
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().index == 4)
        #expect(store.resumeUnit().position == 88.25)
    }

    @Test func aWriteFromAnotherThreadWithoutAnOwnerJoinsTheLiveSet() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        save(store, index: 3, position: 42.5)

        final class Taken { var owner: RecoveryStore.OwnerAtStart? }
        let taken = Taken()
        let work = {
            store.setIndex(9)                  // nobody said for which server
            taken.owner = store.ownerNow()     // and it cannot be asked here
            store.setPosition(50, owner: taken.owner)
        }
        #expect(offMain(work))

        #expect(taken.owner?.owner == nil)
        #expect(store.index().value == 9)
        #expect(store.position().value == 50)
        #expect(store.resumeUnit().owner == .server(Self.lmsTest))
        #expect(store.parkedOwners.isEmpty)
    }

    /// After a switch the old server's song plays on to its end: its
    /// position is that server's, the index the new server's.
    @Test func aPositionIsSavedForTheServerWhoseAudioPlays() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        place.drop()
        place.settings = Self.address2
        place.connect(to: Self.address2)
        place.answers(as: Self.lmsTest2)
        place.playback = .server(Self.lmsTest)

        store.setIndex(1)                                  // lms-test2's queue
        store.setPosition(60)                              // lms-test's song, still playing
        store.setTimestamp(Self.savedAt.addingTimeInterval(60))
        #expect(store.resumeUnit().index == 1)
        #expect(store.resumeUnit().position == 0)
        #expect(!store.resumeUnit().hasTimestamp)

        place.playback = nil                               // lms-test2's own stream started
        store.setPosition(5)
        #expect(store.resumeUnit().position == 5)

        place.drop()
        place.settings = Self.address
        place.connect(to: Self.address)
        place.answers(as: Self.lmsTest)
        #expect(store.resumeUnit().index == 3)
        #expect(store.resumeUnit().position == 60)
        #expect(store.resumeUnit().hasTimestamp)
    }

    @Test func atMostEightOtherServersAreKept() {
        defer { cleanUp() }
        let (_, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        for number in 0..<12 {
            let other = ServerIdentity(uuid: String(format: "00000000-0000-4000-8000-%012d", number))!
            store.setPosition(Double(number), owner: RecoveryStore.OwnerAtStart(owner: .server(other)))
        }
        #expect(store.parkedOwners.count == RecoveryStore.maxParked)
        #expect(store.resumeUnit().position == 42.5)       // the live set is not one of them
    }

    // MARK: - Reset All Settings

    @Test func nothingIsWrittenBetweenAResetAndTheNextConnect() {
        defer { cleanUp() }
        let (place, store) = onLmsTest()
        save(store, index: 3, position: 42.5)
        let before = store.resumeUnit()
        let owner = store.ownerNow()

        store.close()
        for key in RecoveryStore.allDefaultsKeys { defaults.removeObject(forKey: key) }   // what the reset does
        place.owner = nil
        place.settings = nil
        place.connected = false
        place.answered = nil

        store.setIndex(5)
        store.setPosition(77)
        store.setTimestamp(Date())
        store.setIndexBumpedAt(1)
        let late = { store.setPosition(88, owner: owner) }
        #expect(offMain(late))
        #expect(!store.jumpLanded(at: 3, sentAt: 0, generation: before.generation))
        for key in RecoveryStore.allDefaultsKeys {
            #expect(defaults.object(forKey: key) == nil, "\(key) was written after the reset")
        }
        #expect(!store.isOpen)
        #expect(store.generation != before.generation)

        store.open()
        place.connect(to: Self.address)
        store.setPosition(12)
        #expect(store.position().value == 12)
    }

    // MARK: - Nothing else touches the keys

    /// Reads the app's Swift sources (the simulator sees the Mac's files):
    /// the recovery keys, as text or through the store's constants, appear
    /// in RecoveryStore.swift only.
    @Test func noSourceOutsideTheStoreTouchesTheRecoveryKeys() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let forbidden = try [
            #""lyrplay_recovery"#,                 // a key written out (any of them, owners too)
            #""lyrplay_backgrounded"#,
            #"RecoveryStore\.\w+Key\b"#,           // a key through the store's constants
            #"\.(ownerKey|key)\b.*RecoveryStore|RecoveryStore.*\.(ownerKey|key)\b"#,   // or through its fields
        ].map { try NSRegularExpression(pattern: $0) }

        var filesRead = 0
        var storeSeen = false
        var offences: [String] = []
        for folder in ["LMS_StreamTest", "LMS_StreamTest-tvOS"] {
            let directory = root.appendingPathComponent(folder)
            guard let names = FileManager.default.enumerator(atPath: directory.path) else { continue }
            for case let name as String in names where name.hasSuffix(".swift") {
                guard let source = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) else { continue }
                filesRead += 1
                if name == "RecoveryStore.swift" {
                    storeSeen = true
                    continue
                }
                for (number, line) in source.components(separatedBy: "\n").enumerated() {
                    let range = NSRange(line.startIndex..., in: line)
                    if forbidden.contains(where: { $0.firstMatch(in: line, range: range) != nil }) {
                        offences.append("\(folder)/\(name):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }
        #expect(filesRead > 40, "the app's sources are not at \(root.path)")
        #expect(storeSeen)
        #expect(offences.isEmpty, "direct access to a recovery key: \(offences.joined(separator: "\n"))")
    }
}
