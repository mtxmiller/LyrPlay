// File: StreamRerequest.swift
// Asking LMS to stream a song again after a superseded request took its
// stream (bd LMS_StreamTest-92bz.30).
//
// LMS serves a player's stream to whichever /stream connection asks, so a
// request for an older strm that LMS reads after the next strm takes the
// start of the new song, and the open for that strm finds nothing
// (AudioStreamDecoder.openLostStreamToSupersededOpen). STMn would make LMS
// mark the song failed and skip past the one the user chose. LMS has no STAT
// that asks for a stream again, so the app asks with JSON-RPC `time +0`: a
// jump to where the song already is (StreamingController::_JumpToTime: stop,
// then stream the same song from the same place).
//
// `time` acts on whatever LMS is playing when it runs, and the request goes
// over another connection than the strm commands, so it is sent only:
// - for the stream start it belongs to: the connection, the count of strm
//   commands and the server are recorded when the strm is accepted, and
//   compared again at every step. Changed: nothing is sent, not even STMn;
// - if the start was eligible when accepted AND still is (no sync group, no
//   silent / app-open / forgotten-player recovery): else STMn as before;
// - after a fresh `status` shows LMS still waiting for this player to start
//   the song from its beginning (statusAllows): else STMn as before.
// Each request has a short deadline, is cancelled when it passes and is never
// sent twice; then, and when no strm answers, STMn as before.
//
// What stays open: a `time +0` that has left the app cannot be recalled. If
// it is delayed in transit and LMS's playback changes meanwhile (another
// skip whose strm has not reached us; another controller joining this player
// to a sync group), it runs against the new playback. The request deadline
// bounds how long the app waits, not how long the network may hold it.
//
// Main thread only. The coordinator owns one and supplies the environment.
import Foundation
import os.log

protocol StreamRerequestCancellable: AnyObject {
    func cancel()
}

extension URLSessionTask: StreamRerequestCancellable {}

final class StreamRerequest {

    /// Which stream start a failed open belongs to.
    struct Origin: Equatable {
        /// Counts SlimProto connects and disconnects.
        let connectionEpoch: Int
        /// Counts LMS's strm 's', 'q' and 'f'.
        let streamCommands: Int
        let server: String
    }

    struct Conditions {
        var connectionLive: Bool
        /// A saved copy plays or is being decoded in place of LMS's stream.
        var playingCopies: Bool
        var inSyncGroup: Bool
        /// Silent / app-open recovery or a muted forgotten-player restart:
        /// it owns the mute and its own jump.
        var recovering: Bool

        /// A re-request may be made under these (no sync group: `time`
        /// stops and restarts every player in it; no recovery: a second
        /// stream start would not be muted or paused by it).
        var eligible: Bool { !inSyncGroup && !recovering }
    }

    enum Step: Equatable {
        /// Ask LMS (the status check, then `time +0`).
        case ask
        /// Today's behaviour: STMn.
        case reportFailedOpen
        /// The failure is no longer LMS's business: send nothing.
        case drop
    }

    struct Environment {
        var origin: () -> Origin
        var conditions: () -> Conditions
        /// JSON-RPC `status`; the completion is delivered on main, `[:]` on failure.
        var requestStatus: (_ timeout: TimeInterval, _ completion: @escaping ([String: Any]) -> Void) -> StreamRerequestCancellable?
        /// JSON-RPC `time +0`; as above.
        var requestRestart: (_ timeout: TimeInterval, _ completion: @escaping ([String: Any]) -> Void) -> StreamRerequestCancellable?
        /// STMn.
        var reportFailedOpen: () -> Void
        /// Run on main after a delay.
        var after: (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void
        var now: () -> Date = { Date() }
    }

    /// At most this many re-requests within the window; past that a failed
    /// open is reported as before.
    static let limit = 2
    static let window: TimeInterval = 10
    /// How long the status check may take, and how long `time +0` may take
    /// to be answered with a strm. On the rig LMS's new strm arrived 35-121 ms
    /// after the failed open (status check included): 1.5 s is over ten
    /// times the slowest.
    static let statusTimeout: TimeInterval = 1.5
    static let restartTimeout: TimeInterval = 1.5
    /// LMS's song time at most this for a re-request.
    static let maxSongTime: Double = 1

    private let environment: Environment
    private let logger = OSLog(subsystem: "com.lmsstream", category: "StreamRerequest")

    /// The last stream start LMS sent, as accepted.
    private var accepted: (origin: Origin, eligible: Bool)?
    private var pending: (id: Int, origin: Origin, eligibleAtStart: Bool, began: Date, task: StreamRerequestCancellable?, asked: Bool)?
    private var lastID = 0
    private var times: [Date] = []

    init(environment: Environment) {
        self.environment = environment
    }

    // MARK: - Decisions (pure)

    static func mayAsk(earlier: [Date], now: Date) -> Bool {
        earlier.filter { now.timeIntervalSince($0) < window }.count < limit
    }

    /// What to do about an open that lost its stream, at each step (the
    /// failure, the status reply, each deadline).
    static func step(origin: Origin, now: Origin, eligibleAtStart: Bool, conditions: Conditions) -> Step {
        guard origin == now, conditions.connectionLive, !conditions.playingCopies else { return .drop }
        guard eligibleAtStart, conditions.eligible else { return .reportFailedOpen }
        return .ask
    }

    /// Whether a `status` result shows LMS still waiting for this player to
    /// start the song from its beginning: connected, not synced, playing but
    /// not yet started by the player (`waitingToPlay`, Queries.pm statusQuery:
    /// isPlaying but not 'really'), song time about 0. The time matters:
    /// `time +0` resolves to the song's start offset plus the last elapsed
    /// the player reported (StreamingController::playingSongElapsed), so it
    /// is only sent when that sum is the start of the song. A lost stream
    /// after a seek (time > 0) is not told apart from a stale elapsed, and
    /// is reported as before.
    static func statusAllows(_ result: [String: Any]) -> Bool {
        func number(_ key: String) -> Double? {
            if let n = result[key] as? NSNumber { return n.doubleValue }
            if let text = result[key] as? String { return Double(text) }
            return nil
        }
        guard number("player_connected") == 1, result["mode"] as? String == "play",
              number("waitingToPlay") == 1,
              result["sync_master"] == nil, result["sync_slaves"] == nil,
              let time = number("time"), time >= 0, time <= maxSongTime else { return false }
        return true
    }

    // MARK: - Events

    /// LMS's strm 's' was accepted (its count and any mute for it are already
    /// in the environment). Whatever was under way belonged to the stream
    /// before it. Records what the open for this strm may later ask for.
    func streamStartAccepted() {
        void()
        accepted = (environment.origin(), environment.conditions().eligible)
    }

    /// A strm 'q'/'f', a disconnect, a server change or our own copy taking
    /// over: the re-request under way is void. Its HTTP request is cancelled
    /// and nothing more is sent for it - no `time +0`, no STMn.
    func void() {
        guard let pending = pending else { return }
        self.pending = nil
        pending.task?.cancel()
        // After `time +0` went out, the next strm is its answer (or a newer skip).
        if !pending.asked {
            os_log(.default, log: logger, "🔁 Stream re-request dropped - superseded")
        }
    }

    /// The open for the current strm lost its stream to a superseded request.
    func openLostStream() {
        guard let accepted = accepted else {
            // Not a start LMS sent: nothing to tie a request to.
            os_log(.default, log: logger, "❌ Stream lost to a superseded request, no strm on record - reporting the failed open")
            environment.reportFailedOpen()
            return
        }
        void()
        switch Self.step(origin: accepted.origin, now: environment.origin(),
                         eligibleAtStart: accepted.eligible, conditions: environment.conditions()) {
        case .drop:
            os_log(.default, log: logger, "🔁 Stream lost to a superseded request on a connection or stream that is gone, or under a saved copy - sending nothing")
            return
        case .reportFailedOpen:
            os_log(.default, log: logger, "❌ Stream lost to a superseded request - not asking again in a sync group or a recovery, reporting the failed open")
            environment.reportFailedOpen()
            return
        case .ask:
            break
        }
        let now = environment.now()
        guard Self.mayAsk(earlier: times, now: now) else {
            os_log(.error, log: logger, "❌ Stream lost to a superseded request again - reporting the failed open")
            environment.reportFailedOpen()
            return
        }
        times = times.filter { now.timeIntervalSince($0) < Self.window } + [now]
        lastID += 1
        let id = lastID
        pending = (id, accepted.origin, accepted.eligible, now, nil, false)
        let task = environment.requestStatus(Self.statusTimeout) { [weak self] reply in
            self?.statusAnswered(id, reply)
        }
        if pending?.id == id, pending?.asked == false { pending?.task = task }
        environment.after(Self.statusTimeout) { [weak self] in
            guard let self = self, let pending = self.pending, pending.id == id, !pending.asked else { return }
            self.finish(id, log: "❌ LMS did not answer the status check - reporting the failed open")
        }
    }

    // MARK: - Steps

    /// The step for re-request `id` now: nil when it was voided or finished.
    private func liveStep(_ id: Int) -> Step? {
        guard let pending = pending, pending.id == id else { return nil }
        return Self.step(origin: pending.origin, now: environment.origin(),
                         eligibleAtStart: pending.eligibleAtStart, conditions: environment.conditions())
    }

    /// End re-request `id` without asking (again): its request is cancelled,
    /// and the failed open is reported unless it is no longer LMS's business.
    private func finish(_ id: Int, log message: StaticString) {
        guard let step = liveStep(id) else { return }
        pending?.task?.cancel()
        pending = nil
        guard step != .drop else {
            os_log(.default, log: logger, "🔁 Stream re-request dropped - not the session the open failed on")
            return
        }
        os_log(.error, log: logger, message)
        environment.reportFailedOpen()
    }

    private func statusAnswered(_ id: Int, _ reply: [String: Any]) {
        guard let step = liveStep(id), let pending = pending, !pending.asked else { return }
        // A reply queued in time can run late (main stalled, a short
        // suspension), ahead of the deadline's own block: it is as stale.
        guard environment.now().timeIntervalSince(pending.began) <= Self.statusTimeout else {
            finish(id, log: "❌ LMS did not answer the status check - reporting the failed open")
            return
        }
        guard step == .ask else {
            finish(id, log: "❌ Stream re-request no longer allowed (sync group or recovery) - reporting the failed open")
            return
        }
        guard let result = reply["result"] as? [String: Any], Self.statusAllows(result) else {
            finish(id, log: "❌ LMS is not waiting for this song from its start - reporting the failed open")
            return
        }
        // .default: persisted, so the rig can count it.
        os_log(.default, log: logger, "🔁 A superseded request took this strm's stream - asking LMS to stream the song again (time +0)")
        self.pending?.asked = true
        self.pending?.task = nil
        let task = environment.requestRestart(Self.restartTimeout) { [weak self] reply in
            // Answered: the strm comes over SlimProto, usually first. Not
            // answered: no second try.
            guard reply["result"] == nil else { return }
            self?.finish(id, log: "❌ The stream re-request failed - reporting the failed open")
        }
        if self.pending?.id == id { self.pending?.task = task }
        environment.after(Self.restartTimeout) { [weak self] in
            self?.finish(id, log: "❌ LMS did not stream the song again - reporting the failed open")
        }
    }
}
