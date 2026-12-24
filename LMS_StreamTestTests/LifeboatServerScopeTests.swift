// File: LifeboatServerScopeTests.swift
// Saved copies belong to the server they were downloaded from (bd 92bz.3):
// two servers use the same track ids for different songs. The real
// LifeboatCache, with its folder in a temporary directory and the downloads
// answered by the test.
import Foundation
import Testing
@testable import LMS_StreamTest

private final class ScopeRig {
    final class FakeTask: LifeboatDownloadTask {
        var cancelled = false
        var resumes = 0
        var suspends = 0
        func resume() { resumes += 1 }
        func suspend() { suspends += 1 }
        func cancel() { cancelled = true }
    }
    struct Started {
        let request: URLRequest
        let task: FakeTask
        let finish: (URL?, URLResponse?, Error?) -> Void
    }

    static let a = "server-a:3483"
    static let b = "server-b:3483"

    let base = FileManager.default.temporaryDirectory.appendingPathComponent("lifeboat-\(UUID().uuidString)")
    var root: URL { base.appendingPathComponent("Lifeboat", isDirectory: true) }
    var connected = ScopeRig.a
    var started: [Started] = []

    init() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    /// A cache on the rig's folder: a new one is a relaunch.
    func cache(maxBytes: Int64 = LifeboatCache.maxBytes) -> LifeboatCache {
        LifeboatCache(directory: root, maxBytes: maxBytes, connectedServer: { [unowned self] in self.connected },
                      startDownload: { [unowned self] request, finish in
                          let task = FakeTask()
                          self.started.append(Started(request: request, task: task, finish: finish))
                          return task
                      })
    }

    static func track(_ index: Int, id: String, title: String = "", cover: String? = nil,
                      duration: Double = 5, type: String? = nil) -> LifeboatCache.Track {
        LifeboatCache.Track(index: index, id: id, title: title, artist: "", album: "", duration: duration, remote: false,
                            coverID: cover, sourceType: type)
    }

    /// `flacStreamsAs`: the stream is a FLAC file's, in this format (what FLAC copies follow).
    func plan(_ cache: LifeboatCache, server: String, _ tracks: [LifeboatCache.Track], mayDownload: Bool = true,
              flacStreamsAs: String? = nil) {
        cache.update(upcoming: tracks, elapsed: 0, streamFormat: flacStreamsAs ?? "MP3",
                     streamSourceType: flacStreamsAs == nil ? nil : "flc", server: server,
                     mayDownload: { mayDownload })
    }

    /// Download number `n` comes back with `count` bytes of `byte`.
    func finish(_ n: Int, byte: UInt8, count: Int = 20_000, status: Int = 200) async {
        let incoming = base.appendingPathComponent("incoming-\(UUID().uuidString)")
        try? Data(repeating: byte, count: count).write(to: incoming)
        let response = HTTPURLResponse(url: started[n].request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
        started[n].finish(incoming, response, nil)
        await settle()
    }

    /// The cache finishes a download on the main queue.
    func settle() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    func bytes(_ cache: LifeboatCache, index: Int) -> Data? {
        cache.fileURL(forIndex: index).flatMap { try? Data(contentsOf: $0) }
    }

    /// The folders in the cache's folder (one per server).
    var serverFolders: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    var rootFileNames: Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []))
            .subtracting(serverFolders.map(\.lastPathComponent))
    }
}

@MainActor
struct LifeboatServerScopeTests {
    @Test func theSameTrackIDOnAnotherServerIsNotThisServersCopy() async {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42", title: "Song on A")])
        await rig.finish(0, byte: 0xAA)
        #expect(rig.bytes(cache, index: 0) == Data(repeating: 0xAA, count: 20_000))

        rig.connected = ScopeRig.b
        rig.plan(cache, server: ScopeRig.b, [ScopeRig.track(0, id: "42", title: "Song on B")])
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(cache.savedCopy(forIndex: 0) == nil)
        #expect(!cache.hasSavedCopies)
        // ... nor after a relaunch.
        let relaunched = rig.cache()
        #expect(relaunched.server == ScopeRig.b)
        #expect(relaunched.fileURL(forIndex: 0) == nil)

        // B's own download is B's copy.
        #expect(rig.started.count == 2)
        await rig.finish(1, byte: 0xBB)
        #expect(rig.bytes(cache, index: 0) == Data(repeating: 0xBB, count: 20_000))
        #expect(rig.bytes(rig.cache(), index: 0) == Data(repeating: 0xBB, count: 20_000))
    }

    @Test func aDownloadFromTheOldServerThatCompletesAfterTheSwitchIsDropped() async {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42")])
        #expect(rig.started.count == 1)

        rig.connected = ScopeRig.b
        rig.plan(cache, server: ScopeRig.b, [ScopeRig.track(0, id: "42")])
        #expect(rig.started[0].task.cancelled)
        #expect(rig.started.count == 2)   // B's own download of its track 42

        // A's download had its bytes already: they arrive after the switch.
        await rig.finish(0, byte: 0xAA)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.rootFileNames == ["plan.json"])   // nothing left staged
        #expect(!rig.started[1].task.cancelled)
        #expect(cache.downloadSummary.pendingCount == 1)   // B's is still the one in flight

        await rig.finish(1, byte: 0xBB)
        #expect(rig.bytes(cache, index: 0) == Data(repeating: 0xBB, count: 20_000))
        #expect(rig.started.count == 2)
    }

    @Test func aPlanForAServerWeAreNoLongerOnDownloadsNothing() {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.connected = ScopeRig.b
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42")])
        #expect(rig.started.isEmpty)
    }

    @Test func aRelaunchKeepsThisServersCopies() async {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42"), ScopeRig.track(1, id: "43")])
        await rig.finish(0, byte: 0xA0)
        await rig.finish(1, byte: 0xA1)

        let relaunched = rig.cache()
        #expect(relaunched.server == ScopeRig.a)
        #expect(rig.bytes(relaunched, index: 0) == Data(repeating: 0xA0, count: 20_000))
        #expect(rig.bytes(relaunched, index: 1) == Data(repeating: 0xA1, count: 20_000))
        // The same plan again downloads nothing.
        rig.plan(relaunched, server: ScopeRig.a, [ScopeRig.track(0, id: "42"), ScopeRig.track(1, id: "43")])
        #expect(rig.started.count == 2)
    }

    @Test func aSongQueuedTwiceIsDownloadedOnce() async {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a,
                 [ScopeRig.track(0, id: "7"), ScopeRig.track(1, id: "8"), ScopeRig.track(2, id: "7")])
        #expect(cache.downloadSummary.pendingCount == 2)
        await rig.finish(0, byte: 0x07)
        await rig.finish(1, byte: 0x08)
        await rig.settle()
        #expect(rig.started.count == 2)
        #expect(cache.fileURL(forIndex: 0) != nil)
        #expect(cache.fileURL(forIndex: 0) == cache.fileURL(forIndex: 2))
        #expect(rig.bytes(cache, index: 1) == Data(repeating: 0x08, count: 20_000))
        #expect(cache.downloadSummary.savedCount == 3)
    }

    @Test func theStorageCapCountsEveryServersFolder() async {
        let rig = ScopeRig()
        let cache = rig.cache(maxBytes: 30_000)
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "1"), ScopeRig.track(1, id: "2")])
        await rig.finish(0, byte: 1)
        await rig.finish(1, byte: 2)
        #expect(LifeboatCache.storageUsed(in: rig.root) >= 40_000)

        // B's songs have the same ids: A's copies are not theirs, and their
        // bytes no longer count once they are gone.
        rig.connected = ScopeRig.b
        rig.plan(cache, server: ScopeRig.b,
                 [ScopeRig.track(0, id: "1"), ScopeRig.track(1, id: "2"), ScopeRig.track(2, id: "3")])
        #expect(rig.serverFolders.count == 1)
        #expect(LifeboatCache.storageUsed(in: rig.root) < 30_000)
        #expect(rig.started.count == 3)
        await rig.finish(2, byte: 3)
        #expect(rig.started.count == 4)
        await rig.finish(3, byte: 4)
        // 40 kB of copies in the server's folder: over the cap, the third waits.
        #expect(rig.started.count == 4)
        #expect(cache.downloadSummary.storageFull)
        #expect(LifeboatCache.storageUsed(in: rig.root) >= 40_000)
    }

    @Test func copiesFromBeforeTheFoldersAreDiscarded() throws {
        let rig = ScopeRig()
        // What an older build left: files named by id alone, next to the plan.
        let plan = #"{"tracks":[{"index":0,"id":"42","title":"","artist":"","album":"","duration":5,"remote":false,"coverID":"9"}],"streamFormat":"MP3","replayGainApplied":false,"server":"server-a:3483"}"#
        try Data(plan.utf8).write(to: rig.root.appendingPathComponent("plan.json"))
        for name in ["42.audio", "42.opus.audio", "9.art", "left-over.part"] {
            try Data(repeating: 0xEE, count: 20_000).write(to: rig.root.appendingPathComponent(name))
        }

        let cache = rig.cache()
        #expect(cache.plan.map(\.id) == ["42"])
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(cache.artworkURL(forIndex: 0) == nil)
        #expect(rig.rootFileNames == ["plan.json"])
        #expect(LifeboatCache.storageUsed(in: rig.root) < 20_000)

        // The server's next plan downloads the song again.
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42")])
        #expect(rig.started.count == 1)
    }

    @Test func coversBelongToTheirServerToo() throws {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42", cover: "c1")], mayDownload: false)
        let folder = try #require(rig.serverFolders.first)
        try Data(repeating: 0xAA, count: 100).write(to: folder.appendingPathComponent("c1.art"))
        #expect(cache.artworkURL(forIndex: 0) != nil)

        rig.connected = ScopeRig.b
        rig.plan(cache, server: ScopeRig.b, [ScopeRig.track(0, id: "42", cover: "c1")], mayDownload: false)
        #expect(cache.artworkURL(forIndex: 0) == nil)
    }

    @Test func aFormatChangeDuringADownloadQueuesTheNewVariant() async {
        // update() records what FLAC streams as per server in UserDefaults.
        let learned = UserDefaults.standard.object(forKey: "LifeboatFlacVariants")
        defer { UserDefaults.standard.set(learned, forKey: "LifeboatFlacVariants") }
        let rig = ScopeRig()
        let cache = rig.cache()
        let queue = [ScopeRig.track(0, id: "42", type: "flc")]
        rig.plan(cache, server: ScopeRig.a, queue)   // nothing learned: the original file
        #expect(rig.started.count == 1)
        #expect(rig.started[0].request.url?.path == "/music/42/download")

        // A FLAC streams as Opus: the copy wanted is the Opus one now.
        rig.plan(cache, server: ScopeRig.a, queue, flacStreamsAs: "Opus")
        #expect(rig.started[0].task.cancelled)
        #expect(rig.started.count == 2)
        #expect(rig.started.last?.request.url?.path == "/music/42/download.lyo")
        #expect(cache.downloadSummary.pendingCount == 1)

        await rig.finish(0, byte: 0xF1)   // the original, late: not kept
        #expect(cache.fileURL(forIndex: 0) == nil)
        await rig.finish(1, byte: 0x09)
        #expect(cache.fileURL(forIndex: 0)?.lastPathComponent == "42.opus.audio")
        #expect(rig.bytes(cache, index: 0) == Data(repeating: 0x09, count: 20_000))
        #expect(rig.started.count == 2)
    }

    @Test func aRejectedDownloadDoesNotHoldTheQueueAtTheCap() async {
        let rig = ScopeRig()
        let cache = rig.cache(maxBytes: 30_000)
        rig.plan(cache, server: ScopeRig.a,
                 [ScopeRig.track(0, id: "1", duration: 100), ScopeRig.track(1, id: "2")])
        // 40 kB for 100 s is no song: not kept. Its bytes are gone before the
        // next download asks whether there is room.
        await rig.finish(0, byte: 1, count: 40_000)
        #expect(cache.fileURL(forIndex: 0) == nil)
        #expect(rig.rootFileNames == ["plan.json"])
        #expect(rig.started.count == 2)
        #expect(!cache.downloadSummary.storageFull)
    }

    @Test func holdingSuspendsTheDownloadInFlightOnceAndStartsNoOther() async {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "1"), ScopeRig.track(1, id: "2")])
        let first = rig.started[0].task
        #expect(first.resumes == 1 && first.suspends == 0)

        cache.holdDownloads(true)
        cache.holdDownloads(true)
        #expect(first.suspends == 1 && first.resumes == 1)
        cache.holdDownloads(false)
        cache.holdDownloads(false)
        #expect(first.suspends == 1 && first.resumes == 2)
        #expect(rig.started.count == 1)   // still the one download

        // Held when it completes: the next one waits for the release.
        cache.holdDownloads(true)
        await rig.finish(0, byte: 1)
        #expect(cache.fileURL(forIndex: 0) != nil)
        #expect(rig.started.count == 1)
        cache.holdDownloads(false)
        #expect(rig.started.count == 2)
        #expect(rig.started[1].task.resumes == 1 && rig.started[1].task.suspends == 0)
        #expect(first.resumes == 2)   // a finished download is not resumed
    }

    @Test func anotherServersFolderCountsAgainstTheCapWhileItExists() async throws {
        let rig = ScopeRig()
        let cache = rig.cache(maxBytes: 30_000)
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "1"), ScopeRig.track(1, id: "2")])
        // Two server folders at once (the plan's next update removes the other).
        let other = rig.root.appendingPathComponent("other.server", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data(repeating: 0xEE, count: 40_000).write(to: other.appendingPathComponent("1.audio"))
        #expect(rig.serverFolders.count == 2)

        await rig.finish(0, byte: 1)
        #expect(cache.fileURL(forIndex: 0) != nil)
        #expect(rig.started.count == 1)   // 60 kB in two folders: over the 30 kB cap
        #expect(cache.downloadSummary.storageFull)
        #expect(cache.fileURL(forIndex: 1) == nil)   // the other folder's "1.audio"/"2.audio" are not ours

        // The next plan removes the other server's folder: room again.
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "1"), ScopeRig.track(1, id: "2")])
        #expect(rig.serverFolders.count == 1)
        #expect(rig.started.count == 2)
    }

    @Test func aFailedDownloadOnOneServerDoesNotBlockTheOther() async {
        let rig = ScopeRig()
        let cache = rig.cache()
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42")])
        await rig.finish(0, byte: 0xAA, count: 10)   // too short for 5 s: not kept, not again this launch
        rig.plan(cache, server: ScopeRig.a, [ScopeRig.track(0, id: "42")])
        #expect(rig.started.count == 1)

        rig.connected = ScopeRig.b
        rig.plan(cache, server: ScopeRig.b, [ScopeRig.track(0, id: "42")])
        #expect(rig.started.count == 2)
    }
}

/// Which server's copies the recovery paths may use (SlimProtoCoordinator.copiesBelongToSession).
struct CopyOwnershipTests {
    private let a = "server-a:3483", b = "server-b:3483"

    @Test func theServerWeStreamFromOwnsTheCopies() {
        #expect(SlimProtoCoordinator.copiesBelong(planServer: a, sessionServer: a, settingsServer: a))
    }

    // Switched to B and connected; A's plan is installed until B's first plan
    // reply. A cut B stream, an offline Next, a failed splice: none is A's song.
    @Test func afterASwitchTheOldServersPlanIsNotOurs() {
        #expect(!SlimProtoCoordinator.copiesBelong(planServer: a, sessionServer: b, settingsServer: b))
    }

    // Riding out an outage on A: the session is A's although Settings point
    // elsewhere (a manual Switch, the backup) until that server is reached.
    @Test func anOfflineSessionKeepsItsCopiesWhateverSettingsSay() {
        #expect(SlimProtoCoordinator.copiesBelong(planServer: a, sessionServer: a, settingsServer: b))
    }

    // Launched with no server: the copies of the server in Settings, no other.
    @Test func beforeAnyConnectionSettingsDecide() {
        #expect(SlimProtoCoordinator.copiesBelong(planServer: a, sessionServer: nil, settingsServer: a))
        #expect(!SlimProtoCoordinator.copiesBelong(planServer: a, sessionServer: nil, settingsServer: b))
    }

    @Test func aPlanWithNoServerIsNobodys() {
        #expect(!SlimProtoCoordinator.copiesBelong(planServer: nil, sessionServer: nil, settingsServer: a))
        #expect(!SlimProtoCoordinator.copiesBelong(planServer: nil, sessionServer: a, settingsServer: a))
    }
}

/// Which queue reply may become the plan (SlimProtoCoordinator.planReply).
struct PlanReplyTests {
    private let a = "a:3483", b = "b:3483"
    private let connection = Date(timeIntervalSince1970: 1_000)

    private func applies(_ stamp: StatusPollGate.Stamp, _ gate: inout StatusPollGate, server: String? = nil,
                         connection: Date? = nil, live: Bool = true, copyActive: Bool = false) -> Bool {
        reply(stamp, &gate, session: server ?? a, settings: server ?? a, connection: connection,
              live: live, copyActive: copyActive) == .apply
    }

    private func reply(_ stamp: StatusPollGate.Stamp, _ gate: inout StatusPollGate, session: String?, settings: String,
                       connection: Date? = nil, live: Bool = true,
                       copyActive: Bool = false) -> SlimProtoCoordinator.PlanReply {
        SlimProtoCoordinator.planReply(stamp, gate: &gate, session: session, settings: settings,
                                       connection: connection ?? self.connection, live: live, copyActive: copyActive)
    }

    // Settings edited to B while the socket is still on A (the sheet is open):
    // A's frames keep the link live and the connection date is A's. Neither a
    // reply asked of A nor one asked at B's address becomes the plan, and none
    // is asked again: the connect that follows the edit plans.
    @Test func settingsNamingAnotherServerThanTheSocketAcceptNoPlan() {
        var gate = StatusPollGate()
        let askedOfA = gate.stamp(server: a, connection: connection)
        let askedAtB = gate.stamp(server: b, connection: connection)
        #expect(reply(askedOfA, &gate, session: a, settings: b) == .drop)
        #expect(reply(askedAtB, &gate, session: a, settings: b) == .drop)
        #expect(reply(askedAtB, &gate, session: nil, settings: b) == .drop)
        // Settings back on A: A's own reply still applies (nothing was admitted meanwhile).
        #expect(reply(askedOfA, &gate, session: a, settings: a) == .apply)
    }

    @Test func noPlanIsAskedWhileSettingsAndTheSocketDisagree() {
        #expect(SlimProtoCoordinator.onlineServer(session: a, settings: b) == nil)
        #expect(SlimProtoCoordinator.onlineServer(session: nil, settings: a) == nil)
        #expect(SlimProtoCoordinator.onlineServer(session: a, settings: a) == a)
    }

    // A current reply that arrives while the link is silent or a copy decodes
    // is asked again once that has passed; one older than the plan in place,
    // or for another server or connection, is not.
    @Test func aCurrentReplyRejectedForAPassingReasonIsAskedAgain() {
        var gate = StatusPollGate()
        let first = gate.stamp(server: a, connection: connection)
        let second = gate.stamp(server: a, connection: connection)
        #expect(reply(second, &gate, session: a, settings: a, live: false) == .retryWhenEligible)
        #expect(reply(second, &gate, session: a, settings: a, copyActive: true) == .retryWhenEligible)
        // Not counted as applied: the same reply still applies when eligible.
        #expect(reply(second, &gate, session: a, settings: a) == .apply)
        #expect(reply(first, &gate, session: a, settings: a, copyActive: true) == .drop)   // older than the plan
        let third = gate.stamp(server: a, connection: connection)
        #expect(reply(third, &gate, session: a, settings: a, connection: connection.addingTimeInterval(5),
                      live: false) == .drop)                                               // another connection
    }

    @Test func aPendingPlanIsAskedOnceItMayRun() {
        typealias C = SlimProtoCoordinator
        #expect(!C.planRefreshDue(pending: false, live: true, copyActive: false, onlineServer: a))
        #expect(!C.planRefreshDue(pending: true, live: false, copyActive: false, onlineServer: a))
        #expect(!C.planRefreshDue(pending: true, live: true, copyActive: true, onlineServer: a))
        #expect(!C.planRefreshDue(pending: true, live: true, copyActive: false, onlineServer: nil))
        #expect(C.planRefreshDue(pending: true, live: true, copyActive: false, onlineServer: a))
    }

    // A slow link: requests 3 s apart, each reply 4 s after its request, so
    // every reply arrives after the next request went out. All apply, in order.
    @Test func repliesSlowerThanTheRequestsStillApply() {
        var gate = StatusPollGate()
        let first = gate.stamp(server: a, connection: connection)    // t = 0
        let second = gate.stamp(server: a, connection: connection)   // t = 3
        let applied1 = applies(first, &gate)                         // t = 4
        let third = gate.stamp(server: a, connection: connection)    // t = 6
        let applied2 = applies(second, &gate)                        // t = 7
        let applied3 = applies(third, &gate)                         // t = 10
        #expect(applied1 && applied2 && applied3)
    }

    @Test func anOlderReplyAfterANewerOneIsDropped() {
        var gate = StatusPollGate()
        let older = gate.stamp(server: a, connection: connection)
        let newer = gate.stamp(server: a, connection: connection)
        let appliedNewer = applies(newer, &gate)
        let appliedOlder = applies(older, &gate)
        #expect(appliedNewer && !appliedOlder)
    }

    // A, B, A again: the reply asked on the first connection to A arrives last.
    @Test func aReplyFromAnotherServerOrConnectionIsDropped() {
        var gate = StatusPollGate()
        let fromA = gate.stamp(server: a, connection: connection)
        let onB = applies(fromA, &gate, server: b, connection: connection.addingTimeInterval(10))
        let backOnA = applies(fromA, &gate, server: a, connection: connection.addingTimeInterval(20))
        #expect(!onB && !backOnA)
        // The new connection's own request applies.
        let again = gate.stamp(server: a, connection: connection.addingTimeInterval(20))
        let appliedAgain = applies(again, &gate, connection: connection.addingTimeInterval(20))
        #expect(appliedAgain)
    }

    // What is checked before asking is checked again when the reply comes: a
    // plan made now would delete the copies that took over meanwhile. Such a
    // reply does not count as applied: a later one still does.
    @Test func aReplyAfterTheCopiesTookOverIsDropped() {
        var gate = StatusPollGate()
        let first = gate.stamp(server: a, connection: connection)
        let second = gate.stamp(server: a, connection: connection)
        let duringCopy = applies(second, &gate, copyActive: true)
        let notLive = applies(second, &gate, live: false)
        let earlierAfterwards = applies(first, &gate)
        #expect(!duringCopy && !notLive && earlierAfterwards)
    }
}

/// Online, the socket's session, Settings and the plan's owner must agree
/// before a copy is chosen for a strm or LMS is moved to one (bd 92bz.3).
struct OnlineCopyOwnershipTests {
    private let a = "server-a:3483", b = "server-b:3483"
    typealias C = SlimProtoCoordinator

    @Test func allThreeAgree() {
        #expect(C.copiesUsableOnline(planServer: a, sessionServer: a, settingsServer: a))
    }

    // Settings edited to B with the socket still on A: A's strm gets no copy
    // (the status that decides would be asked of B), and B's plan, should one
    // be in place, is not A's stream's either.
    @Test func settingsEditedWhileConnectedChooseNoCopy() {
        #expect(!C.copiesUsableOnline(planServer: a, sessionServer: a, settingsServer: b))
        #expect(!C.copiesUsableOnline(planServer: b, sessionServer: a, settingsServer: b))
    }

    @Test func theOldServersPlanIsNotUsedOnTheNewOne() {
        #expect(!C.copiesUsableOnline(planServer: a, sessionServer: b, settingsServer: b))
        #expect(!C.copiesUsableOnline(planServer: nil, sessionServer: a, settingsServer: a))
    }

    // The reads that took A's track or duration for B's song before B's first
    // plan (reconnect snapshot, "ended and drained", "LMS moved on", the
    // forgotten-restart fallback) all go through this: nil = unknown track.
    @Test func aPlanTrackIsUnknownWhileThePlanIsAnotherServers() {
        let track = LifeboatCache.Track(index: 0, id: "42", title: "", artist: "", album: "", duration: 100,
                                        remote: false, coverID: nil, sourceType: nil)
        #expect(C.ownedTrack(track, owned: true)?.duration == 100)
        #expect(C.ownedTrack(track, owned: false) == nil)
        #expect(C.ownedTrack(nil, owned: true) == nil)
    }

    // A recovery step asked on A (queue lookup for the move to the copies, the
    // forgotten-restart check): its reply is void after a switch, a reconnect
    // or a Settings edit.
    @Test func aRecoveryReplyIsForTheSessionItWasAskedOn() {
        let t = Date(timeIntervalSince1970: 1_000)
        let started = C.SessionStamp(session: a, settings: a, connection: t)
        #expect(started == C.SessionStamp(session: a, settings: a, connection: t))
        #expect(started != C.SessionStamp(session: b, settings: b, connection: t.addingTimeInterval(9)))
        #expect(started != C.SessionStamp(session: a, settings: a, connection: t.addingTimeInterval(9)))
        #expect(started != C.SessionStamp(session: a, settings: b, connection: t))
    }

    // A paused buffer or copy kept across a switch is not resumed as the new server's.
    @Test func retainedAudioIsResumedOnlyOnItsServer() {
        #expect(C.retainedAudioBelongs(origin: a, session: a))
        #expect(!C.retainedAudioBelongs(origin: a, session: b))
        #expect(C.retainedAudioBelongs(origin: nil, session: a))   // unknown origin: as before
        #expect(C.CopySource(index: 0, id: "42", server: a) != C.CopySource(index: 0, id: "42", server: b))
    }
}

/// The saved recovery position belongs to the server it was saved on.
struct SavedPositionOwnerTests {
    private let primary = "lan:3483", backup = "vpn:3483", other = "elsewhere:3483"
    private var pair: Set<String> { [primary, backup] }
    typealias C = SlimProtoCoordinator

    @Test func theSameServersPositionIsUsed() {
        #expect(C.savedPositionUsable(owner: primary, connected: primary, previousSession: nil, failoverPair: pair))
    }

    // Written by the shipped version: no owner. Keeps working for the configured server.
    @Test func aPositionWithNoOwnerIsUsed() {
        #expect(C.savedPositionUsable(owner: nil, connected: primary, previousSession: nil, failoverPair: pair))
        #expect(C.savedPositionUsable(owner: nil, connected: backup, previousSession: primary, failoverPair: pair))
    }

    // Session-only failover to the backup, then a relaunch on the primary.
    @Test func aRelaunchOnTheOtherServerDoesNotUseIt() {
        #expect(!C.savedPositionUsable(owner: backup, connected: primary, previousSession: nil, failoverPair: pair))
    }

    // Failover inside one launch resumes on the other address, as before.
    @Test func failoverInsideOneLaunchKeepsIt() {
        #expect(C.savedPositionUsable(owner: primary, connected: backup, previousSession: primary, failoverPair: pair))
    }

    // The primary address edited to another server, in one launch or across two.
    @Test func anEditedAddressDoesNotUseIt() {
        #expect(!C.savedPositionUsable(owner: other, connected: primary, previousSession: other, failoverPair: pair))
        #expect(!C.savedPositionUsable(owner: other, connected: primary, previousSession: nil, failoverPair: pair))
        #expect(!C.savedPositionUsable(owner: primary, connected: other, previousSession: primary, failoverPair: [other]))
    }
}

/// One folder per server, whatever the host name's length.
struct ServerFolderNameTests {
    @Test func aUsualServerKeepsItsReadableName() {
        #expect(LifeboatCache.folderName(for: "192.168.1.8:3483") == "192%2E168%2E1%2E8%3A3483.server")
        #expect(LifeboatCache.folderName(for: "münchen:3483") == "m%C3%BCnchen%3A3483.server")
    }

    @Test func aLongHostGetsABoundedNameOfItsOwn() {
        let long = String(repeating: "a", count: 300) + ":3483"
        let other = String(repeating: "a", count: 300) + ":3484"
        let name = LifeboatCache.folderName(for: long)
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".server"))
        #expect(name == LifeboatCache.folderName(for: long))       // the same every launch
        #expect(name != LifeboatCache.folderName(for: other))      // differs only past the cut
        // 9 encoded bytes a character: the cut never splits an escape.
        let wide = String(repeating: "\u{1F3B5}", count: 40) + ":3483"
        let wideName = LifeboatCache.folderName(for: wide)
        #expect(wideName.utf8.count <= 255)
        let start = wideName.components(separatedBy: "~")[0]
        #expect(start.range(of: "^(%[0-9A-F]{2})+$", options: .regularExpression) != nil)
    }

    // The real cache with such a server: the copy lands in a folder that exists.
    @Test @MainActor func copiesOfALongHostAreSavedAndFound() async {
        let rig = ScopeRig()
        let long = String(repeating: "h", count: 300) + ":3483"
        rig.connected = long
        let cache = rig.cache()
        rig.plan(cache, server: long, [ScopeRig.track(0, id: "42")])
        await rig.finish(0, byte: 0x41)
        #expect(cache.fileURL(forIndex: 0) != nil)
        #expect(rig.cache().fileURL(forIndex: 0) != nil)           // and after a relaunch
    }
}
