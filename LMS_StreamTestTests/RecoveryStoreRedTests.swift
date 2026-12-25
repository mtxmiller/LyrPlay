import Foundation
import Testing
@testable import LMS_StreamTest

/// Red-first checks of review round 1 against the store as it was.
@MainActor
struct RecoveryStoreRedTests {
    private static let a = ServerIdentity(uuid: "d71510ba-4436-4eaa-b612-c536c0fe77e9")!
    private static let b = ServerIdentity(uuid: "cbd154e6-251a-41fe-b584-e386ac870b80")!
    private static let address = ServerEndpoint(host: "192.168.1.8", webPort: 9010)
    private final class Where { var c = RecoveryStore.Connection() }
    private let suiteName = "RecoveryStoreRedTests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: suiteName)! }

    /// Finding 4: a value written on the new connection that equals the old one is the new server's.
    @Test func red4EqualValuesWrittenOnTheNewConnectionAreTheNewServers() {
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let place = Where()
        ServerIdentityStore(defaults: defaults).record(Self.a, for: Self.address)
        place.c = .init(owner: .server(Self.a), settings: Self.address, connected: true, answered: Self.a, epoch: 1)
        let store = RecoveryStore(defaults: defaults, connection: { place.c })
        store.setIndex(3); store.setPosition(100); store.setTimestamp(Date(timeIntervalSince1970: 1_800_000_000))
        place.c = .init(owner: .endpoint(Self.address), settings: Self.address, connected: true, awaitingAnswer: false, epoch: 3)
        #expect(store.index().value == 3)
        store.setIndex(3); store.setPosition(100)          // the other LMS happens to be at the same place
        place.c = .init(owner: .server(Self.b), settings: Self.address, connected: true, answered: Self.b, epoch: 3)
        ServerIdentityStore(defaults: defaults).noteAnswer(Self.b, at: Self.address)
        #expect(store.index().value == 3, "what was written on this connection was taken for the old server's")
        #expect(store.position().value == 100)
        #expect(!store.hasTimestamp().value)
    }

    /// Finding 8: a jump's late answer must not clear a position saved since.
    @Test func red8AJumpThatLandsLateLeavesANewerSave() {
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let place = Where()
        place.c = .init(owner: .server(Self.a), settings: Self.address, connected: true, answered: Self.a, epoch: 1)
        let store = RecoveryStore(defaults: defaults, connection: { place.c })
        store.setIndex(3); store.setPosition(100); store.setTimestamp(Date(timeIntervalSince1970: 1_800_000_000))
        let unit = store.resumeUnit()
        let sent = Date().timeIntervalSince1970
        store.setPosition(140); store.setTimestamp(Date())   // paused again, later
        _ = store.jumpLanded(at: 3, sentAt: sent, generation: unit.generation)
        #expect(store.hasTimestamp().value, "the newer save was cleared by the older jump's answer")
        #expect(store.position().value == 140)
    }

    /// Finding 9: keeping the positions of many servers must not cost the configured one its own.
    @Test func red9TheServerBeingRestoredIsNotEvicted() {
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let place = Where()
        ServerIdentityStore(defaults: defaults).record(Self.a, for: Self.address)
        place.c = .init(owner: .server(Self.a), settings: Self.address, connected: true, answered: Self.a, epoch: 1)
        let store = RecoveryStore(defaults: defaults, connection: { place.c })
        store.setIndex(3); store.setPosition(100); store.setTimestamp(Date(timeIntervalSince1970: 1_800_000_000))
        let other = ServerEndpoint(host: "192.168.1.9", webPort: 9000)
        place.c = .init(owner: .server(Self.b), settings: other, connected: true, answered: Self.b, epoch: 3)
        #expect(!store.hasTimestamp().value)
        for number in 0..<9 {
            let uuid = ServerIdentity(uuid: "00000000-0000-4000-8000-00000000000\(number)")!
            store.setPosition(Double(number + 1), owner: RecoveryStore.OwnerAtStart(owner: .server(uuid)))
        }
        place.c = .init(owner: .server(Self.a), settings: Self.address, connected: true, answered: Self.a, epoch: 5)
        #expect(store.position().value == 100, "the primary's position was evicted")
    }

    /// Finding 7: values attributed to different servers are never one position.
    @Test func red7ValuesOfDifferentServersAreNotOnePosition() {
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(3, forKey: "lyrplay_recovery_index")
        defaults.set(["owner": "uuid:\(Self.a.uuid)", "value": 3], forKey: "lyrplay_recovery_index_owner")
        defaults.set(42.5, forKey: "lyrplay_recovery_position")
        defaults.set(["owner": "uuid:\(Self.b.uuid)", "value": 42.5], forKey: "lyrplay_recovery_position_owner")
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        defaults.set(stamp, forKey: "lyrplay_recovery_timestamp")
        defaults.set(["owner": "uuid:\(Self.b.uuid)", "value": stamp], forKey: "lyrplay_recovery_timestamp_owner")
        let place = Where()
        place.c = .init(owner: .server(Self.b), settings: Self.address, connected: true, answered: Self.b, epoch: 1)
        let store = RecoveryStore(defaults: defaults, connection: { place.c })
        let unit = store.resumeUnit()
        #expect(unit.hasTimestamp)
        #expect(unit.index == nil, "the index of one server is offered with the position of another")
    }
}
