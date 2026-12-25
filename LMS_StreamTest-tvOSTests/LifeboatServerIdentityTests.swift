// File: LifeboatServerIdentityTests.swift
// Saved copies belong to the LMS they were downloaded from, by its uuid
// (bd LMS_StreamTest-92bz.3, part 3 of 4): two servers use the same track
// ids for different songs. The real LifeboatCache, with its folder in a
// temporary directory, its own UserDefaults suite, the connection told by
// the test and the downloads answered by the test.
// The same file is in both test targets.
import Foundation
import Testing
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

@MainActor
private final class Rig {
    final class FakeTask: LifeboatDownloadTask {
        var cancelled = false
        var resumes = 0
        func resume() { resumes += 1 }
        func suspend() {}
        func cancel() { cancelled = true }
    }
    struct Started {
        let request: URLRequest
        let task: FakeTask
        let finish: (URL?, URLResponse?, Error?) -> Void
    }
    struct Cover {
        let request: URLRequest
        let finish: (Data?, URLResponse?, Error?) -> Void
    }

    // The two rig servers' real uuids.
    static let a = ServerIdentity(uuid: "d71510ba-4436-4eaa-b612-c536c0fe77e9")!
    static let b = ServerIdentity(uuid: "cbd154e6-251a-41fe-b584-e386ac870b80")!
    static let primary = ServerEndpoint(host: "192.0.2.10", webPort: 9000)      // documentation addresses
    static let backup = ServerEndpoint(host: "192.0.2.20", webPort: 9000)
    static let vpn = ServerEndpoint(host: "lms.example.net", webPort: 9443)
    static let primaryLegacyName = "192.0.2.10:3483"
    static let backupLegacyName = "192.0.2.20:3483"

    let base = FileManager.default.temporaryDirectory.appendingPathComponent("lifeboat-\(UUID().uuidString)")
    var root: URL { base.appendingPathComponent("Lifeboat", isDirectory: true) }
    let suite = "lifeboat-tests-\(UUID().uuidString)"
    lazy var defaults = UserDefaults(suiteName: suite)!
    var connection = LifeboatCache.Connection()
    var started: [Started] = []
    var covers: [Cover] = []
    var serverChanges = 0
    private var epoch = 0

    init() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// A cache on the rig's folder: a new one is a relaunch.
    func cache(maxBytes: Int64 = LifeboatCache.maxBytes) -> LifeboatCache {
        let transport = LifeboatCache.Transport(
            download: { [unowned self] request, finish in
                let task = FakeTask()
                self.started.append(Started(request: request, task: task, finish: finish))
                return task
            },
            data: { [unowned self] request, finish in self.covers.append(Cover(request: request, finish: finish)) },
            url: { URL(string: "http://server.invalid\($0)") })
        let cache = LifeboatCache(root: root, defaults: defaults, maxBytes: maxBytes, transport: transport,
                                  connection: { [unowned self] in self.connection })
        cache.onServerChange = { [weak self] in self?.serverChanges += 1 }
        return cache
    }

    /// Settings name `endpoint` (primary and backup as given) and nothing is verified.
    func settings(_ endpoint: ServerEndpoint?, legacyName: String? = nil,
                  configured: Set<ServerEndpoint>? = nil, configuredLegacyNames: Set<String> = []) {
        connection = LifeboatCache.Connection(
            endpoint: endpoint, legacyName: legacyName, verified: nil, unverified: nil,
            configured: configured ?? Set([endpoint].compactMap { $0 }),
            configuredLegacyNames: configuredLegacyNames)
    }

    /// A new connection to the server in Settings verified `identity`.
    func verify(_ identity: ServerIdentity) {
        epoch += 1
        connection.verified = LifeboatCache.Connection.Verified(identity: identity, connectionEpoch: epoch)
        connection.unverified = nil
    }

    /// The connection is gone (an outage, or before the probe answers).
    func disconnect() {
        epoch += 1
        connection.verified = nil
        connection.unverified = nil
    }

    static func track(_ index: Int, id: String, cover: String? = nil, duration: Double = 5,
                      type: String? = nil) -> LifeboatCache.Track {
        LifeboatCache.Track(index: index, id: id, title: "", artist: "", album: "", duration: duration, remote: false,
                            coverID: cover, sourceType: type)
    }

    /// A plan asked and answered now.
    @discardableResult
    func plan(_ cache: LifeboatCache, _ tracks: [LifeboatCache.Track], flacStreamsAs: String? = nil) -> Bool {
        guard let token = cache.token else { return false }
        return plan(cache, tracks, token: token, flacStreamsAs: flacStreamsAs)
    }

    @discardableResult
    func plan(_ cache: LifeboatCache, _ tracks: [LifeboatCache.Track], token: LifeboatCache.Token,
              flacStreamsAs: String? = nil) -> Bool {
        cache.update(upcoming: tracks, elapsed: 0, streamFormat: flacStreamsAs ?? "MP3",
                     streamSourceType: flacStreamsAs == nil ? nil : "flc", token: token)
    }

    /// Download number `n` comes back with `count` bytes of `byte`.
    func finish(_ n: Int, byte: UInt8, count: Int = 20_000, status: Int = 200) async {
        let incoming = base.appendingPathComponent("incoming-\(UUID().uuidString)")
        try? Data(repeating: byte, count: count).write(to: incoming)
        let response = HTTPURLResponse(url: started[n].request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
        started[n].finish(incoming, response, nil)
        try? FileManager.default.removeItem(at: incoming)   // as URLSession does with its temporary file
        await settle()
    }

    func finishCover(_ n: Int, bytes: Int = 64) async {
        let response = HTTPURLResponse(url: covers[n].request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)
        covers[n].finish(Data(repeating: 0xC0, count: bytes), response, nil)
        await settle()
    }

    /// The cache finishes its work on the main queue.
    func settle() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    func bytes(_ cache: LifeboatCache, index: Int) -> Data? {
        cache.fileURL(forIndex: index).flatMap { try? Data(contentsOf: $0) }
    }

    static func audio(_ byte: UInt8) -> Data { Data(repeating: byte, count: 20_000) }

    private func children(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    /// The servers' folders, by name.
    var serverFolders: [String] { children(root).filter { $0 != "staging" && ServerIdentity(uuid: $0) != nil } }
    /// Files directly in the root (the layout before per-server folders).
    var flatFiles: [String] { children(root).filter { $0 != "staging" && ServerIdentity(uuid: $0) == nil } }
    var staged: [String] { children(root.appendingPathComponent("staging")) }
    func files(of identity: ServerIdentity) -> [String] { children(root.appendingPathComponent(identity.uuid)) }

    /// What a build before per-server folders left: copies and a plan in the root.
    func writeLegacy(server: String?, ids: [String], byte: UInt8 = 0x1E) {
        struct Plan: Encodable {
            let tracks: [LifeboatCache.Track]
            let streamFormat: String
            let replayGainApplied: Bool
            let server: String?
            let flacVariant: String
        }
        let tracks = ids.enumerated().map { Rig.track($0.offset, id: $0.element, cover: "c\($0.element)") }
        for id in ids {
            try? Rig.audio(byte).write(to: root.appendingPathComponent("\(id).audio"))
            try? Data(repeating: 0xC0, count: 64).write(to: root.appendingPathComponent("c\(id).art"))
        }
        let plan = Plan(tracks: tracks, streamFormat: "MP3", replayGainApplied: false, server: server, flacVariant: "original")
        try? JSONEncoder().encode(plan).write(to: root.appendingPathComponent("plan.json"))
    }
}

@MainActor
struct LifeboatServerIdentityTests {

    // MARK: - One cache per LMS

    @Test func theSameTrackIDOnTwoServersIsTwoCopies() async {
        let rig = Rig()
        let cache = rig.cache()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        #expect(cache.server == Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))

        // Failover to the backup, which is another LMS with its own track 42.
        rig.settings(Rig.backup, configured: both)
        #expect(cache.server == nil)               // never seen at this address: nothing until verified
        #expect(cache.fileURL(forIndex: 0) == nil)
        rig.verify(Rig.b)
        #expect(cache.server == Rig.b)
        #expect(cache.plan.isEmpty)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(!cache.hasSavedCopies)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(cache.fileURL(forIndex: 0) == nil)   // planned, not A's file
        #expect(cache.savedCopy(forIndex: 0) == nil)
        #expect(cache.downloadSummary.savedCount == 0)
        #expect(rig.started.count == 2)
        await rig.finish(1, byte: 0xBB)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xBB))

        // Both servers are in Settings: failing back finds the primary's copies.
        #expect(rig.serverFolders == [Rig.b.uuid, Rig.a.uuid])
        rig.settings(Rig.primary, configured: both)
        #expect(cache.server == Rig.a)             // recorded for this address: playable before it verifies
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
        rig.verify(Rig.a)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
        #expect(rig.bytes(rig.cache(), index: 0) == Rig.audio(0xAA))   // and after a relaunch
    }

    @Test func switchingToAServerThatReplacesTheOldOneDeletesItsCopies() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)

        // Settings now name another server; the old address is gone from them.
        rig.settings(Rig.backup)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.serverFolders == [Rig.a.uuid])   // not verified yet: nothing is deleted
        rig.verify(Rig.b)
        #expect(cache.server == Rig.b)
        #expect(rig.serverFolders.isEmpty)           // A's are gone; B has saved nothing yet
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.serverFolders == [Rig.b.uuid])

        // Back to the old address: nothing of it is left to play.
        rig.settings(Rig.primary)
        #expect(cache.server == nil)
        rig.verify(Rig.a)
        #expect(cache.fileURL(forIndex: 0) == nil)
    }

    @Test func aReinstalledServerAtTheSameAddressIsANewServer() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)

        rig.disconnect()
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))   // an outage: the copy plays
        rig.verify(Rig.b)                                        // the address answers as another LMS
        #expect(cache.server == Rig.b)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.serverFolders.isEmpty)
        await rig.settle()
        #expect(rig.serverChanges >= 2)   // told each time: a copy of the server before must stop
    }

    @Test func oneLMSAtTwoAddressesSharesOneCache() async {
        let rig = Rig()
        let cache = rig.cache()
        let both: Set = [Rig.primary, Rig.vpn]
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)

        rig.settings(Rig.vpn, configured: both)
        #expect(cache.server == nil)   // this address was never verified: not assumed to be the same LMS
        rig.verify(Rig.a)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
        #expect(rig.serverFolders == [Rig.a.uuid])
        #expect(rig.plan(cache, [Rig.track(0, id: "42"), Rig.track(1, id: "43")]))
        #expect(rig.started.count == 2)   // only the new song is fetched
        await rig.finish(1, byte: 0xAB)

        // From now on either address, verified or not, is that LMS.
        for endpoint in [Rig.primary, Rig.vpn] {
            rig.settings(endpoint, configured: both)
            let relaunched = rig.cache()
            #expect(relaunched.server == Rig.a)
            #expect(rig.bytes(relaunched, index: 0) == Rig.audio(0xAA))
            #expect(rig.bytes(relaunched, index: 1) == Rig.audio(0xAB))
        }
    }

    // MARK: - Unknown identity, outages

    @Test func nothingIsPlannedOrDownloadedUntilTheServerIsVerified() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        #expect(cache.server == nil)
        #expect(cache.token == nil)
        #expect(!rig.plan(cache, [Rig.track(0, id: "42")]))

        // A token from a verified connection is no use once it is gone.
        rig.verify(Rig.a)
        let token = cache.token!
        rig.disconnect()
        #expect(cache.token == nil)
        #expect(!rig.plan(cache, [Rig.track(0, id: "42")], token: token))
        #expect(rig.started.isEmpty)
        #expect(cache.plan.isEmpty)
        #expect(rig.serverFolders.isEmpty)
        #expect(rig.flatFiles.isEmpty)
    }

    @Test func inAnOutageTheCopiesOfTheServerLastVerifiedAtTheAddressPlayAndNothingElseHappens() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        let token = cache.token!
        rig.plan(cache, [Rig.track(0, id: "42"), Rig.track(1, id: "43")])
        await rig.finish(0, byte: 0xAA)
        #expect(rig.started.count == 2)   // 43 is in flight

        rig.disconnect()
        #expect(cache.server == Rig.a)
        #expect(cache.token == nil)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
        #expect(cache.hasSavedCopies)
        #expect(rig.started[1].task.cancelled)                           // nothing is fetched meanwhile
        #expect(!rig.plan(cache, [Rig.track(0, id: "99")], token: token))  // nor planned
        #expect(cache.track(at: 0)?.id == "42")

        // A launch with no network: the same rule, from what was saved with the copies.
        let offline = rig.cache()
        #expect(offline.server == Rig.a)
        #expect(offline.token == nil)
        #expect(rig.bytes(offline, index: 0) == Rig.audio(0xAA))

        // Reconnected, the probe not answered yet: still play only.
        #expect(cache.token == nil)
        rig.verify(Rig.a)
        #expect(cache.token != nil)
        #expect(cache.token != token)   // another connection: the old token stays void
        #expect(!rig.plan(cache, [Rig.track(0, id: "99")], token: token))
    }

    @Test func settingsAloneNameNoServer() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)

        // Another address in Settings, never verified, no network: A's copies
        // are not assumed to be that server's.
        rig.settings(Rig.backup)
        let offline = rig.cache()
        #expect(offline.server == nil)
        #expect(offline.fileURL(forIndex: 0) == nil)
        #expect(!offline.hasSavedCopies)
        #expect(offline.plan.isEmpty)
        #expect(rig.serverFolders == [Rig.a.uuid])   // and nothing is deleted on a guess

        // No server in Settings at all.
        rig.settings(nil)
        #expect(rig.cache().server == nil)
    }

    @Test func anAddressThatAnswersAsAnotherLMSWithoutVerifyingPlaysNothingAndDeletesNothing() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)

        // The web port says B but does not list our player (SlimProto may lead elsewhere).
        rig.disconnect()
        rig.connection.unverified = Rig.b
        #expect(cache.server == nil)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.serverFolders == [Rig.a.uuid])

        // The same uuid unverified is no reason to stop playing its copies.
        rig.connection.unverified = Rig.a
        #expect(cache.server == Rig.a)
        #expect(cache.token == nil)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
    }

    // MARK: - Copies saved before per-server folders

    @Test func legacyCopiesAreAdoptedOnceByTheServerVerifiedAtTheirAddress() async {
        let rig = Rig()
        rig.writeLegacy(server: Rig.primaryLegacyName, ids: ["42", "43"])
        rig.defaults.set([Rig.primaryLegacyName: "opus"], forKey: "LifeboatFlacVariants")
        rig.settings(Rig.primary, legacyName: Rig.primaryLegacyName)
        let cache = rig.cache()

        // Not before the server is verified: they are nobody's yet.
        #expect(cache.server == nil)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.flatFiles.count == 5)

        rig.verify(Rig.a)
        #expect(cache.server == Rig.a)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0x1E))
        #expect(rig.bytes(cache, index: 1) == Rig.audio(0x1E))
        #expect(cache.artworkURL(forIndex: 0) != nil)
        #expect(rig.flatFiles.isEmpty)   // the flat layout is gone
        #expect(rig.files(of: Rig.a) == ["42.audio", "43.audio", "c42.art", "c43.art", "plan.json"])
        #expect(rig.defaults.dictionary(forKey: "LifeboatFlacVariants") as? [String: String] == [Rig.a.uuid: "opus"])
        // Nothing is fetched again.
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c42"), Rig.track(1, id: "43", cover: "c43")])
        #expect(rig.started.isEmpty)

        // A relaunch offline plays them; another server never gets them.
        rig.disconnect()
        #expect(rig.bytes(rig.cache(), index: 0) == Rig.audio(0x1E))
        rig.settings(Rig.backup, legacyName: Rig.backupLegacyName, configured: [Rig.primary, Rig.backup])
        rig.verify(Rig.b)
        #expect(cache.fileURL(forIndex: 0) == nil)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.started.count == 1)   // B's own download of its track 42
    }

    @Test func legacyCopiesFromAnAddressThatIsNotThisConnectionsAreNotAdopted() async {
        // Saved at an address Settings do not name any more: deleted.
        var rig = Rig()
        rig.writeLegacy(server: "192.0.2.99:3483", ids: ["42"])
        rig.settings(Rig.primary, legacyName: Rig.primaryLegacyName,
                     configuredLegacyNames: [Rig.primaryLegacyName])
        var cache = rig.cache()
        rig.verify(Rig.a)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.flatFiles.isEmpty)
        #expect(rig.serverFolders.isEmpty)

        // A plan that names no server (older still): deleted.
        rig = Rig()
        rig.writeLegacy(server: nil, ids: ["42"])
        rig.settings(Rig.primary, legacyName: Rig.primaryLegacyName, configuredLegacyNames: [Rig.primaryLegacyName])
        cache = rig.cache()
        rig.verify(Rig.a)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.flatFiles.isEmpty)

        // Saved at the primary, and the first connection after the update is
        // a failover to a backup that is another LMS: they wait for the primary.
        rig = Rig()
        rig.writeLegacy(server: Rig.primaryLegacyName, ids: ["42"])
        let names: Set = [Rig.primaryLegacyName, Rig.backupLegacyName]
        rig.settings(Rig.backup, legacyName: Rig.backupLegacyName, configured: [Rig.primary, Rig.backup],
                     configuredLegacyNames: names)
        cache = rig.cache()
        rig.verify(Rig.b)
        #expect(cache.server == Rig.b)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.flatFiles.count == 3)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(cache.fileURL(forIndex: 0) == nil)   // B plans its 42; the flat 42 is not it
        rig.settings(Rig.primary, legacyName: Rig.primaryLegacyName, configured: [Rig.primary, Rig.backup],
                     configuredLegacyNames: names)
        #expect(cache.fileURL(forIndex: 0) == nil)   // nor before the primary verifies
        rig.verify(Rig.a)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0x1E))
        #expect(rig.flatFiles.isEmpty)
    }

    // MARK: - Results that arrive late

    @Test func aPlanReplyForAnotherServerConnectionOrRemovalIsNotApplied() async {
        let rig = Rig()
        let cache = rig.cache()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        let asked = cache.token!

        // Another connection to the same server.
        rig.disconnect()
        rig.verify(Rig.a)
        #expect(!rig.plan(cache, [Rig.track(0, id: "42")], token: asked))
        // Another server.
        let askedOnA = cache.token!
        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        #expect(!rig.plan(cache, [Rig.track(0, id: "42")], token: askedOnA))
        // The copies were removed (setting Off, Reset All Settings) while it was out.
        let askedOnB = cache.token!
        cache.removeAll()
        #expect(!rig.plan(cache, [Rig.track(0, id: "42")], token: askedOnB))

        #expect(cache.plan.isEmpty)
        #expect(rig.started.isEmpty)
        #expect(rig.serverFolders.isEmpty)   // no plan.json came back
        #expect(rig.plan(cache, [Rig.track(0, id: "42")]))   // one asked now is
    }

    @Test func aDownloadThatCompletesAfterItsConnectionOrServerIsGoneIsNotKept() async {
        let rig = Rig()
        let cache = rig.cache()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 1)

        // The connection drops and comes back; its download had its bytes already.
        rig.disconnect()
        rig.verify(Rig.a)
        #expect(cache.token != nil)
        #expect(rig.started[0].task.cancelled)
        await rig.finish(0, byte: 0xA0)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.staged.isEmpty)

        // Planned again on the new connection, then the server changes.
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 2)
        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 3)   // B's own
        await rig.finish(1, byte: 0xAA)   // A's arrives now
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.staged.isEmpty)
        #expect(rig.files(of: Rig.b) == ["plan.json"])
        #expect(cache.downloadSummary.pendingCount == 1)   // B's is still the one in flight
        await rig.finish(2, byte: 0xBB)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xBB))

        // And nothing of it reached A's folder.
        rig.settings(Rig.primary, configured: both)
        #expect(cache.fileURL(forIndex: 0) == nil)
    }

    @Test func aCoverThatArrivesAfterItsConnectionOrServerIsGoneIsNotKept() async {
        let rig = Rig()
        let cache = rig.cache()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        await rig.finish(0, byte: 0xAA)
        #expect(rig.covers.count == 1)

        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        await rig.finishCover(0)
        #expect(rig.files(of: Rig.a) == ["42.audio", "plan.json"])
        #expect(rig.serverFolders == [Rig.a.uuid])   // nor into B's folder

        // Back on A, on a new connection: asked again and kept.
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        #expect(rig.covers.count == 2)
        rig.disconnect()
        await rig.finishCover(1)                     // its connection is gone
        #expect(cache.artworkURL(forIndex: 0) == nil)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        await rig.finishCover(2)
        #expect(cache.artworkURL(forIndex: 0) != nil)
    }

    // MARK: - The three findings from the review of PR #186

    @Test func aFailedDownloadIsRememberedPerServerAndForgottenByRemoveAll() async {
        let rig = Rig()
        let cache = rig.cache()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA, count: 100)   // too short to be the song
        #expect(cache.fileURL(forIndex: 0) == nil)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 1)   // not again on this server, this launch

        // The other server's track 42 is another file: it is fetched.
        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 2)
        await rig.finish(1, byte: 0xBB)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xBB))

        // Back on A it is still not tried; after removeAll() it is.
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 2)
        cache.removeAll()
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 3)
        await rig.finish(2, byte: 0xAA)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
    }

    @Test func aTooShortAnswerForASupersededDownloadLeavesItsReplacementAlone() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        // The copies are removed and planned again: a second download of the same track id.
        cache.removeAll()
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 2)
        #expect(rig.started[0].task.cancelled)

        await rig.finish(0, byte: 0xA0, count: 100)   // the first comes back too short
        #expect(cache.downloadSummary.pendingCount == 1)   // the second is still the one in flight
        #expect(!rig.started[1].task.cancelled)
        #expect(rig.started.count == 2)                     // and nothing was started on top of it
        await rig.finish(1, byte: 0xAA)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))   // nor was the track marked as failed
    }

    @Test func aPlanAskedBeforeTheCopiesWereRemovedBringsNothingBack() async {
        // The coordinator takes the token when it schedules the plan, not
        // when the delayed block sends it: the setting turned off in between.
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        let scheduled = cache.token!
        cache.removeAll()
        #expect(cache.token != scheduled)
        #expect(!rig.plan(cache, [Rig.track(0, id: "42")], token: scheduled))
        #expect(rig.serverFolders.isEmpty)
        #expect(rig.flatFiles.isEmpty)
    }

    // MARK: - Removing everything, storage

    @Test func removeAllRemovesEveryServersCopiesStagedDownloadsAndLegacyFiles() async {
        let rig = Rig()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        let cache = rig.cache()
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        await rig.finish(0, byte: 0xAA)
        await rig.finishCover(0)
        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        rig.plan(cache, [Rig.track(0, id: "42"), Rig.track(1, id: "43")])
        await rig.finish(1, byte: 0xBB)
        // A download that was staged, and files of the old layout nobody adopted.
        try? Data(count: 10).write(to: rig.root.appendingPathComponent("staging/left.part"))
        try? Rig.audio(0x1E).write(to: rig.root.appendingPathComponent("7.audio"))
        #expect(rig.serverFolders.count == 2)

        cache.removeAll()
        #expect(rig.serverFolders.isEmpty)
        #expect(rig.flatFiles.isEmpty)
        #expect(rig.staged.isEmpty)
        #expect(LifeboatCache.storageUsed(in: rig.root) == 0)
        #expect(cache.plan.isEmpty)
        #expect(!cache.hasSavedCopies)
        #expect(rig.started[2].task.cancelled)   // 43 was in flight
        await rig.finish(2, byte: 0xBC)          // and its bytes arrive afterwards
        #expect(rig.serverFolders.isEmpty)
        #expect(rig.staged.isEmpty)

        // Nothing comes back at the next launch, on either server.
        for endpoint in [Rig.primary, Rig.backup] {
            rig.settings(endpoint, configured: both)
            let relaunched = rig.cache()
            #expect(relaunched.server == nil)
            #expect(relaunched.plan.isEmpty)
        }
    }

    @Test func theStorageCapCountsEveryServerAndTheServerInUseComesFirst() async {
        let rig = Rig()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        let cache = rig.cache(maxBytes: 30_000)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42"), Rig.track(1, id: "43")])
        await rig.finish(0, byte: 0xAA)
        await rig.finish(1, byte: 0xAB)   // 40 kB of A's now: over the cap
        #expect(LifeboatCache.storageUsed(in: rig.root) >= 40_000)

        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        #expect(rig.serverFolders == [Rig.a.uuid])   // kept: the primary is in Settings
        rig.plan(cache, [Rig.track(0, id: "42")])
        #expect(rig.started.count == 3)              // B's download starts: A's copies made room
        #expect(rig.serverFolders == [Rig.b.uuid])
        #expect(!cache.downloadSummary.storageFull)
    }

    @Test func anotherServersCopiesAreKeptWhenDeletingThemWouldNotMakeRoom() async {
        let rig = Rig()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        let cache = rig.cache(maxBytes: 30_000)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)              // 20 kB of A's

        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        rig.plan(cache, [Rig.track(0, id: "42"), Rig.track(1, id: "43")])
        await rig.finish(1, byte: 0xBB, count: 35_000)   // B's own copy alone is over the cap
        #expect(rig.started.count == 2)                  // 43 is not fetched
        #expect(cache.downloadSummary.storageFull)
        #expect(rig.serverFolders.sorted() == [Rig.a.uuid, Rig.b.uuid].sorted())   // A's copies would not have made room
    }

    @Test func theLaunchRemembersWhichServerItVerifiedAtTheAddress() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        #expect(!cache.verifiedEarlierThisLaunch)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        #expect(cache.verifiedEarlierThisLaunch)

        // A reconnect whose probe is still out: the same server at the same address.
        rig.disconnect()
        #expect(cache.server == Rig.a)
        #expect(cache.token == nil)
        #expect(cache.verifiedEarlierThisLaunch)

        // Not at another address, where nothing was verified.
        rig.settings(Rig.backup, configured: [Rig.primary, Rig.backup])
        #expect(!cache.verifiedEarlierThisLaunch)

        // A new launch has verified nothing yet, though the copies are exposed to play on.
        rig.settings(Rig.primary)
        let relaunched = rig.cache()
        #expect(relaunched.server == Rig.a)
        #expect(!relaunched.verifiedEarlierThisLaunch)
    }

    @Test func aChangeOfServerIsToldBeforeTheAccessThatNoticedItReturns() async {
        let rig = Rig()
        let both: Set = [Rig.primary, Rig.backup]
        let cache = rig.cache()
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        #expect(cache.server == Rig.a)
        #expect(rig.serverChanges == 1)   // no turn of the main queue in between
        rig.settings(Rig.backup, configured: both)
        #expect(cache.server == nil)
        #expect(rig.serverChanges == 2)
        #expect(cache.server == nil)
        #expect(rig.serverChanges == 2)   // told once
    }

    @Test func aSongWhoseCopyBecomesAnotherVariantWhileItDownloadsIsFetchedAgain() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", type: "flc")], flacStreamsAs: "Opus")
        #expect(rig.started[0].request.url?.path == "/music/42/download.lyo")
        // FLAC turns out to stream as it is: the Opus copy in flight is not wanted.
        rig.plan(cache, [Rig.track(0, id: "42", type: "flc")], flacStreamsAs: "FLAC")
        #expect(rig.started[0].task.cancelled)
        #expect(rig.started.count == 2)
        #expect(rig.started[1].request.url?.path == "/music/42/download")
        await rig.finish(0, byte: 0x0F)   // the Opus bytes arrive anyway
        #expect(cache.fileURL(forIndex: 0) == nil)
        await rig.finish(1, byte: 0xAA)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
        #expect(rig.files(of: Rig.a) == ["42.audio", "plan.json"])
    }

    // MARK: - Starting a song from its copy

    @Test func aSongStartsFromItsCopyOnlyOnAVerifiedServerAndAPlayingCopyIsKept() {
        typealias Decision = CopyPlaybackDecision
        let copy = Decision.SavedCopy(id: "42", formats: ["Opus"])
        func state(time: Double) -> Decision.ServerState {
            Decision.ServerState(index: 0, tracks: 3, repeatMode: 0, time: time, duration: 200, remote: false,
                                 synced: false, ids: [0: "42", 1: "43"])
        }
        func decide(verified: Bool, afterDecodeEnd: Bool = false, time: Double = 0,
                    playing: Decision.PlayingCopy? = nil, handback: Decision.ExpectedHandback? = nil) -> Decision {
            Decision.decide(strmFormat: "Opus", enabled: true, sameServer: true, serverVerified: verified,
                            afterDecodeEnd: afterDecodeEnd, afterDecodeError: false, server: state(time: time),
                            copies: [0: copy, 1: Decision.SavedCopy(id: "43", formats: ["Opus"])],
                            playing: playing, handback: handback)
        }
        func isStream(_ decision: Decision) -> Bool {
            if case .stream = decision { return true }
            return false
        }
        #expect(!isStream(decide(verified: true)))
        #expect(!isStream(decide(verified: true, afterDecodeEnd: true)))
        #expect(isStream(decide(verified: false)))
        #expect(isStream(decide(verified: false, afterDecodeEnd: true)))
        // The copy that rode out the outage goes on over our reconnect jump
        // before the probe of the new connection has answered.
        let handback = Decision.ExpectedHandback(index: 0, id: "42", offset: 60)
        let playing = Decision.PlayingCopy(id: "42", position: 61)
        if case .handback = decide(verified: false, time: 60, playing: playing, handback: handback) {} else {
            Issue.record("a playing copy was not kept on the server last verified at this address")
        }
    }
}
