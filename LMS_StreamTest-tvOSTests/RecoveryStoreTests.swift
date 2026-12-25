// File: RecoveryStoreTests.swift
// The saved playback position goes through RecoveryStore, which records the
// server each value was saved for (bd LMS_StreamTest-92bz.3, part 2 of 4).
import Foundation
import Testing
@testable import LMS_StreamTest_tvOS

@MainActor
struct RecoveryStoreTests {

    private static let lmsTest = ServerIdentity(uuid: "d71510ba-4436-4eaa-b612-c536c0fe77e9")!
    private static let lmsTest2 = ServerIdentity(uuid: "cbd154e6-251a-41fe-b584-e386ac870b80")!
    private static let address = ServerEndpoint(host: "192.168.1.8", webPort: 9010)
    private static let address2 = ServerEndpoint(host: "192.168.1.8", webPort: 9020)

    /// The owner the store is given, changeable during a test.
    private final class Connection {
        var owner: RecoveryStore.Owner?
        init(_ owner: RecoveryStore.Owner?) { self.owner = owner }
    }

    private let suiteName = "RecoveryStoreTests-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: suiteName)!
    }

    private func makeStore(_ connection: Connection) -> RecoveryStore {
        RecoveryStore(defaults: defaults, ownerProvider: { connection.owner })
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Values: the same keys, types and defaults as the direct reads

    @Test func everyKeyRoundTripsWithItsOwner() {
        defer { cleanUp() }
        let owner = RecoveryStore.Owner.server(Self.lmsTest)
        let store = makeStore(Connection(owner))
        let saved = Date(timeIntervalSince1970: 1_800_000_000)

        store.setIndex(7)
        store.setPosition(123.45)
        store.setTimestamp(saved)
        store.setIndexBumpedAt(1_800_000_123.5)

        #expect(store.index().value == 7)
        #expect(store.index().owner == owner)
        #expect(store.indexOrZero().value == 7)
        #expect(store.indexOrZero().owner == owner)
        #expect(store.position().value == 123.45)
        #expect(store.position().owner == owner)
        #expect(store.hasTimestamp().value)
        #expect(store.hasTimestamp().owner == owner)
        #expect(store.indexBumpedAt().value == 1_800_000_123.5)
        #expect(store.indexBumpedAt().owner == owner)
        #expect(store.ownerMismatchesLogged == 0)
    }

    @Test func valuesAreStoredUnderTheOldKeysWithTheOldTypes() {
        defer { cleanUp() }
        let store = makeStore(Connection(.server(Self.lmsTest)))
        let saved = Date(timeIntervalSince1970: 1_800_000_000)
        store.setIndex(7)
        store.setPosition(123.45)
        store.setTimestamp(saved)
        store.setIndexBumpedAt(1_800_000_123.5)

        // What a build without the store reads.
        #expect(defaults.object(forKey: "lyrplay_recovery_index") as? Int == 7)
        #expect(defaults.integer(forKey: "lyrplay_recovery_index") == 7)
        #expect(defaults.double(forKey: "lyrplay_recovery_position") == 123.45)
        #expect(defaults.object(forKey: "lyrplay_recovery_timestamp") as? Date == saved)
        #expect(defaults.double(forKey: "lyrplay_recovery_index_bumped_at") == 1_800_000_123.5)
    }

    @Test func nothingSavedReadsAsItAlwaysDid() {
        defer { cleanUp() }
        let store = makeStore(Connection(.server(Self.lmsTest)))
        #expect(store.index().value == nil)
        #expect(store.indexOrZero().value == 0)
        #expect(store.position().value == 0)
        #expect(store.hasTimestamp().value == false)
        #expect(store.indexBumpedAt().value == 0)
        #expect(store.index().owner == nil)
        #expect(store.ownerMismatchesLogged == 0)  // nothing saved: nothing to refuse
    }

    @Test func valuesOfAnOlderBuildReadTheSameWithNoOwner() {
        defer { cleanUp() }
        defaults.set(3, forKey: "lyrplay_recovery_index")
        defaults.set(42.5, forKey: "lyrplay_recovery_position")
        defaults.set(Date(), forKey: "lyrplay_recovery_timestamp")
        defaults.set(1_800_000_000.0, forKey: "lyrplay_recovery_index_bumped_at")
        let store = makeStore(Connection(.server(Self.lmsTest)))

        #expect(store.index().value == 3)
        #expect(store.index().owner == nil)
        #expect(store.indexOrZero().value == 3)
        #expect(store.position().value == 42.5)
        #expect(store.position().owner == nil)
        #expect(store.hasTimestamp().value)
        #expect(store.hasTimestamp().owner == nil)
        #expect(store.indexBumpedAt().value == 1_800_000_000.0)
        #expect(store.indexBumpedAt().owner == nil)
    }

    @Test func aValueChangedBehindTheStoreHasNoOwner() {
        defer { cleanUp() }
        let store = makeStore(Connection(.server(Self.lmsTest)))
        store.setIndex(3)
        store.setPosition(42.5)
        // A downgrade: the older build saves a position, on whatever server it is on.
        defaults.set(4, forKey: "lyrplay_recovery_index")
        defaults.set(17.0, forKey: "lyrplay_recovery_position")

        #expect(store.index().value == 4)
        #expect(store.index().owner == nil)
        #expect(store.position().value == 17.0)
        #expect(store.position().owner == nil)
    }

    // MARK: - Owner

    @Test func theOwnerIsTheVerifiedServerElseTheAddress() {
        #expect(RecoveryStore.Owner.current(verified: Self.lmsTest, socket: Self.address, settings: Self.address2)
                == .server(Self.lmsTest))
        #expect(RecoveryStore.Owner.current(verified: nil, socket: Self.address, settings: Self.address2)
                == .endpoint(Self.address))
        #expect(RecoveryStore.Owner.current(verified: nil, socket: nil, settings: Self.address2)
                == .configured(Self.address2))
    }

    @Test func eachWriteRecordsTheOwnerOfItsMoment() {
        defer { cleanUp() }
        let connection = Connection(.endpoint(Self.address))
        let store = makeStore(connection)

        store.setIndex(3)                                  // connected, not verified yet
        connection.owner = .server(Self.lmsTest)
        store.setPosition(42.5)                            // verified
        #expect(store.index().owner == .endpoint(Self.address))
        #expect(store.position().owner == .server(Self.lmsTest))

        connection.owner = .configured(Self.address2)      // no connection
        store.setIndex(5)
        #expect(store.index().owner == .configured(Self.address2))

        connection.owner = nil                             // nobody to ask
        store.setIndex(6)
        #expect(store.index().value == 6)
        #expect(store.index().owner == nil)
    }

    @Test func theStoredOwnerSaysWhichKindItIs() {
        defer { cleanUp() }
        let connection = Connection(.server(Self.lmsTest))
        let store = makeStore(connection)
        store.setIndex(3)
        connection.owner = .endpoint(Self.address)
        store.setPosition(42.5)

        let index = defaults.dictionary(forKey: "lyrplay_recovery_index_owner")
        #expect(index?["owner"] as? String == "uuid:d71510ba-4436-4eaa-b612-c536c0fe77e9")
        #expect(index?["value"] as? Int == 3)
        let position = defaults.dictionary(forKey: "lyrplay_recovery_position_owner")
        #expect(position?["owner"] as? String == "endpoint:192.168.1.8:9010")
    }

    @Test func ownersSurviveTheirStoredForm() {
        let ipv6 = ServerEndpoint(host: "fe80::1", webPort: 9000)
        for owner in [RecoveryStore.Owner.server(Self.lmsTest), .endpoint(Self.address), .configured(Self.address2),
                      .endpoint(ipv6)] {
            #expect(RecoveryStore.Owner(stored: owner.stored) == owner)
        }
        #expect(RecoveryStore.Owner.configured(Self.address2).stored == "settings:192.168.1.8:9020")
        for bad in ["", "uuid:", "uuid:not-a-uuid", "endpoint:", "endpoint:nohost", "server:192.168.1.8:9010", "192.168.1.8:9010"] {
            #expect(RecoveryStore.Owner(stored: bad) == nil)
        }
    }

    @Test func aLoginInAnAddressStaysOutOfTheLog() {
        let pasted = RecoveryStore.Owner.endpoint(ServerEndpoint(host: "user:secret@host", webPort: 9000))
        #expect(pasted.logDescription == "endpoint:host:9000")
        #expect(RecoveryStore.Owner.server(Self.lmsTest).logDescription == "uuid:d71510ba-4436-4eaa-b612-c536c0fe77e9")
    }

    @Test func removingAValueRemovesItsOwner() {
        defer { cleanUp() }
        let store = makeStore(Connection(.server(Self.lmsTest)))
        store.setIndex(7)
        store.setPosition(123.45)
        store.setTimestamp(Date())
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

    @Test func theKeyListNamesEveryValueAndOwner() {
        #expect(RecoveryStore.allDefaultsKeys == [
            "lyrplay_recovery_index", "lyrplay_recovery_position", "lyrplay_recovery_timestamp",
            "lyrplay_recovery_index_bumped_at", "lyrplay_backgrounded_at",
            "lyrplay_recovery_index_owner", "lyrplay_recovery_position_owner", "lyrplay_recovery_timestamp_owner",
            "lyrplay_recovery_index_bumped_at_owner",
        ])
    }

    @Test func resetAllSettingsRemovesEveryValueAndOwner() {
        #expect(SettingsManager.keysResetByResetAll.isSuperset(of: RecoveryStore.allDefaultsKeys))
    }

    @Test func aWriteOffTheMainThreadTakesTheOwnerLastSeenOnMain() {
        defer { cleanUp() }
        let connection = Connection(.server(Self.lmsTest))
        let store = makeStore(connection)
        #expect(store.currentOwner() == .server(Self.lmsTest))   // seen on main
        connection.owner = .server(Self.lmsTest2)                // main has not looked since

        // As the position-save reply does: a closure made on main, called on another thread.
        final class Result { var wasOnMain = true }
        let result = Result()
        let reply = {
            result.wasOnMain = Thread.isMainThread
            store.setIndex(9)
        }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            reply()
            done.signal()
        }
        done.wait()

        #expect(!result.wasOnMain)
        let record = defaults.dictionary(forKey: "lyrplay_recovery_index_owner")
        #expect(record?["owner"] as? String == "uuid:d71510ba-4436-4eaa-b612-c536c0fe77e9")
        #expect(store.index().value == 9)
    }

    // MARK: - Recorded owner against the current connection (logged, not enforced)

    @Test func ownersAreComparedThroughTheKnownAddresses() {
        let known: (ServerEndpoint) -> ServerIdentity? = { $0 == Self.address ? Self.lmsTest : nil }
        func match(_ recorded: RecoveryStore.Owner?, _ current: RecoveryStore.Owner?) -> RecoveryStore.OwnerMatch {
            RecoveryStore.match(recorded: recorded, current: current, identity: known)
        }
        #expect(match(.server(Self.lmsTest), .server(Self.lmsTest)) == .same)
        #expect(match(.server(Self.lmsTest), .server(Self.lmsTest2)) == .otherServer)
        #expect(match(nil, .server(Self.lmsTest)) == .unknownOwner)
        #expect(match(.server(Self.lmsTest), nil) == .undecided)
        // An address known to be an LMS counts as that LMS, connected or not.
        #expect(match(.endpoint(Self.address), .server(Self.lmsTest)) == .same)
        #expect(match(.server(Self.lmsTest), .configured(Self.address)) == .same)
        #expect(match(.endpoint(Self.address), .server(Self.lmsTest2)) == .otherServer)
        // An address nobody has verified: only itself.
        #expect(match(.endpoint(Self.address2), .configured(Self.address2)) == .same)
        #expect(match(.endpoint(Self.address2), .server(Self.lmsTest2)) == .undecided)
        #expect(match(.server(Self.lmsTest), .endpoint(Self.address2)) == .undecided)
    }

    @Test func aReadForAnotherServerStillReturnsTheValueAndIsLoggedOncePerSite() {
        defer { cleanUp() }
        let connection = Connection(.server(Self.lmsTest))
        let store = makeStore(connection)
        store.setIndex(7)
        store.setPosition(123.45)
        #expect(store.ownerMismatchesLogged == 0)

        connection.owner = .server(Self.lmsTest2)          // the app moved to another LMS
        for _ in 0..<3 {
            let read = store.index()                       // one site, read three times
            #expect(read.value == 7)                       // not enforced
            #expect(read.owner == .server(Self.lmsTest))
        }
        #expect(store.ownerMismatchesLogged == 1)
        #expect(store.position().value == 123.45)          // another site
        #expect(store.ownerMismatchesLogged == 2)

        connection.owner = .server(Self.lmsTest)           // back: nothing to log
        #expect(store.index().value == 7)
        #expect(store.ownerMismatchesLogged == 2)
    }

    @Test func aKnownAddressOfTheSameServerIsNotAMismatch() {
        defer { cleanUp() }
        ServerIdentityStore(defaults: defaults).record(Self.lmsTest, for: Self.address)
        let connection = Connection(.server(Self.lmsTest))
        let store = makeStore(connection)
        store.setIndex(7)

        connection.owner = .endpoint(Self.address)         // reconnected, not verified yet
        #expect(store.index().value == 7)
        connection.owner = .configured(Self.address)       // launched offline
        #expect(store.index().value == 7)
        #expect(store.ownerMismatchesLogged == 0)

        connection.owner = .endpoint(Self.address2)        // an address nobody knows
        #expect(store.index().value == 7)
        #expect(store.ownerMismatchesLogged == 1)
    }

    @Test func aValueOfAnOlderBuildIsLoggedAsUnknownOwner() {
        defer { cleanUp() }
        defaults.set(3, forKey: "lyrplay_recovery_index")
        let store = makeStore(Connection(.server(Self.lmsTest)))
        #expect(store.index().value == 3)
        #expect(store.ownerMismatchesLogged == 1)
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
