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

    // Made-up uuids: no installation's.
    static let a = ServerIdentity(uuid: "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa")!
    static let b = ServerIdentity(uuid: "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb")!
    static let primary = ServerEndpoint(host: "192.0.2.10", webPort: 9000)      // documentation addresses
    static let backup = ServerEndpoint(host: "192.0.2.20", webPort: 9000)
    static let vpn = ServerEndpoint(host: "lms.example.net", webPort: 9443)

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
        cache.onServerChange = { [weak self] _ in self?.serverChanges += 1 }
        return cache
    }

    /// Settings name `endpoint` (primary and backup as given) and nothing is verified.
    func settings(_ endpoint: ServerEndpoint?, configured: Set<ServerEndpoint>? = nil) {
        connection = LifeboatCache.Connection(
            endpoint: endpoint, verified: nil,
            configured: configured ?? Set([endpoint].compactMap { $0 }))
    }

    /// A new connection to the server in Settings verified `identity`.
    func verify(_ identity: ServerIdentity) {
        epoch += 1
        connection.verified = LifeboatCache.Connection.Verified(identity: identity, connectionEpoch: epoch)
    }

    /// The connection is gone (an outage, or before the probe answers).
    func disconnect() {
        epoch += 1
        connection.verified = nil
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
    /// `answeredBy`: the URL the answer came from, when not the one asked (a redirect).
    func finish(_ n: Int, byte: UInt8, count: Int = 20_000, status: Int = 200, answeredBy: URL? = nil) async {
        await finish(n, file: Data(repeating: byte, count: count), status: status, answeredBy: answeredBy)
    }

    func finish(_ n: Int, file: Data, status: Int = 200, answeredBy: URL? = nil) async {
        let incoming = base.appendingPathComponent("incoming-\(UUID().uuidString)")
        try? file.write(to: incoming)
        let response = HTTPURLResponse(url: answeredBy ?? started[n].request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
        started[n].finish(incoming, response, nil)
        try? FileManager.default.removeItem(at: incoming)   // as URLSession does with its temporary file
        await settle()
    }

    func finishCover(_ n: Int, bytes: Int = 64, answeredBy: URL? = nil) async {
        let response = HTTPURLResponse(url: answeredBy ?? covers[n].request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)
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

    /// Silence, 8 kHz 16-bit mono.
    static func wav(seconds: Double) -> Data {
        let size = UInt32(seconds * 8000) * 2
        var file = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        file.append(Data("RIFF".utf8)); add(size + 36)
        file.append(Data("WAVEfmt ".utf8)); add(UInt32(16))
        add(UInt16(1)); add(UInt16(1)); add(UInt32(8000)); add(UInt32(16000)); add(UInt16(2)); add(UInt16(16))
        file.append(Data("data".utf8)); add(size)
        file.append(Data(count: Int(size)))
        return file
    }

    /// Ogg Opus in pages of one second and 34 KB, as LMS makes them.
    static func opus(seconds: Int) -> Data {
        var file = Data()
        func page(_ packets: [Data], granule: UInt64, flags: UInt8, number: UInt32) {
            var page = Data("OggS".utf8)
            func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { page.append(contentsOf: $0) } }
            var sizes: [UInt8] = []
            for packet in packets {
                sizes += [UInt8](repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]
            }
            add(UInt8(0)); add(flags); add(granule); add(UInt32(1)); add(number); add(UInt32(0))
            add(UInt8(sizes.count)); page.append(contentsOf: sizes)
            for packet in packets { page.append(packet) }
            var crc: UInt32 = 0
            for byte in page {
                crc ^= UInt32(byte) << 24
                for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
            }
            for i in 0..<4 { page[22 + i] = UInt8(truncatingIfNeeded: crc >> UInt32(8 * i)) }
            file.append(page)
        }
        // Mono, no pre-skip, 48 kHz; then an empty vendor and no comments.
        page([Data("OpusHead".utf8) + Data([1, 1, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0])], granule: 0, flags: 2, number: 0)
        page([Data("OpusTags".utf8) + Data(count: 8)], granule: 0, flags: 0, number: 1)
        let packet = Data([0xF8]) + Data(repeating: 0x55, count: 679)   // 20 ms
        for second in 1...seconds {
            page([Data](repeating: packet, count: 50), granule: UInt64(second) * 48_000,
                 flags: second == seconds ? 4 : 0, number: UInt32(second + 1))
        }
        return file
    }

    private func children(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    /// The servers' folders, by name.
    var serverFolders: [String] { children(root).filter { $0 != "staging" && ServerIdentity(uuid: $0) != nil } }
    /// Files directly in the root (the layout before per-server folders).
    var flatFiles: [String] { children(root).filter { $0 != "staging" && $0 != "addresses.json" && ServerIdentity(uuid: $0) == nil } }
    var addressesFile: URL { root.appendingPathComponent("addresses.json") }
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
        #expect(rig.serverFolders == [Rig.a.uuid, Rig.b.uuid])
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

    @Test func anAddressThatAnswersAsAnotherLMSIsNotUsedAgainUntilAServerIsVerifiedThere() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        rig.disconnect()

        // The same uuid in a reply that does not list us is no reason to stop.
        cache.noteObserved(Rig.a, at: Rig.primary)
        #expect(cache.server == Rig.a)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))

        // The web port says B, without listing our player (SlimProto may lead elsewhere).
        let changes = rig.serverChanges
        cache.noteObserved(Rig.b, at: Rig.primary)
        #expect(rig.serverChanges == changes + 1)   // told inside the call
        #expect(cache.server == nil)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.serverFolders == [Rig.a.uuid])  // neither folder is deleted

        // The probe then times out and the connection drops: the old record does not come back.
        rig.disconnect()
        #expect(cache.server == nil)
        rig.disconnect()
        #expect(cache.server == nil)
        #expect(cache.fileURL(forIndex: 0) == nil)

        // Nor at the next launch with no network.
        let offline = rig.cache()
        #expect(offline.server == nil)
        #expect(!offline.hasSavedCopies)
        #expect(rig.serverFolders == [Rig.a.uuid])

        // A verified here again: usable again, also offline.
        rig.verify(Rig.a)
        #expect(offline.server == Rig.a)
        #expect(rig.bytes(offline, index: 0) == Rig.audio(0xAA))
        rig.disconnect()
        #expect(rig.bytes(rig.cache(), index: 0) == Rig.audio(0xAA))
    }

    @Test func everyUsableReplyOfTheProbeIsReportedAlsoOnesItAsksAgain() async {
        // B answers three times without listing us, then nothing: only the
        // last attempt's result used to be reported, and that is "unknown".
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        rig.disconnect()   // reconnected to the same address: the probe below is this connection's

        let token = ServerIdentityProbe.Token(
            connectionEpoch: 7,
            target: ServerIdentityProbe.Target(host: Rig.primary.host, webPort: Rig.primary.webPort, slimProtoPort: 3483, webUseHTTPS: false))
        var replies: [(ServerIdentityProbe.Transport) -> Void] = []
        var retries: [() -> Void] = []
        var observed: [ServerIdentity] = []
        var outcomes: [ServerIdentityProbe.Outcome] = []
        let probe = ServerIdentityProbe(environment: ServerIdentityProbe.Environment(
            token: { token },
            playerMAC: { "02:00:00:00:00:01" },
            send: { _, _, completion in replies.append(completion); return nil },
            schedule: { _, work in retries.append(work) },
            deliver: { _, outcome in outcomes.append(outcome) },
            observe: { token, identity in
                observed.append(identity)
                cache.noteObserved(identity, at: token.endpoint)
            }))
        probe.start()
        let unlisted: [String: Any] = ["result": ["uuid": Rig.b.uuid]]
        replies[0](ServerIdentityProbe.Transport(statusCode: 200, json: unlisted))
        #expect(observed == [Rig.b])
        #expect(outcomes.isEmpty)          // asked again, nothing delivered
        #expect(cache.server == nil)       // and A's copies are already not this address's
        retries[0]()
        replies[1](ServerIdentityProbe.Transport(statusCode: 200, json: unlisted))
        retries[1]()
        replies[2](ServerIdentityProbe.Transport(statusCode: 200, json: unlisted))
        retries[2]()
        replies[3](ServerIdentityProbe.Transport(statusCode: nil, json: nil))   // a timeout
        #expect(outcomes == [.unknown(.noUsableReply)])
        #expect(observed == [Rig.b, Rig.b, Rig.b])

        rig.disconnect()
        #expect(cache.server == nil)
        #expect(rig.cache().server == nil)
        #expect(rig.serverFolders == [Rig.a.uuid])
    }

    @Test func aRecordThatCannotBeReadDeletesNothing() async {
        let rig = Rig()
        let both: Set = [Rig.primary, Rig.backup]
        rig.settings(Rig.primary, configured: both)
        let cache = rig.cache()
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        #expect(FileManager.default.fileExists(atPath: rig.addressesFile.path))

        // addresses.json is damaged; the next launch fails over to the backup, another LMS.
        try? Data("{ not json".utf8).write(to: rig.addressesFile)
        rig.settings(Rig.backup, configured: both)
        let relaunched = rig.cache()
        #expect(relaunched.server == nil)          // nothing plays on a record that cannot be read
        rig.verify(Rig.b)
        #expect(relaunched.server == Rig.b)
        #expect(rig.serverFolders == [Rig.a.uuid]) // A's folder may be the primary's: kept
        #expect(relaunched.fileURL(forIndex: 0) == nil)

        // The same with the file gone, and with the backup switched off:
        // a folder no record names is never deleted for whose it might be.
        try? FileManager.default.removeItem(at: rig.addressesFile)
        rig.settings(Rig.backup)
        let again = rig.cache()
        rig.verify(Rig.b)
        #expect(again.server == Rig.b)
        #expect(rig.serverFolders == [Rig.a.uuid])

        // Back on the primary, verified: its copies are its own again.
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        #expect(rig.bytes(again, index: 0) == Rig.audio(0xAA))
    }

    // MARK: - Copies saved before per-server folders

    @Test func copiesOfBuildsBeforePerServerFoldersAreDeletedNotAdopted() async {
        let rig = Rig()
        rig.writeLegacy(server: "192.0.2.10:3483", ids: ["42", "43"])
        try? FileManager.default.createDirectory(at: rig.root.appendingPathComponent("staging"), withIntermediateDirectories: true)
        try? Data(count: 10).write(to: rig.root.appendingPathComponent("staging/left.part"))
        #expect(rig.staged == ["left.part"])
        rig.defaults.set(["192.0.2.10:3483": "opus", Rig.b.uuid: "mp3"], forKey: "LifeboatFlacVariants")
        #expect(rig.flatFiles.count == 5)
        rig.settings(Rig.primary)
        let cache = rig.cache()

        // Gone at the first run, before any server is known...
        #expect(rig.flatFiles.isEmpty)
        #expect(rig.staged.isEmpty)
        #expect(rig.serverFolders.isEmpty)
        #expect(cache.server == nil)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(!cache.hasSavedCopies)
        // ...with what was learned under the old server name; a uuid's entry stays.
        #expect(rig.defaults.dictionary(forKey: "LifeboatFlacVariants") as? [String: String] == [Rig.b.uuid: "mp3"])

        // The server at their address verifies: nothing of them is its copy.
        rig.verify(Rig.a)
        #expect(cache.server == Rig.a)
        #expect(cache.plan.isEmpty)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.serverFolders.isEmpty)
        // The queue is downloaded again, from the verified server.
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c42"), Rig.track(1, id: "43", cover: "c43")])
        #expect(rig.started.count == 1)
        await rig.finish(0, byte: 0xAA)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))   // not the old file's 0x1E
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

    @Test func anAnswerFromAnotherServerThanTheOneAskedIsNotKept() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1"), Rig.track(1, id: "43", cover: "c1")])
        #expect(rig.started[0].request.cachePolicy == .reloadIgnoringLocalCacheData)

        // The download was redirected to another host: its bytes are that host's.
        await rig.finish(0, byte: 0xEE, answeredBy: URL(string: "http://elsewhere.invalid/music/42/download")!)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.staged.isEmpty)
        // Another port of the same host is another origin too.
        await rig.finish(1, byte: 0xEE, answeredBy: URL(string: "http://server.invalid:9001/music/43/download")!)
        #expect(cache.fileURL(forIndex: 1) == nil)
        // Not asked again this launch.
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1"), Rig.track(1, id: "43", cover: "c1")])
        #expect(rig.started.count == 2)

        // A cover: the same.
        rig.plan(cache, [Rig.track(0, id: "44", cover: "c1")])
        await rig.finish(2, byte: 0xAA)
        #expect(rig.covers.count == 1)
        #expect(rig.covers[0].request.cachePolicy == .reloadIgnoringLocalCacheData)
        await rig.finishCover(0, answeredBy: URL(string: "https://server.invalid/music/c1/cover_600x600.jpg")!)
        #expect(cache.artworkURL(forIndex: 0) == nil)
        rig.plan(cache, [Rig.track(0, id: "44", cover: "c1")])
        await rig.finishCover(1)
        #expect(cache.artworkURL(forIndex: 0) != nil)
    }

    @Test func anOldCoverRequestEndingLeavesANewerOneForTheSameCoverInFlight() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        await rig.finish(0, byte: 0xAA)
        #expect(rig.covers.count == 1)      // request 0, on the first connection

        rig.disconnect()
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        #expect(rig.covers.count == 2)      // request 1: the first one's connection is gone
        await rig.finishCover(0)            // the old one ends: not kept...
        #expect(cache.artworkURL(forIndex: 0) == nil)
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c1")])
        #expect(rig.covers.count == 2)      // ...and request 1 still counts as in flight
        await rig.finishCover(1)
        #expect(cache.artworkURL(forIndex: 0) != nil)

        // removeAll() forgets what was in flight: asked again afterwards, and the old answer is not kept.
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c2")])
        #expect(rig.covers.count == 3)
        cache.removeAll()
        rig.plan(cache, [Rig.track(0, id: "42", cover: "c2")])
        await rig.finish(1, byte: 0xAB)
        #expect(rig.covers.count == 4)
        await rig.finishCover(2)
        #expect(cache.artworkURL(forIndex: 0) == nil)
        await rig.finishCover(3)
        #expect(cache.artworkURL(forIndex: 0) != nil)
    }

    @Test func aCopyThatCannotBePlayedIsRememberedForItsServerOnly() async {
        let rig = Rig()
        let both: Set = [Rig.primary, Rig.backup]
        let cache = rig.cache()
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        cache.markCopyUnusable(forIndex: 0)
        #expect(cache.copyIsUnusable(forIndex: 0))

        // The other server's track 42 is another song, and its copy is not marked.
        rig.settings(Rig.backup, configured: both)
        rig.verify(Rig.b)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(1, byte: 0xBB)
        #expect(!cache.copyIsUnusable(forIndex: 0))
        rig.settings(Rig.primary, configured: both)
        rig.verify(Rig.a)
        #expect(cache.copyIsUnusable(forIndex: 0))
        // Removed with the copies.
        cache.removeAll()
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(2, byte: 0xAA)
        #expect(!cache.copyIsUnusable(forIndex: 0))
    }

    // MARK: - Which server the coordinator names

    @Test func theServerNamedForTheCopiesFollowsTheSocketNotOnlySettings() {
        typealias Target = ServerIdentityProbe.Target
        let a = Target(host: "192.0.2.10", webPort: 9000, slimProtoPort: 3483, webUseHTTPS: false)
        let b = Target(host: "192.0.2.20", webPort: 9000, slimProtoPort: 3483, webUseHTTPS: false)
        let both: Set = [a.endpoint, b.endpoint]
        func endpoint(settings: Target?, session: Target?, verified: ServerIdentity? = nil) -> ServerEndpoint? {
            LifeboatCache.Connection.resolve(
                settings: settings, session: session,
                verified: verified.map { .init(identity: $0, connectionEpoch: 1) }, configured: both).endpoint
        }
        // A launch with no connection yet: the server in Settings.
        #expect(endpoint(settings: a, session: nil) == a.endpoint)
        // An outage, or a reconnect whose probe is out: the session's server, which Settings still name.
        #expect(endpoint(settings: a, session: a) == a.endpoint)
        // A socket opened to A connected after Settings moved to B: its session
        // is A's, and B's copies are not exposed for it (nor A's for B).
        #expect(endpoint(settings: b, session: a) == nil)
        // A failover or an edit while the session was on A: the same.
        #expect(endpoint(settings: b, session: a) == nil)
        // Only the web port or the scheme edited: not the address the session is on.
        #expect(endpoint(settings: Target(host: "192.0.2.10", webPort: 9002, slimProtoPort: 3483, webUseHTTPS: false), session: a) == nil)
        #expect(endpoint(settings: Target(host: "192.0.2.10", webPort: 9000, slimProtoPort: 3483, webUseHTTPS: true), session: a) == nil)
        // Verified on the current connection (which is to the server in Settings): that one.
        #expect(endpoint(settings: b, session: b, verified: Rig.b) == b.endpoint)
        // No server set.
        #expect(endpoint(settings: nil, session: a) == nil)
        #expect(LifeboatCache.Connection.resolve(settings: nil, session: a, verified: nil, configured: both).configured.isEmpty)
    }

    // MARK: - Whose copy is in use

    @Test func aCopyOfAServerThatIsNotExposedAnyMoreIsStaleAtOnceAndStoppedOnce() {
        var ownership = CopyOwnership()
        let claimA = ownership.started(for: Rig.a)
        #expect(ownership.holds(claimA))

        // Still A (a disconnect in an outage): nothing to stop.
        ownership.serverChanged(to: Rig.a, copyInUse: true, offlineState: true)
        #expect(ownership.stale == nil)
        #expect(ownership.holds(claimA))

        // Another server, or none: the claim is void in the same call.
        ownership.serverChanged(to: Rig.b, copyInUse: true, offlineState: false)
        #expect(!ownership.holds(claimA))
        #expect(ownership.stale == CopyOwnership.Stale(audio: true))

        // The stop runs before B's copy starts (every start settles first)...
        #expect(ownership.settle() == CopyOwnership.Stale(audio: true))
        let claimB = ownership.started(for: Rig.b)
        // ...so the stop that was put off to the next turn finds nothing, and B's copy plays on.
        #expect(ownership.settle() == nil)
        #expect(ownership.holds(claimB))
        #expect(!ownership.holds(claimA))   // a late result for A's copy is still not acted on
    }

    @Test func aLateResultForAnEarlierCopyIsNotTheCurrentOnes() {
        var ownership = CopyOwnership()
        // A splice into a copy is under way; the server changes and changes back.
        let first = ownership.started(for: Rig.a)
        ownership.serverChanged(to: nil, copyInUse: true, offlineState: true)
        ownership.serverChanged(to: Rig.a, copyInUse: true, offlineState: true)
        #expect(!ownership.holds(first))
        #expect(ownership.stale?.audio == true)   // it is stopped all the same
        _ = ownership.settle()
        // The same server's copy started again is another claim.
        let second = ownership.started(for: Rig.a)
        #expect(second != first)
        #expect(!ownership.holds(first))
        // The session ends (Reset All Settings): no claim is held, and none made before comes back.
        ownership.ended()
        #expect(!ownership.holds(second))
        #expect(ownership.started(for: Rig.a) != second)

        // Only the offline bookkeeping was in use (paused offline, no copy decoding): stopped without touching the audio.
        var paused = CopyOwnership()
        paused.serverChanged(to: nil, copyInUse: false, offlineState: true)
        #expect(paused.settle() == CopyOwnership.Stale(audio: false))
        // Nothing in use: nothing to stop.
        var idle = CopyOwnership()
        idle.serverChanged(to: Rig.b, copyInUse: false, offlineState: false)
        #expect(idle.stale == nil)
    }

    /// LMS stops a copy (strm q): its late results are not wanted, but its
    /// audio is still in the paused push stream. That is another server's
    /// audio after a change of server, though nothing is "in use".
    @Test func aStoppedCopysBufferedAudioIsStillItsServersUntilItIsFreed() {
        var ownership = CopyOwnership()
        let claim = ownership.started(for: Rig.a)
        ownership.ended()                       // strm q
        #expect(!ownership.holds(claim))        // a splice still under way starts nothing
        #expect(ownership.bufferedOwner == Rig.a)

        // Same server again (a reconnect): the paused audio may be resumed.
        ownership.serverChanged(to: Rig.a, copyInUse: false, offlineState: false)
        #expect(ownership.stale == nil)

        // Another server: the buffered audio is stale, and freeing it ends the ownership.
        ownership.serverChanged(to: Rig.b, copyInUse: false, offlineState: false)
        #expect(ownership.stale == CopyOwnership.Stale(audio: true))
        #expect(ownership.settle() == CopyOwnership.Stale(audio: true))
        #expect(ownership.bufferedOwner == nil)
        ownership.serverChanged(to: Rig.a, copyInUse: false, offlineState: false)
        #expect(ownership.stale == nil)         // nothing is left to stop

        // Freed at the stop itself (the coordinator does, for a copy): a later change finds nothing.
        var freed = CopyOwnership()
        _ = freed.started(for: Rig.a)
        freed.ended()
        freed.bufferReleased()
        freed.serverChanged(to: Rig.b, copyInUse: false, offlineState: false)
        #expect(freed.stale == nil)

        // LMS's stream follows a copy gaplessly: the claim ends, the copy's audio still plays out.
        var followed = CopyOwnership()
        let before = followed.started(for: Rig.a)
        followed.ended()
        #expect(!followed.holds(before))
        followed.serverChanged(to: nil, copyInUse: true, offlineState: false)
        #expect(followed.stale == CopyOwnership.Stale(audio: true))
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
        // A download that was staged, and a stray file in the root.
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

    /// A reconnect whose probe is still out: the copies are exposed to play
    /// on, but nothing says the server is verified, whatever was verified
    /// at this address earlier in the launch (a start of a copy waits for
    /// the probe of this connection: `CopyPlaybackDecision`).
    @Test func aServerVerifiedOnAnEarlierConnectionIsNotVerifiedOnTheNextOne() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)
        let first = cache.token
        #expect(first != nil)

        rig.disconnect()
        #expect(cache.server == Rig.a)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xAA))
        #expect(cache.token == nil)

        // Verified again on the new connection: another token, the old one is void.
        rig.verify(Rig.a)
        #expect(cache.token != nil)
        #expect(cache.token != first)
    }

    /// Keep Playing Offline turned off and on again on the same connection
    /// (bd 92bz.3, review 2): the clear leaves nothing on disk, so the
    /// address must be written again with the first plan accepted after it,
    /// or the new copies play at no launch without the network.
    @Test func copiesSavedAfterAClearOnTheSameConnectionPlayAtAnOfflineLaunch() async {
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA)

        cache.removeAll()                      // Off
        #expect(rig.plan(cache, [Rig.track(0, id: "43")]))   // On: the first plan after it, same connection
        await rig.finish(1, byte: 0xBB)
        #expect(rig.bytes(cache, index: 0) == Rig.audio(0xBB))

        // The app is closed and opened with no network.
        rig.disconnect()
        let offline = rig.cache()
        #expect(offline.server == Rig.a)
        #expect(offline.token == nil)
        #expect(rig.bytes(offline, index: 0) == Rig.audio(0xBB))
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

    // MARK: - Transcodes cut short

    /// A plan of one FLAC song streamed as Opus, whose downloads bring `seconds` of audio each.
    private func download(_ seconds: [Double], ofSongLasting duration: Double) async -> (rig: Rig, cache: LifeboatCache) {
        _ = AudioManager.shared   // BASS is started
        let rig = Rig()
        let cache = rig.cache()
        rig.settings(Rig.primary)
        rig.verify(Rig.a)
        rig.plan(cache, [Rig.track(0, id: "42", duration: duration, type: "flc")], flacStreamsAs: "Opus")
        for (n, length) in seconds.enumerated() where n < rig.started.count {
            await rig.finish(n, file: Rig.wav(seconds: length))
        }
        return (rig, cache)
    }

    /// LMS ends the answer normally when its transcoder dies.
    @Test func aSongCutShortIsFetchedAgainAndTheCompleteOneKept() async throws {
        let (rig, cache) = await download([12], ofSongLasting: 60)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.staged.isEmpty)
        try #require(rig.started.count == 2)
        await rig.finish(1, file: Rig.wav(seconds: 60))
        #expect(rig.bytes(cache, index: 0) == Rig.wav(seconds: 60))
        #expect(rig.started.count == 2)
    }

    /// The server's duration is wrong: the song must not be fetched for ever.
    @Test func aSongThatEndsAtTheSamePlaceTwiceIsComplete() async {
        let (rig, cache) = await download([50, 50], ofSongLasting: 60)
        #expect(rig.bytes(cache, index: 0) == Rig.wav(seconds: 50))
        #expect(rig.started.count == 2)
    }

    @Test func aSongCutShortTwiceIsNotKeptNorAskedForAgain() async {
        let (rig, cache) = await download([12, 30], ofSongLasting: 60)
        rig.plan(cache, [Rig.track(0, id: "42", duration: 60, type: "flc")], flacStreamsAs: "Opus")
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.staged.isEmpty)
        #expect(rig.started.count == 2)
    }

    @Test func aSongAboutAsLongAsLMSSaysOrOfUnknownLengthIsKeptAtOnce() async {
        for duration in [61.5, 58, 0] {
            let (rig, cache) = await download([60], ofSongLasting: duration)
            #expect(cache.fileURL(forIndex: 0) != nil)
            #expect(rig.started.count == 1)
        }
    }

    /// A dead transcoder can stop anywhere, also at the end of a large page.
    @Test func theLengthOfACutOggFileIsFoundWhereverItStops() throws {
        _ = AudioManager.shared   // BASS is started
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let song = Rig.opus(seconds: 10)
        for (missing, seconds) in [(0, 10.0), (100, 9.0), (1_000, 9.0), (16_000, 9.0), (33_000, 9.0)] {
            try song.dropLast(missing).write(to: file)
            let found = try #require(LifeboatCache.secondsOfAudio(atPath: file.path), "\(missing) bytes missing")
            #expect(abs(found - seconds) < 0.1, "\(missing) bytes missing")
        }
    }
}
