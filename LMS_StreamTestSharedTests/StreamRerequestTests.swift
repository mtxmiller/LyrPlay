// File: StreamRerequestTests.swift
// A superseded stream request can take the next strm's stream (LMS serves a
// player's stream to whichever connection asks). The open that finds nothing
// is then not the song's fault: the app asks LMS for the stream again instead
// of reporting STMn (bd LMS_StreamTest-92bz.30).
import Foundation
import Testing
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

struct StreamRerequestTests {

    private func lost(error: Int32 = 41, gapless: Bool = false,
                      began: TimeInterval = 100, supersededEnded: TimeInterval? = 99.9) -> Bool {
        AudioStreamDecoder.openLostStreamToSupersededOpen(error: error, wasGaplessStart: gapless,
                                                          openBegan: began, supersededOpenEnded: supersededEnded)
    }

    @Test func noStartOfTheSongRightAfterASupersededOpen() {
        #expect(lost())
        #expect(lost(supersededEnded: 100))   // the next open starts at once
        #expect(lost(supersededEnded: 100 - AudioStreamDecoder.supersededOpenWindow))
    }

    @Test func noSupersededOpenBeforeIt() {
        #expect(!lost(supersededEnded: nil))
    }

    @Test func aSupersededOpenLongBeforeIt() {
        #expect(!lost(supersededEnded: 100 - AudioStreamDecoder.supersededOpenWindow - 0.1))
    }

    @Test func otherErrorsAreNotThisMark() {
        // Codes from bass.h: BASS_ERROR_FILEFORM 41 is the mark.
        #expect(!lost(error: 40))   // BASS_ERROR_TIMEOUT: LMS did not answer
        #expect(!lost(error: 2))    // BASS_ERROR_FILEOPEN: no connection
        #expect(!lost(error: 8))    // BASS_ERROR_INIT
    }

    @Test func aGaplessNextSongIsReportedAsBefore() {
        #expect(!lost(gapless: true))
    }

    @Test func askingAgainIsBounded() {
        let now = Date()
        let window = StreamRerequest.window
        #expect(StreamRerequest.mayAsk(earlier: [], now: now))
        #expect(StreamRerequest.mayAsk(earlier: [now.addingTimeInterval(-1)], now: now))
        #expect(!StreamRerequest.mayAsk(earlier: [now.addingTimeInterval(-2), now.addingTimeInterval(-1)], now: now))
        #expect(StreamRerequest.mayAsk(earlier: [now.addingTimeInterval(-window - 1), now.addingTimeInterval(-1)], now: now))
    }

    // MARK: - The decisions (pure)

    private typealias Origin = StreamRerequest.Origin
    private static let origin = Origin(connectionEpoch: 3, streamCommands: 7, server: "http://lms:9000/jsonrpc.js")

    private func step(now: Origin = origin, eligibleAtStart: Bool = true, live: Bool = true, copies: Bool = false,
                      sync: Bool = false, recovering: Bool = false) -> StreamRerequest.Step {
        StreamRerequest.step(origin: Self.origin, now: now, eligibleAtStart: eligibleAtStart,
                             conditions: .init(connectionLive: live, playingCopies: copies,
                                               inSyncGroup: sync, recovering: recovering))
    }

    @Test func theSameLiveSessionIsAsked() {
        #expect(step() == .ask)
    }

    @Test func aSyncGroupOrARecoveryIsNotAsked() {
        #expect(step(sync: true) == .reportFailedOpen)          // `time` restarts every player in the group
        #expect(step(recovering: true) == .reportFailedOpen)    // the recovery owns the mute and its jump
        #expect(step(eligibleAtStart: false) == .reportFailedOpen)   // was so when the strm was accepted
    }

    @Test func anotherSessionSendsNothing() {
        let server = Self.origin.server
        #expect(step(now: Origin(connectionEpoch: 3, streamCommands: 8, server: server)) == .drop)
        #expect(step(now: Origin(connectionEpoch: 4, streamCommands: 7, server: server)) == .drop)
        #expect(step(now: Origin(connectionEpoch: 3, streamCommands: 7, server: "http://other:9000/jsonrpc.js")) == .drop)
        #expect(step(live: false) == .drop)
        #expect(step(copies: true) == .drop)
        #expect(step(eligibleAtStart: false, live: false) == .drop)   // nothing wins over STMn
        #expect(step(copies: true, sync: true) == .drop)
    }

    private static let waiting: [String: Any] = ["player_connected": 1, "mode": "play", "waitingToPlay": 1,
                                                 "time": 0, "playlist_cur_index": "2"]

    private func allowed(_ changes: [String: Any?] = [:]) -> Bool {
        var result = Self.waiting
        for (key, value) in changes { result[key] = value }
        return StreamRerequest.statusAllows(result)
    }

    @Test func lmsWaitingForTheSongFromItsStartIsAsked() {
        #expect(allowed())
        #expect(allowed(["time": "0.4", "player_connected": "1"]))   // LMS sends numbers as text too
    }

    @Test func aStatusThatDoesNotMatchIsNotAsked() {
        #expect(!allowed(["waitingToPlay": nil]))          // already playing: a newer song would restart
        #expect(!allowed(["mode": "pause"]))
        #expect(!allowed(["mode": "stop"]))
        #expect(!allowed(["player_connected": 0]))
        #expect(!allowed(["time": 37.2]))                  // a seek, or a stale elapsed: +0 would land there
        #expect(!allowed(["time": nil]))                   // no playing song
        #expect(!allowed(["sync_master": "aa:bb:cc:dd:ee:ff"]))
        #expect(!allowed(["sync_slaves": "aa:bb:cc:dd:ee:ff"]))
        #expect(!StreamRerequest.statusAllows([:]))        // no answer
    }

    // MARK: - The sequence, as the coordinator drives it
    // The real StreamRerequest with LMS, the clock and the app's state played
    // by the test: every request, timer and STMn it makes is recorded here.

    private final class World {
        final class Request: StreamRerequestCancellable {
            let timeout: TimeInterval
            let completion: ([String: Any]) -> Void
            var cancelled = false
            init(timeout: TimeInterval, completion: @escaping ([String: Any]) -> Void) {
                self.timeout = timeout
                self.completion = completion
            }
            func cancel() { cancelled = true }
        }
        var origin = Origin(connectionEpoch: 1, streamCommands: 1, server: "http://lms:9000/jsonrpc.js")
        var conditions = StreamRerequest.Conditions(connectionLive: true, playingCopies: false,
                                                    inSyncGroup: false, recovering: false)
        var statusRequests: [Request] = []
        var restartRequests: [Request] = []
        var failedOpensReported = 0
        var timers: [() -> Void] = []
        var now = Date(timeIntervalSince1970: 1_000)
        private(set) var rerequest: StreamRerequest!

        init() {
            rerequest = StreamRerequest(environment: .init(
                origin: { [unowned self] in self.origin },
                conditions: { [unowned self] in self.conditions },
                requestStatus: { [unowned self] timeout, completion in
                    let request = Request(timeout: timeout, completion: completion)
                    self.statusRequests.append(request)
                    return request
                },
                requestRestart: { [unowned self] timeout, completion in
                    let request = Request(timeout: timeout, completion: completion)
                    self.restartRequests.append(request)
                    return request
                },
                reportFailedOpen: { [unowned self] in self.failedOpensReported += 1 },
                after: { [unowned self] _, work in self.timers.append(work) },
                now: { [unowned self] in self.now }))
        }

        /// LMS sends a strm 's' and the app accepts it.
        func strm() {
            origin = Origin(connectionEpoch: origin.connectionEpoch, streamCommands: origin.streamCommands + 1,
                            server: origin.server)
            rerequest.streamStartAccepted()
        }

        /// The SlimProto connection drops and comes back; decoding went on.
        func reconnect(void: Bool = true) {
            origin = Origin(connectionEpoch: origin.connectionEpoch + 2, streamCommands: origin.streamCommands,
                            server: origin.server)
            if void { rerequest.void() }
        }

        /// Every deadline set so far passes.
        func deadlinesPass() {
            let due = timers
            timers = []
            due.forEach { $0() }
        }

        func answerStatus(_ result: [String: Any]?) {
            statusRequests.last?.completion(result.map { ["result": $0] } ?? [:])
        }

        var sentNothing: Bool { statusRequests.isEmpty && restartRequests.isEmpty && failedOpensReported == 0 }
    }

    @Test func aLostStreamIsAskedForOnceAndAnswered() {
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        #expect(world.statusRequests.count == 1)
        #expect(world.statusRequests[0].timeout == StreamRerequest.statusTimeout)
        #expect(world.restartRequests.isEmpty)             // not before LMS has answered
        world.answerStatus(Self.waiting)
        #expect(world.restartRequests.count == 1)
        #expect(world.restartRequests[0].timeout == StreamRerequest.restartTimeout)
        world.restartRequests[0].completion(["result": [String: Any]()])
        world.strm()                                       // LMS streams the song again
        world.deadlinesPass()
        #expect(world.restartRequests.count == 1)
        #expect(world.failedOpensReported == 0)
    }

    @Test func aDeadLinkOrASavedCopySendsNothing() {
        for change in [{ (w: World) in w.conditions.connectionLive = false },
                       { (w: World) in w.conditions.playingCopies = true }] {
            let world = World()
            world.strm()
            change(world)
            world.rerequest.openLostStream()
            world.deadlinesPass()
            #expect(world.sentNothing)                     // no POST and no STMn
        }
    }

    @Test func aFailureDeliveredAfterAReconnectSendsNothing() {
        // The strm arrived on connection N; its open fails once N+1 is up.
        for void in [true, false] {
            let world = World()
            world.strm()
            world.reconnect(void: void)
            world.rerequest.openLostStream()
            world.deadlinesPass()
            #expect(world.sentNothing)
        }
    }

    @Test func aReconnectWhileAskingSendsNothingMore() {
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        world.reconnect(void: false)                       // even if nobody voided it
        world.answerStatus(Self.waiting)
        world.deadlinesPass()
        #expect(world.restartRequests.isEmpty)
        #expect(world.failedOpensReported == 0)
        #expect(world.statusRequests[0].cancelled)
    }

    @Test func aNewerStrmOrAStopWhileAskingSendsNothingMore() {
        for supersede in [{ (w: World) in w.strm() }, { (w: World) in w.rerequest.void() }] {
            let world = World()
            world.strm()
            world.rerequest.openLostStream()
            supersede(world)
            #expect(world.statusRequests[0].cancelled)
            world.answerStatus(Self.waiting)               // the reply was already on its way
            world.deadlinesPass()
            #expect(world.restartRequests.isEmpty)
            #expect(world.failedOpensReported == 0)
        }
    }

    @Test func noStrmInTimeCancelsTheRequestAndReportsOnce() {
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        world.answerStatus(Self.waiting)
        world.restartRequests[0].completion(["result": [String: Any]()])   // LMS took it, no strm follows
        #expect(!world.restartRequests[0].cancelled)
        world.deadlinesPass()
        #expect(world.restartRequests[0].cancelled)
        #expect(world.failedOpensReported == 1)
        world.deadlinesPass()
        #expect(world.restartRequests.count == 1)          // never asked twice
        #expect(world.failedOpensReported == 1)
    }

    @Test func aStatusCheckThatTimesOutReportsOnce() {
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        world.deadlinesPass()
        #expect(world.statusRequests[0].cancelled)
        #expect(world.failedOpensReported == 1)
        world.answerStatus(Self.waiting)                   // a late answer
        world.statusRequests[0].completion([:])            // and URLSession's own failure
        world.deadlinesPass()
        #expect(world.restartRequests.isEmpty)
        #expect(world.statusRequests.count == 1)
        #expect(world.failedOpensReported == 1)
    }

    @Test func aStatusReplyThatRunsAfterTheDeadlineIsNotActedOn() {
        // Queued on main in time, run late: ahead of the deadline's own block.
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        world.now += StreamRerequest.statusTimeout + 0.1
        world.answerStatus(Self.waiting)
        #expect(world.restartRequests.isEmpty)
        #expect(world.statusRequests[0].cancelled)
        #expect(world.failedOpensReported == 1)
        world.deadlinesPass()                              // the late timer
        #expect(world.restartRequests.isEmpty)
        #expect(world.failedOpensReported == 1)
    }

    @Test func aRestartRequestThatFailsReportsOnceAndIsNotRepeated() {
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        world.answerStatus(Self.waiting)
        world.restartRequests[0].completion([:])           // timed out or refused
        #expect(world.failedOpensReported == 1)
        world.deadlinesPass()
        #expect(world.restartRequests.count == 1)
        #expect(world.failedOpensReported == 1)
    }

    @Test func aStatusThatDoesNotMatchReportsTheFailedOpen() {
        for result in [Self.waiting.merging(["time": 80]) { $1 }, nil] {
            let world = World()
            world.strm()
            world.rerequest.openLostStream()
            world.answerStatus(result)
            world.deadlinesPass()
            #expect(world.restartRequests.isEmpty)
            #expect(world.failedOpensReported == 1)
        }
    }

    @Test func aStreamAcceptedDuringARecoveryIsNeverAskedFor() {
        // Silent recovery's jump: its strm is accepted while the recovery owns
        // the mute; the open fails after the recovery has settled.
        let world = World()
        world.conditions.recovering = true
        world.strm()
        world.conditions.recovering = false
        world.rerequest.openLostStream()
        world.deadlinesPass()
        #expect(world.statusRequests.isEmpty)
        #expect(world.restartRequests.isEmpty)
        #expect(world.failedOpensReported == 1)            // as before this change
    }

    @Test func aSyncGroupAtTheStartOrNowIsNotAskedFor() {
        for (atStart, now) in [(true, false), (false, true), (true, true)] {
            let world = World()
            world.conditions.inSyncGroup = atStart
            world.strm()
            world.conditions.inSyncGroup = now
            world.rerequest.openLostStream()
            #expect(world.statusRequests.isEmpty)
            #expect(world.failedOpensReported == 1)
        }
    }

    @Test func aRecoveryThatBeginsWhileAskingReportsInstead() {
        let world = World()
        world.strm()
        world.rerequest.openLostStream()
        world.conditions.recovering = true
        world.answerStatus(Self.waiting)
        #expect(world.restartRequests.isEmpty)
        #expect(world.failedOpensReported == 1)
    }

    @Test func theThirdLostStreamInTenSecondsIsReported() {
        let world = World()
        for _ in 1...2 {
            world.strm()
            world.rerequest.openLostStream()
            world.answerStatus(Self.waiting)
        }
        world.strm()
        world.rerequest.openLostStream()
        #expect(world.statusRequests.count == 2)
        #expect(world.failedOpensReported == 1)
        world.now += StreamRerequest.window + 1
        world.strm()
        world.rerequest.openLostStream()
        #expect(world.statusRequests.count == 3)
    }

    @Test func aFailureWithNoStrmOnRecordIsReported() {
        let world = World()
        world.rerequest.openLostStream()
        #expect(world.statusRequests.isEmpty)
        #expect(world.failedOpensReported == 1)
    }
}
