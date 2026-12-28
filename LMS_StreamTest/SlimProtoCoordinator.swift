// File: SlimProtoCoordinator.swift
// Enhanced with SimpleTimeTracker for accurate lock screen timing
import Foundation
import Combine
import UIKit
import os.log
import AVFoundation
#if os(iOS)
import WebKit
import MediaPlayer
#endif

extension Notification.Name {
    static let slimProtoDidConnect = Notification.Name("SlimProtoDidConnect")
    #if os(tvOS)
    /// A reply of the 3 s status poll for this player, as userInfo["result"]
    /// (Up Next follows the queue from it instead of polling itself).
    static let lmsPlayerStatusPolled = Notification.Name("LMSPlayerStatusPolled")
    #endif
    /// The server sent its first frame on the current connection (main
    /// thread). The socket is alive and LMS has read our HELO; it does not
    /// say JSON-RPC is ready.
    static let slimProtoSessionEstablished = Notification.Name("SlimProtoSessionEstablished")
    /// Settings changed the player's ReplayGain mode; `userInfo["mode"]` is the
    /// raw value. The offline copies' gain follows (bd i1qs).
    static let replayGainModeChanged = Notification.Name("LyrPlayReplayGainModeChanged")
    /// The login of a server was saved to the Keychain (SettingsManager).
    static let serverLoginChanged = Notification.Name("LyrPlayServerLoginChanged")
}

// MARK: - Recovery Trigger Types
/// Defines what triggered a reconnection, determining recovery behavior
enum RecoveryTrigger {
    case none               // Normal connect (e.g., initial app launch)
    case appOpen            // App opened after background - muted + paused
    case lockScreen         // Lock screen play button - not muted + playing
    case networkRestored    // Network came back - resume previous state
}

class SlimProtoCoordinator: ObservableObject {
    
    // MARK: - Components
    private let client: SlimProtoClient
    private let commandHandler: SlimProtoCommandHandler
    let connectionManager: SlimProtoConnectionManager
    private let audioManager: AudioManager
    private let simpleTimeTracker: SimpleTimeTracker // Material-style time tracking
    #if os(iOS)
    private weak var webView: WKWebView? // WebView for Material UI refresh
    #endif
    
    // MARK: - Dependencies
    private let settings = SettingsManager.shared
    private let logger = OSLog(subsystem: "com.lmsstream", category: "SlimProtoCoordinator")
    
    
    // MARK: - Settings Tracking
    private(set) var lastKnownHost: String = ""
    private(set) var lastKnownPort: UInt16 = 3483
    private var playbackHeartbeatTimer: Timer?

    // 15s polling timer for radio (duration=0) streams. The app does not read
    // in-band ICY metadata (it stopped requesting it in 1.8.1, bd udx7), so a
    // station's track changes are only visible server-side. The timer polls
    // fetchCurrentTrackMetadata() so LMS-side metadata (which Material WebView
    // already sees via cometd) reaches NowPlayingManager. Self-disables when
    // the stream turns out to have a known duration (file/podcast).
    private var metadataRefreshTimer: Timer?

    // MARK: - Metadata Last-Write-Wins Guard
    //
    // fetchCurrentTrackMetadata() fires from several sites (initial stream, track
    // start, resume, radio-refresh tick, boundary-drift). Around a
    // sync-group track boundary several overlap, so their HTTP responses can land
    // out of order. Without a guard, a stale response repaints the PREVIOUS
    // track's title/artist/album/position/bitrate — the intermittent staleness
    // bug. Each fetch stamps a monotonic seq; parse applies only if the response
    // is newer than the last one we APPLIED (not the last we fetched). Comparing
    // against last-applied — not last-fetched — means a good earlier response
    // still lands if the newest fetch errors out, instead of leaving the track
    // stale until the next boundary. Both are read/written on the main thread
    // only (all fetch sites dispatch to main), so no atomics needed. The accept
    // decision lives in MonotonicGate so it is unit-testable in isolation —
    // applyParsedMetadata depends on AudioManager and isn't unit-testable.
    private(set) var metadataFetchSeq: Int = 0
    private var metadataGate = MonotonicGate()
    // Same guard for the 3 s status poll, plus the server and connection it was sent on.
    private var statusPollGate = StatusPollGate()

    // MARK: - Background State Tracking
    private var isAppInBackground: Bool = false
    private var backgroundedWhilePlaying: Bool = false
    private var wasDisconnectedWhileInBackground: Bool = false

    // MARK: - Unified Recovery System (LMS_StreamTest-6lb)
    /// What triggered the current/pending reconnection - determines recovery behavior
    var pendingRecoveryTrigger: RecoveryTrigger = .none
    /// Was audio playing when connection was lost? (for networkRestored recovery)
    private var wasPlayingBeforeDisconnect: Bool = false

    // Slow link (bd jbbf, tes3; policies in LinkStarvationPolicy.swift)
    /// When the user's pause was applied on the phone; nil once LMS has carried it out
    /// (strm 'p', or its status says so): what plays after that is a new wish.
    private var userPausePendingSince: Date?
    /// The user's latest pause press; a later play, next, previous or stop clears it.
    /// A pause whose send was delayed (reconnect wait, a retry) is
    /// dropped when it no longer matches: it would land on top of the newer command
    /// (bd th5j, car log 2026-12-04: pause then play 0.9 s apart on a dead connection).
    private var userPauseIntent: UUID?
    static let userPausePendingWindow: TimeInterval = 60
    /// Pauses re-sent on a held 'u' and on a poll that still says "play" (each bounded on its own).
    private var userPauseHolds = 0
    private var userPausePollResends = 0
    static let maxUserPauseResends = 3
    /// Playlist index we were on at LMS's last strm 'q' (nil once its 's' used it).
    private var indexAtLastStop: Int?
    /// Our STMo for the playing stream that LMS has not answered with 'p' yet.
    private var outputUnderrunReportedAt: Date?
    private var outputUnderrunReportsThisStream = 0
    /// LMS paused us to rebuffer after our STMo: playing, as far as the user is concerned.
    private var rebufferPausedByServer = false
    /// BASS has produced audio for the current strm: a drain before that is
    /// the initial buffering (LMS is BUFFERING too and would ignore STMo).
    private var streamPlaybackStarted = false
    private var lastRebufferTelemetryLog: Date?
    /// Was audio paused when connection was lost? (for networkRestored recovery)
    private var wasPausedBeforeDisconnect: Bool = false
    /// Outage hold (bd 6lvg, 8tjj): on while we're trying to get back to
    /// playback the user asked for (connection lost while playing, remote play,
    /// audible recovery). Keeps the output device running so iOS doesn't
    /// suspend the app, keeps reconnecting, and counts as "was playing" across
    /// repeated disconnects. Ends when new playback actually starts, on a
    /// pause, or after `outageHoldLimit`.
    private var outageHoldActive = false
    private var outageHoldGeneration = 0
    private static let outageHoldLimit: TimeInterval = 600
    /// Audible recovery retries after a failed jump / no playback (bd 6lvg).
    private var audibleRecoveryRetries = 0
    private static let maxAudibleRecoveryRetries = 3

    struct RecoveryTarget: Equatable {
        let index: Int
        let position: Double
    }
    /// Where this outage hold's audible recovery jumped to (bd fykj). The saved
    /// recovery data can't be trusted for retries: it's deleted once LMS accepts
    /// the jump, and if LMS then can't stream to us it skips through the queue
    /// and the 3s poll copies that new index in. Retries reuse this target
    /// until the hold ends (playback started, paused, gave up).
    private var audibleRecoveryTarget: RecoveryTarget?

    /// Which target a recovery jumps to. A retry within the same outage hold
    /// keeps the original target: nothing has played since, so the user is
    /// still where it was — unless a saved copy kept playing (see
    /// retargetRetryToPlayingCopy).
    static func resolveRecoveryTarget(saved: RecoveryTarget?, kept: RecoveryTarget?, isAudibleRetry: Bool) -> RecoveryTarget? {
        if isAudibleRetry, let kept = kept { return kept }
        return saved
    }

    /// A saved copy of the kept target's song kept playing while the failed
    /// jump was out: the retry moves LMS to where the copy is now, and its
    /// strm may hand back too (device log 2026-10-21 15:52: the retry re-sent
    /// a target 15 s behind the copy, and the stream restarted the song there).
    private func retargetRetryToPlayingCopy() {
        dropRecoveryTargetsOfAnotherServer()
        guard let copy = playingCopy, audioManager.getPlayerState() == "Playing",
              let kept = audibleRecoveryTarget, kept.index == copy.index else { return }
        let position = audioManager.getAudioPlayerTimeForFallback()
        guard position > 0 else { return }
        audibleRecoveryTarget = RecoveryTarget(index: kept.index, position: position)
        handbackCandidate = (kept.index, copy.id, Date())
        os_log(.info, log: logger, "🔁 Retry targets the saved copy where it plays now: track %d at %.1fs (was %.1fs)",
               kept.index, position, kept.position)
    }

    /// Media services reset (bd 27ye): what playback looked like at the loss
    /// and at the reset. iOS can post the reset without a loss first.
    struct MediaServicesSnapshot: Equatable {
        var audioPlaying = false              // playing, or stalled waiting for data
        var outageHoldActive = false
        var audibleRecoveryInProgress = false
        var silentRecoveryInProgress = false  // app-open recovery: mute, jump, pause
        var startDroppedWhileSuspended = false

        var wantsPlayback: Bool {
            // During a silent (app-open) recovery the muted stream "plays" and
            // its start may be dropped; neither is a request to play (rule 12).
            outageHoldActive || audibleRecoveryInProgress
                || ((audioPlaying || startDroppedWhileSuspended) && !silentRecoveryInProgress)
        }
    }

    enum MediaServicesResetAction: Equatable {
        case reinitialize           // paused or idle: re-init BASS, start no audio
        case reinitializeAndResume  // then resume via playlist-jump recovery
    }

    static func mediaServicesResetAction(atLoss: MediaServicesSnapshot?, atReset: MediaServicesSnapshot) -> MediaServicesResetAction {
        let wanted = (atLoss?.wantsPlayback ?? false) || atReset.wantsPlayback
        return wanted ? .reinitializeAndResume : .reinitialize
    }

    /// playlist_cur_index from an LMS status result (LMS sends it as a string).
    static func playlistIndex(fromStatus result: [String: Any]?) -> Int? {
        if let index = result?["playlist_cur_index"] as? Int { return index }
        if let text = result?["playlist_cur_index"] as? String { return Int(text) }
        return nil
    }

    /// The saved recovery target, or nil when there's nothing complete to
    /// jump to. A missing index must not become 0: saves that write only
    /// position + timestamp (disconnect, pause, media services reset) can run
    /// right after a jump deleted all three keys (bd 27ye).
    static func savedRecoveryTarget(hasTimestamp: Bool, index: Int?, position: Double) -> RecoveryTarget? {
        guard hasTimestamp, let index = index else { return nil }
        return RecoveryTarget(index: index, position: position)
    }

    /// A second reset notification right after one we already handled, with
    /// no loss in between, is the same event: re-initializing again would free
    /// the stream we just started and jump twice. A re-init done by the
    /// no-reset fallback doesn't count — it ran before the services were back,
    /// so the real reset still needs its own re-init.
    static func isDuplicateReset(secondsSinceResetReinit: TimeInterval?, lostSinceReinit: Bool) -> Bool {
        guard let seconds = secondsSinceResetReinit, !lostSinceReinit else { return false }
        return seconds < 5
    }

    private var mediaServicesLossSnapshot: MediaServicesSnapshot?
    /// Playback position when the loss arrived. Once the stream is freed our
    /// STATs report 0 elapsed, LMS's time follows, and the 3s server poll
    /// copies that into the tracker before the reset — so read it here.
    private var mediaServicesLossPosition: Double?
    private var mediaServicesGeneration = 0
    private var mediaServicesReinitInFlight = false
    private var lastResetReinitAt: Date?
    private var mediaServicesLostSinceReinit = false
    /// When the SlimProto connection last came up, and when the server last
    /// sent strm 's'. On reconnect LMS restarts a playing client by itself
    /// (Squeezebox.pm reconnect → _Continue → _JumpToTime); a jump of ours on
    /// top of that collides (LMS serves one stream per player) and can leave
    /// the new stream waiting forever (bd 6lvg, captured in the outage rig).
    private var lastConnectedAt: Date?
    private var lastServerStreamStartAt: Date?
    /// nil: LMS hasn't said, or the output is fixed at 100%.
    private var listenerVolume: ListenerVolume?
    private var volumeQuestion: (id: UUID, task: URLSessionDataTask?)?
    /// `lastServerStreamStartAt` of the stream whose download was cut.
    private var cutStreamStartedAt: Date?
    /// The last jump over a cut download, and how much audio was still buffered then.
    private var lastCutJump: (at: Date, buffered: Double)?
    /// When the last STMd went out. A strm after it is LMS's answer: the next song.
    private var decodeEndSentAt: Date?
    /// When our own silent recovery sent its jump (main thread). The stream LMS
    /// starts right after is that jump's, not LMS restarting a playing client.
    private var silentRecoveryJumpSentAt: Date?
    /// The server ("host:port", SlimProto) that has our session: the one
    /// the last connection LMS SPOKE on was opened to, taken from the socket
    /// (Settings may have moved on while it connected). A reconnect HELO is
    /// only for that server. A socket that connects and stays silent (a
    /// tunnel or proxy with no LMS behind it, bd 92bz.20) takes nothing over.
    private(set) var sessionServer: String?
    /// The connection (`streamConnectionEpoch`) the session was handed to:
    /// set by the first frame the server sends on it.
    private var sessionEstablishedOnEpoch: Int?
    /// From the start of a deliberate disconnect to the next connection:
    /// nothing that still arrives on the old socket counts for the session.
    private var connectionTearingDown = false
    /// What is known about the LMS behind the current connection (bd 92bz.3,
    /// part 4): see ServerVerification. Main thread only.
    private(set) var serverVerification: ServerVerification = .none
    /// When the current connection's identity was asked (for `identityAnswerWait`).
    private var identityAskedAt: Date?
    /// A saved position waits this long for the web port's first answer on a
    /// new connection before it is used on what is recorded for the address.
    static let identityAnswerWait: TimeInterval = 1.5
    /// LMS lists a player as connected for up to ~20 s after its connection
    /// died silently (Slimproto.pm check_all_clients), and a second device
    /// with our MAC is listed too: an address recorded as one LMS is only
    /// recorded as another after it listed us twice, this far apart, on one
    /// connection.
    static var staleListingWindow: TimeInterval = 20
    /// The first listing by another LMS than the address is recorded as.
    private var changedAddressListing: (token: ServerIdentityProbe.Token, identity: ServerIdentity, at: Date)?
    /// The address the connection LMS's current stream arrived on was opened to.
    private var streamArrivedAt: ServerEndpoint?
    /// `RecoveryStore.generation` the jump targets kept in memory are for
    /// (`audibleRecoveryTarget`, `reconnectTarget`, `handbackCandidate`).
    private var recoveryTargetsGeneration = 0
    /// The server the saved copies' session is on (bd 92bz.3): the one the
    /// last ESTABLISHED socket was opened to (from the socket, as
    /// `recoverySession`; Settings may have moved on while it connected), or
    /// the server in Settings when saved music was started with no
    /// connection yet. See `LifeboatCache.Connection.resolve`.
    private var copiesSession: ServerIdentityProbe.Target?
    /// Whose saved copy is in use, and what a change of server left to stop.
    var copyOwnership = CopyOwnership()
    /// The connection LMS's current stream arrived on, and the LMS verified
    /// on a connection (by `streamConnectionEpoch`): together, the server
    /// that supplied the stream. A copy takes over from a stream only if it
    /// is that server's (`streamIsFromCopiesServer`), and only that server's
    /// stream teaches what its FLAC files stream as.
    private var streamArrivedOnEpoch: Int?
    private var verifiedOnEpoch: [Int: ServerIdentity] = [:]
    /// The server Settings named when automatic failover first moved them
    /// with no connection, and the servers failover moves between: until a
    /// socket is established the saved copies stay those of the session
    /// (an attempt that reaches nothing changes nothing). nil otherwise.
    private var failoverPending: (from: ServerIdentityProbe.Target, configured: [ServerIdentityProbe.Target], userSwitches: Int)?
    /// The streaming track's decode ended while we couldn't reach the server.
    /// A cut download ends exactly like a finished one, so its STMd (and the
    /// STMu when the buffer drains) wait until a reconnect HELO, when LMS can
    /// tell us the track's duration. Main thread only.
    private var decodeEndHeld = false
    private var drainHeld = false
    private var resolvingHeldTrackEnd = false
    /// Where the audio was (track, time) when a reconnect HELO went out under
    /// an outage hold. After LMS's 300s forget time it ignores the bit and
    /// restarts at its own saved position; this is where to put it instead.
    var reconnectTarget: RecoveryTarget?
    private var reconnectTargetIsLive = false
    /// reconnectTarget is where downloaded copies took us: any track, not just LMS's.
    private var reconnectTargetFromLifeboat = false
    /// The song at reconnectTarget's index when the HELO went out (id, duration).
    /// A forgotten player's queue is loaded again, and with shuffle on its
    /// order is new: the index alone is then another song (bd 2bmd).
    private var reconnectTargetTrack: (id: String, duration: Double)?
    /// Paused offline, and LMS forgot us (see `keepPausedPlace`). Main thread only.
    private struct PausedPlace {
        /// The paused song and where it was in LMS's queue.
        let id: String
        var index: Int
        let token = UUID()
        var stopSentOn: Date?
        var stopConfirmed = false
        /// Our silent move of the stopped LMS to the paused song is on its way.
        var moving: UUID?
        /// Play, Next or Previous: the jump is being prepared.
        var leaving = false
        /// Next or Previous pressed here: from the paused song, once LMS is stopped.
        var skip: String?
        /// LMS plays the paused song (Play in Material): a stream we don't open.
        var lmsPlays = false
    }
    private var pausedPlace: PausedPlace? {
        didSet { if pausedPlace == nil { heldStream = nil } }
    }
    /// The last strm 's' that came while a place is kept, not opened: running it opens it.
    private var heldStream: (() -> Void)? {
        didSet { heldStreamSerial += 1 }
    }
    /// An answer about one held stream says nothing about the next.
    private var heldStreamSerial = 0
    /// The last HELO went out while paused offline: a Play since then does not
    /// make LMS's restart less of one.
    private var reconnectedPausedOffline = false
    /// LMS's forgotten-player restart was muted (it would play the wrong place).
    private var lifeboatRestartMuted = false
    /// Downloaded copies of the queue (ride out network loss, phase 2).
    /// The cache asks which server this is before every use and exposes only
    /// that server's copies (bd 92bz.3): see `lifeboatConnection`.
    private lazy var lifeboat: LifeboatCache = {
        let cache = LifeboatCache(connection: { [unowned self] in self.lifeboatConnection })
        cache.onServerChange = { [weak self] server in self?.savedCopiesServerChanged(to: server) }
        return cache
    }()
    /// Playing a downloaded copy now (no stream from LMS).
    private var lifeboatActive = false
    /// A downloaded copy of a LATER track played since LMS last streamed to
    /// us: LMS doesn't know where we are, so the reconnect jumps it there.
    /// (Continuing the cut track from its copy doesn't: LMS still has that
    /// track, and our STATs keep its time.)
    private var lifeboatUsed = false
    private var lifeboatWatchTimer: Timer?
    private var lifeboatPlanAt: Date?
    /// Orders the plan replies: one older than the last applied is dropped.
    private var lifeboatPlanIssued = 0
    private var lifeboatPlanGate = MonotonicGate()
    /// When the identity probe of this connection ended without a verified
    /// server (a 401, our player not listed): asked again at most every
    /// `identityReprobeInterval` while a download plan waits for it.
    private var identityProbeEndedAt: Date?
    static let identityReprobeInterval: TimeInterval = 30
    /// While a saved position waits for the server to say which LMS it is
    /// (`RecoveryStore.hasUndecidedPosition`), it is asked again after this
    /// long, then twice as long each time, up to `identityReprobeInterval`.
    static var undecidedReprobeInterval: TimeInterval = 5
    /// An app-open (silent) recovery found no position it may use here, but
    /// one that may well be this server's: the web port has not said which
    /// LMS it is (a 401, no answer) at an address nothing is recorded for.
    /// Kept until the server says, and the position is then restored. It is
    /// for one connection to one address, as the server was when it was
    /// made, for `pendingResumeLifetime`: a play or pause by the user, a
    /// stream the server starts, anything another controller did to the
    /// player or its queue meanwhile, another server in Settings, saved
    /// copies taking over, the setting switched off or Reset All Settings
    /// ends it, and the position stays stored (bd 92bz.3 part 4).
    struct PendingSilentResume: Equatable {
        let session: Int
        let connection: Int
        let destination: ServerEndpoint?
        let landPausedEvenIfPlaying: Bool
        /// The player on the server when it was made (`serverStateFingerprint`).
        let serverState: String?
        let since: Date
        var asks = 0
        /// Which intent this is: anything that ends it sets the pending
        /// resume to nil (or to another one), up to the moment its jump is sent.
        var intent = 0
        /// The save it restores (`ResumeUnit.revision`), from when the
        /// server said which LMS it is; nil before.
        var revision: Int?
    }
    private(set) var silentResumeAwaitingIdentity: PendingSilentResume?
    private var silentResumeIntents = 0
    /// The recovery that a pending resume started (its generation): its
    /// jump is only sent while that intent still stands.
    private var resumeRecovery: (generation: Int, intent: Int)?
    static var pendingResumeLifetime: TimeInterval = 60
    /// The player's state on the server as the last silent recovery found it.
    private var silentPreflightServerState: String?
    /// That status itself (nil: LMS did not answer).
    private var silentPreflightStatus: [String: Any]?

    /// What another controller would have changed: the queue, the track, the place in it.
    static func serverStateFingerprint(_ status: [String: Any]?) -> String? {
        guard let status = status else { return nil }
        let time = (status["time"] as? Double) ?? Double(status["time"] as? String ?? "") ?? 0
        return "\(status["playlist_timestamp"] ?? "-")|\(playlistIndex(fromStatus: status).map(String.init) ?? "-")|\(Int(time))"
    }
    private var serverLoginObserver: NSObjectProtocol?
    /// The clock belongs to a server. After a change of server it says
    /// nothing about the new one until that one gives it a source (its
    /// reported time, a track it starts, a position saved for it that is
    /// jumped to, a saved copy of its): nothing is saved from it meanwhile.
    /// Not while the old server's song plays on: that position is saved for
    /// the old server (`playbackOwnerIfNotTheSessions`).
    private(set) var playbackClockIsUnknown = false
    /// Recoveries put off just before their jump, in a row (see `suspendRecoveryBeforeJump`).
    private var recoverySuspensions = 0
    /// Asks LMS for the queue's `playlist_timestamp` while the 3 s status
    /// poll isn't running (connected, idle), so the copies follow the queue
    /// without a stream (bd tcr5); seen/last: the first reply of a connection
    /// and every change re-plan (avt6).
    private var queueWatchTimer: Timer?
    private var queueTimestampSeen = false
    private var lastQueueTimestamp: Double?
    /// `lifeboatMayDownload` at the last lifeboat watch tick (a false → true
    /// edge restarts the downloads).
    private var lifeboatCouldDownload = true
    /// The server's prioritizeNative, asked once per connection when no FLAC
    /// stream has said yet what FLAC copies should be (bd xfk7). No answer:
    /// LMS's default is assumed for one plan only (`prioritizeNativeOneShot`),
    /// so the next plan asks again.
    private var serverPrioritizeNative: Bool?
    private var prioritizeNativeOneShot: Bool?
    private var prioritizeNativeFetchInFlight = false
    /// The player's `replayGainMode` (0 off, 1 track, 2 album, 3 smart), asked
    /// once per connection for the copies' offline gain (bd i1qs); Settings
    /// posts a change (`PlayerAudioPrefs`). nil until answered: the plan then
    /// falls back to "track" when LMS applied a gain to the last stream.
    private var serverReplayGainMode: Int?
    private var replayGainModeFetchInFlight = false
    private var replayGainModeObserver: NSObjectProtocol?
    /// Settings › Audio Format changed at: a stream started before it must
    /// not teach the copies' format (LMS keeps the stream across the reconnect).
    private var formatChangedAt: Date?
    /// When the current decode end was held (a server restart after it supersedes it).
    private var decodeEndHeldAt: Date?
    /// Connection the lifeboat jump was sent on (one per connection).
    private var lifeboatJumpConnection: Date?
    /// LMS's ReplayGain for the last stream (0 = LMS applies none for us).
    private var lastStreamReplayGain: Float = 0
    private var lifeboatCacheCleared = false
    /// Paused with the lock screen / CarPlay while offline (LMS doesn't know).
    var lifeboatPausedLocally = false
    /// "Play Saved Music" was pressed with no server: LMS's pause (or stop)
    /// is older than that press, so the reconnect plays over it.
    private var savedMusicStartedOffline = false
    /// Saved music was started from a button: the UI opens the offline player.
    var offlinePlayerRequested = false
    /// Set by a lost connection or failed connect, cleared when the server is
    /// heard: the first second of a normal launch (not yet connected) isn't
    /// "offline". Not cleared by a connect alone: on a weak link the socket
    /// connects but the server is never heard (bd kpu0).
    private var serverUnreachableSince: Date?
    /// Format of the last stream LMS sent (picks the copies' format).
    private var currentStreamFormat = ""
    /// The current stream started while a track played: it's the next track's.
    private var streamIsForNextTrack = false
    /// Last time any SlimProto frame arrived from the server.
    private var lastServerMessageAt: Date?

    /// True when the server has sent us something on the current connection
    /// within the last 15s. A socket can "connect" on a half-dead path (or to a
    /// local tunnel) without the server seeing us, or go half-dead later; a
    /// recovery jump sent then makes LMS fail to stream to us and skip through
    /// the whole queue in under a second ("only 0 of 1 players started
    /// streaming", captured in the outage rig, bd 6lvg). LMS polls every player
    /// with strm 't' every 5s (Slimproto.pm check_all_clients), so a healthy
    /// connection is never quiet for 15s.
    private var serverHeardRecently: Bool {
        guard let connected = lastConnectedAt, let heard = lastServerMessageAt else { return false }
        return heard >= connected && Date().timeIntervalSince(heard) < 15
    }

    /// The connection is still usable: the server sent something on it within
    /// `liveConnectionWindow`. LMS closes a player it hasn't heard from for 15s
    /// (3 polls of 5s, Slimproto.pm check_all_clients), and a paused iOS app is
    /// suspended within seconds and can't answer, so after ~15-20s away the
    /// server has already dropped us. This replaces the old guess (background
    /// > 45s). A live connection alone doesn't mean LMS still has our paused
    /// stream (a new connection after a relaunch doesn't), so resuming in place
    /// also needs resumeRoute's other checks.
    var connectionIsLive: Bool {
        guard connectionManager.connectionState.isConnected,
              let heard = secondsSinceServerHeardOnThisConnection else { return false }
        return heard < Self.liveConnectionWindow
    }

    /// Under LMS's 15s close, with room for its 5s check interval.
    static let liveConnectionWindow: TimeInterval = 10

    enum ResumeRoute: Equatable {
        case leaveAlone      // LMS is playing us: nothing to restore
        case resumeInPlace   // LMS holds our paused stream: plain unpause / nothing to restore
        case recover         // reconnect if needed, then playlist jump
    }

    /// Ask LMS, don't guess. On a live connection: LMS playing → leave it alone
    /// (a stall or track gap looks "not paused" locally); LMS paused and we hold
    /// the paused stream → resume in place. Anything else (a relaunch, LMS
    /// stopped the player when it dropped us, a failed or empty status reply)
    /// recovers. "Unknown" covers BASS's device-paused state after an interruption.
    static func resumeRoute(connectionLive: Bool, localState: String,
                            serverMode: String?, serverConnected: Bool?) -> ResumeRoute {
        guard connectionLive, serverConnected == true else { return .recover }
        if serverMode == "play" { return .leaveAlone }
        if serverMode == "pause" && (localState == "Paused" || localState == "Unknown") { return .resumeInPlace }
        return .recover
    }

    /// `player_connected` from a status result (LMS sends 0/1, sometimes as a string).
    static func statusPlayerConnected(_ result: [String: Any]?) -> Bool? {
        if let value = result?["player_connected"] as? Int { return value == 1 }
        if let text = result?["player_connected"] as? String { return text == "1" }
        return nil
    }

    /// A status result for a live stream: LMS marks the playing song `remote`
    /// and sends no `duration` (Queries.pm statusQuery adds it only when the
    /// song has one). A remote song with a length (a streaming-service track)
    /// is not live, and a local song that briefly reports no length is not
    /// remote, so neither loses its progress bar.
    static func statusIsLiveStream(_ result: [String: Any]?) -> Bool {
        let remote = (result?["remote"] as? Int) == 1 || (result?["remote"] as? String) == "1"
        let duration = (result?["duration"] as? Double) ?? Double("\(result?["duration"] ?? "")") ?? 0.0
        return remote && duration <= 0.0
    }

    private static func currentTrack(fromStatus result: [String: Any]?) -> [String: Any]? {
        (result?["playlist_loop"] as? [[String: Any]])?.first
    }

    private static func currentTrackID(fromStatus result: [String: Any]?) -> String? {
        currentTrack(fromStatus: result)?["id"].map { "\($0)" }
    }

    /// The current track's id if LMS says it is live radio (asked with tag V:
    /// 0 or more when the station sent no length, -1 when it did or LMS has
    /// not opened it). A missing duration alone does not say so.
    private static func liveTrackID(fromStatus result: [String: Any]?) -> String? {
        guard statusIsLiveStream(result), let edge = currentTrack(fromStatus: result)?["live_edge"],
              let seconds = Double("\(edge)"), seconds >= 0 else { return nil }
        return currentTrackID(fromStatus: result)
    }

    /// Notes with the saved place whether its track is live radio, if this status says.
    private func noteLiveTrack(_ result: [String: Any]?) {
        let live = Self.liveTrackID(fromStatus: result)
        guard live != nil || !Self.statusIsLiveStream(result), let index = Self.playlistIndex(fromStatus: result) else { return }
        RecoveryStore.shared.setLiveTrack(live, at: index)
    }

    /// The saved place at `index` is in live radio: noted with it, and not
    /// contradicted by a newer `status`. Unknown is not live.
    private func isLiveRadio(at index: Int, status: [String: Any]?) -> Bool {
        let unit = RecoveryStore.shared.resumeUnit()
        guard let live = unit.liveTrack, unit.index == index else { return false }
        guard let status = status else { return true }
        return Self.statusIsLiveStream(status) && Self.playlistIndex(fromStatus: status) == index
            && Self.currentTrackID(fromStatus: status) == live
    }

    private var secondsSinceServerHeardOnThisConnection: TimeInterval? {
        guard let connected = lastConnectedAt, let heard = lastServerMessageAt, heard >= connected else { return nil }
        return Date().timeIntervalSince(heard)
    }

    /// Decide how to resume. With a live connection ask LMS (one status call,
    /// ~50ms on the LAN); without one there's nothing to ask: recover.
    /// Completion runs on main.
    func decideResumeRoute(_ completion: @escaping (ResumeRoute) -> Void) {
        guard connectionIsLive else {
            os_log(.info, log: logger, "🧭 Resume route: recover (connection not live)")
            completion(.recover)
            return
        }
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1]]
        ]
        let epoch = currentSessionEpoch
        sendJSONRPCCommandDirect(statusCommand, timeout: 2.0) { [weak self] response in
            DispatchQueue.main.async {
                // No route for an ended session: "recover" would reconnect.
                guard let self = self, self.currentSessionEpoch == epoch else { return }
                let result = response["result"] as? [String: Any]
                let mode = result?["mode"] as? String
                let connected = Self.statusPlayerConnected(result)
                // Re-check: the socket may have died while we asked.
                let localState = self.audioManager.getPlayerState()
                let route = Self.resumeRoute(connectionLive: self.connectionIsLive, localState: localState,
                                             serverMode: mode, serverConnected: connected)
                os_log(.info, log: self.logger, "🧭 Resume route: %{public}s (server mode %{public}s, connected %{public}s, local %{public}s)",
                       String(describing: route), mode ?? "none",
                       connected.map { $0 ? "yes" : "no" } ?? "unknown", localState)
                completion(route)
            }
        }
    }

    /// The remote play waiting on decideResumeRoute; a pause/stop clears it.
    private var remotePlayIntent: UUID?
    /// A remote play is being decided: app-open recovery must not start under it.
    var remotePlayPending: Bool { remotePlayIntent != nil }

    /// A user Play (lock screen, CarPlay) is being recovered and LMS hasn't
    /// started or resumed a stream since. LMS reporting "pause" then means our
    /// Play never got there, not that someone paused elsewhere: the retries
    /// must keep going (car log 2026-11-17: weak link, LMS paused, retries
    /// ended on "paused on server" and the Play was lost).
    private var userPlayUndeliveredSince: Date?
    /// LMS's last strm 'u' (unpause), as lastServerStreamStartAt is its last 's'.
    private var lastServerResumeAt: Date?
    /// How long an undelivered user Play outranks LMS's pause.
    static let userPlayUndeliveredLimit: TimeInterval = 120

    /// JSON-RPC outcomes, for telling a dead command channel from a live
    /// SlimProto socket. On a weak link (Tailscale over weak cellular, car
    /// 2026-11-17) SlimProto's small frames keep arriving while every web
    /// request times out, so `connectionIsLive` alone says "online" while the
    /// server can't be told anything. Main thread only.
    struct CommandChannelLog: Equatable {
        struct Failure: Equatable { let started: Date; let ended: Date }
        private(set) var failures: [Failure] = []
        private(set) var lastResponseAt: Date?

        mutating func noteResponse(at: Date) { lastResponseAt = at }
        mutating func noteFailure(started: Date, ended: Date) {
            failures.append(Failure(started: started, ended: ended))
            if failures.count > 20 { failures.removeFirst(failures.count - 20) }
        }

        /// Requests keep failing at the transport level: at least two that
        /// waited `minWait` or longer (a real timeout, not an instant refusal),
        /// sent after `since` and after the last HTTP response. A response
        /// resets the count instead of proving the link for good: on a flapping
        /// link one status got through and the copies never played (review).
        func isDown(since: Date, minWait: TimeInterval = CommandChannelLog.minWait) -> Bool {
            let from = max(since, lastResponseAt ?? .distantPast)
            let timedOut = failures.filter { $0.started >= from && $0.ended.timeIntervalSince($0.started) >= minWait }
            return timedOut.count >= 2
        }
        static let minWait: TimeInterval = 4.5
    }
    private var commandChannel = CommandChannelLog()

    /// Called from every JSON-RPC completion (any thread). Any HTTP response
    /// (even an error status) proves the channel; only transport errors count
    /// against it, and a cancelled task is neither.
    private func noteCommandResult(started: Date, response: URLResponse?, error: Error?) {
        let ended = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if response is HTTPURLResponse {
                self.commandChannel.noteResponse(at: ended)
            } else if let urlError = error as? URLError, urlError.code != .cancelled {
                self.commandChannel.noteFailure(started: started, ended: ended)
            }
        }
    }

    /// Saved copies took over a user Play while SlimProto stayed live but no
    /// command reached LMS. Until a web request gets an answer again the
    /// session is offline in every way that matters (LMS can't be told
    /// anything), so the offline paths must not take `connectionIsLive` for
    /// "online": a probe watches for the answer, then moves LMS to the copies.
    private var copiesOverDeadCommands = false
    /// Bumped when copies take over a user Play: pending plain-play retries stop.
    private var sendJSONRPCPlayGeneration = 0
    /// Last logged picture of the copy fallback's facts (logged on change).
    private var lastCopyFallbackPicture: String?
    private var commandProbeGeneration = 0

    /// SlimProto live AND the copies aren't riding out a dead command channel:
    /// what the offline/lifeboat paths mean by "online".
    private var linkUsable: Bool { connectionIsLive && !copiesOverDeadCommands }

    private func beginCopiesOverDeadCommands() {
        guard !copiesOverDeadCommands else { return }
        copiesOverDeadCommands = true
        commandProbeGeneration += 1
        os_log(.default, log: logger, "📴 Saved copies play over a live SlimProto link - LMS can't be told anything until a web request is answered")
        probeCommandChannel(generation: commandProbeGeneration, attempt: 1)
    }

    /// STMs / STMd / STMu for our own playback. While saved copies ride out a
    /// dead command channel LMS thinks we're paused (or on another song): a
    /// track event over the live socket would flip it to playing or make it
    /// send the next song (StreamingController: Started on a PAUSED player).
    /// Offline these are held by SlimProtoClient and dropped at the HELO;
    /// here they are dropped now, and the probe's jump puts LMS right.
    private func sendPlaybackEvent(_ code: String) {
        if copiesOverDeadCommands {
            os_log(.default, log: logger, "📴 Not sending %{public}s - the saved copy plays while LMS can't be told", code)
            return
        }
        client.sendStatus(code)
    }

    private func endCopiesOverDeadCommands(reason: String) {
        guard copiesOverDeadCommands else { return }
        copiesOverDeadCommands = false
        commandProbeGeneration += 1
        os_log(.default, log: logger, "📴 Command link check stopped (%{public}s)", reason)
    }

    /// Every 5s while the copies ride out a dead command channel: one status
    /// request. The first answer means LMS can be told where we are.
    private func probeCommandChannel(generation: Int, attempt: Int) {
        let delay: TimeInterval = attempt == 1 ? 3 : 5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.copiesOverDeadCommands, self.commandProbeGeneration == generation else { return }
            let status: [String: Any] = ["id": 1, "method": "slim.request",
                                         "params": [self.settings.playerMACAddress, ["status", "-", 1]]]
            self.sendJSONRPCCommandDirect(status) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self = self, self.copiesOverDeadCommands, self.commandProbeGeneration == generation else { return }
                    guard response["result"] != nil else {
                        if attempt % 6 == 0 {
                            os_log(.default, log: self.logger, "📴 Command link still down (%d checks)", attempt)
                        }
                        self.probeCommandChannel(generation: generation, attempt: attempt + 1)
                        return
                    }
                    self.endCopiesOverDeadCommands(reason: "LMS answered")
                    guard self.offlinePlaybackOwnsRecovery else { return }
                    guard self.connectionIsLive else {
                        // SlimProto went too: the reconnect moves LMS to us as after any outage.
                        return
                    }
                    os_log(.default, log: self.logger, "📴 Command link back - moving LMS to the saved copies")
                    self.lifeboatJumpConnection = nil  // same SlimProto connection: allow this jump
                    self.jumpLMSToLifeboatPosition()
                }
            }
        }
    }

    /// A retry of an undelivered user Play while the command channel is down
    /// costs nothing: it is waiting for the link, not failing.
    static func retryWaitsForCommandLink(userPlayUndeliveredFor: TimeInterval?, commandsDown: Bool) -> Bool {
        guard let age = userPlayUndeliveredFor, commandsDown else { return false }
        return age <= userPlayUndeliveredLimit
    }

    static func pauseOnServerEndsRetries(userPlayUndeliveredFor: TimeInterval?) -> Bool {
        guard let age = userPlayUndeliveredFor else { return true }
        return age > userPlayUndeliveredLimit
    }

    /// Set when a remote play was sent as a plain unpause; checked 3s later, until LMS has answered.
    private var resumeInPlaceCheck: UUID?
    /// Play was pressed after a pause LMS had not confirmed: the audio outputs
    /// at the press. nil once LMS pauses us, a call begins, or anything newer is pressed.
    private var playOverUnconfirmedPause: [String]?

    /// True if the server has started a stream since we last (re)connected.
    private var serverStartedStreamSinceConnect: Bool {
        guard let connected = lastConnectedAt, let started = lastServerStreamStartAt else { return false }
        return started >= connected
    }
    /// Ignore server-time polls until this instant. Set when a playlist-jump
    /// recovery is issued: the server computes displayed time as
    /// startOffset + the client's last STAT elapsed, and STATs sent during the
    /// reconnect window still carry the DEAD pre-background stream's position —
    /// so for up to ~1s after the jump the server reports startOffset + stale
    /// elapsed (observed: exactly 2× the resume position, bd LMS_StreamTest-egd
    /// follow-up). A 3s poll that samples that window paints and interpolates
    /// the spike on the lock screen ("timer hunts"). We know the true position
    /// (we chose it), so we seed the tracker and skip polls while poisoned.
    private var suppressServerTimePollsUntil: Date?
    /// A remote play that reconnects and recovers holds the saved position on
    /// screen from the press to the jump. Meanwhile LMS stops the player on
    /// reconnect (strm 'q' zeroes the time) and reports the previous jump's
    /// start offset (device log 2026-10-17: 234 → 0 → 227 → 234). The jump's
    /// own window takes over; ends with the outage hold.
    private var holdTimeUntilRecoveryJump = false
    /// A remote play that reconnects is waiting for the server; a pause or
    /// stop clears it (bd kpu0).
    private var copyFallbackForPlay: UUID?

    // MARK: - Player Synchronization (Multi-room Audio)
    private var jiffiesEpoch: TimeInterval = 0  // Offset between server time and local jiffies
    private var jiffiesOffsetList: [TimeInterval] = []  // Track drift for corrections (max 8 entries)
    private var syncGroupID: String?  // 10-digit sync group ID from serv packet

    /// Guards the two values below (read from URLSession threads).
    private let sessionLock = NSRecursiveLock()
    /// Counts the sessions ended by Reset All Settings: a JSON-RPC reply to a
    /// request sent in an earlier one is reported as failed.
    private var sessionEpoch = 0
    /// From `endSessionForReset()` to the next `connect()`: no server reply
    /// may save a playback position.
    private var sessionEndedByReset = false
    private let syncController: SyncController  // BASS_ATTRIB_FREQ rate matching for sub-100ms drift

    // MARK: - Gapless Playback Tracking
    private var expectingGaplessTransition: Bool = false  // Set to true after sending STMd, false when STRM received

    /// Set in `didStartDirectStream` when the server's `strm 's'` arrives with
    /// `autostart='0'` (waitForSync). STMs send is deferred to `didResumeStream`
    /// (when the server's 'u' unpause lands). Sending STMs at strm-receipt time
    /// in this case prematurely jumps the server's controller state machine to
    /// PLAYING, which then drops the subsequent STMl and never issues 'u'.
    private var pendingUnpauseSTMs: Bool = false

    // MARK: - Playing saved copies online (bd 5syr)
    /// A saved copy of a song, as played in place of LMS's stream.
    struct CopySource: Equatable {
        let index: Int
        let id: String
    }
    /// The song being decoded comes from a saved copy (queued or playing).
    private var decodingCopy: CopySource?
    /// The song playing now comes from a saved copy (Signal Path, handback).
    private(set) var playingCopy: CopySource?
    /// One per strm 's' / stop: a status reply for an older one is dropped.
    private var copyDecisionGeneration = 0
    /// STATs report 0 elapsed while we ask LMS where the strm starts (its
    /// status time is then the start offset), as squeezelite does after a flush.
    private var reportZeroElapsedWhileDeciding = false
    /// Subtracted from STAT elapsed after a handback: LMS adds the strm's
    /// start offset itself, our copy reports song time.
    private var statElapsedOffset: Double = 0
    /// The last STAT since the last strm was STMn: LMS skips ahead from the failed song.
    private var decodeErrorSinceStrm = false
    /// Counts LMS's strm 's', 'q' and 'f' (bd 92bz.30).
    private var streamCommandSerial = 0
    /// Counts SlimProto connects and disconnects: a failed open belongs to
    /// the connection its strm arrived on (bd 92bz.30).
    private var streamConnectionEpoch = 0
    /// Asks LMS to stream a song again after a superseded request took its
    /// stream. Main thread only.
    private lazy var streamRerequest = makeStreamRerequest()
    /// Address → LMS uuid, kept across launches (bd 92bz.3).
    let serverIdentityStore = ServerIdentityStore()
    /// What the probe of a connection found: see `verifiedServerIdentity`.
    struct ConnectionIdentity: Equatable {
        let token: ServerIdentityProbe.Token
        let identity: ServerIdentity
        /// The LMS listed our player as connected: web and SlimProto reach the same server.
        let verified: Bool
    }
    private var connectionIdentity: ConnectionIdentity?
    /// The server what is saved for recovery belongs to: the one the last
    /// connection LMS spoke on went to, kept through failed attempts to
    /// another; the LMS its web port answered as, once it has (RecoveryStore
    /// records it with each write). Main thread only.
    private(set) var recoverySession = RecoveryStore.SessionOwner()
    /// Where the app is now, for RecoveryStore: it keeps one saved position
    /// per server and exposes the one of this server (the rule is at the top
    /// of RecoveryStore.swift).
    var recoveryConnection: RecoveryStore.Connection {
        // As for the saved copies: an automatic failover that has reached
        // nothing is an attempt, and the app is still on the server before it.
        let target = copiesSettingsTarget
        let connected = serverSpokeOnThisConnection && serverConnectionToken != nil
        return RecoveryStore.Connection(
            owner: recoverySession.owner,
            settings: target?.endpoint,
            connected: connected,
            answered: connected ? serverVerification.answered : nil,
            awaitingAnswer: connected && awaitingIdentityAnswer,
            epoch: streamConnectionEpoch,
            playback: playbackOwnerIfNotTheSessions,
            configured: configuredEndpoints)
    }

    /// The primary and, if enabled, the backup in Settings.
    private var configuredEndpoints: Set<ServerEndpoint> {
        var configured: Set<ServerEndpoint> = []
        if !settings.serverHost.isEmpty {
            configured.insert(ServerEndpoint(host: settings.serverHost, webPort: settings.serverWebPort))
        }
        if settings.isBackupServerEnabled, !settings.backupServerHost.isEmpty {
            configured.insert(ServerEndpoint(host: settings.backupServerHost, webPort: settings.backupServerWebPort))
        }
        return configured
    }

    /// The saved position may go out as a command now: the server has
    /// spoken on this connection, the connection is not being closed, and
    /// it is a connection to the server Settings name (commands go to the
    /// web port in Settings; the position is this connection's server's).
    private var recoveryCommandsReachThisConnectionsServer: Bool {
        serverSpokeOnThisConnection && serverConnectionToken != nil
    }

    /// The server has sent a frame on the current connection, and it is not being closed.
    private var serverSpokeOnThisConnection: Bool {
        sessionEstablishedOnEpoch == streamConnectionEpoch && !connectionTearingDown
            && connectionManager.connectionState.isConnected
    }

    /// The web port has not answered on this connection yet, and it was asked a moment ago.
    private var awaitingIdentityAnswer: Bool {
        guard case .pending(answered: nil) = serverVerification, let asked = identityAskedAt else { return false }
        return Date().timeIntervalSince(asked) < Self.identityAnswerWait
    }

    /// The audio now is a stream ANOTHER SERVER than the session's started
    /// (a switch of server mid-song: the old server's download goes on and
    /// the song plays to its end; or the same address answers as another
    /// LMS since). Its position is the server's that supplied it: the LMS
    /// verified on the connection it arrived on, else the address it
    /// arrived from. nil when the stream is the session's server's (also
    /// one that arrived on an earlier connection to it: a reconnect is no
    /// change of server), and while a saved copy plays.
    private var playbackOwnerIfNotTheSessions: RecoveryStore.Owner? {
        guard let arrived = streamArrivedAt, let arrivedOn = streamArrivedOnEpoch,
              let established = sessionEstablishedOnEpoch, arrivedOn != established,
              !lifeboatActive, playingCopy == nil else { return nil }
        guard Self.isAnotherServer(streamVerifiedAs: streamOwner, arrivedAt: arrived, session: recoverySession,
                                   addressInConflict: serverIdentityStore.inConflict(arrived)) else { return nil }
        let state = audioManager.getPlayerState()
        guard audioManager.hasPushStream() || state == "Playing" || state == "Paused" || state == "Buffering" else { return nil }
        return streamOwner.map { .server($0) } ?? .endpoint(arrived)
    }

    /// A stream is another server's than the session's. Both verified: by
    /// their uuids. Otherwise (the stream's connection, or the session's so
    /// far, never said which LMS it is): the same server when the stream
    /// came from the session's own address and no other LMS has answered there.
    static func isAnotherServer(streamVerifiedAs stream: ServerIdentity?, arrivedAt: ServerEndpoint,
                                session: RecoveryStore.SessionOwner, addressInConflict: Bool) -> Bool {
        guard let sessions = session.owner else { return false }
        if let stream = stream, case .server(let now) = sessions { return stream != now }
        return arrivedAt != session.endpoint || addressInConflict
    }

    /// A recovery that reads the saved position and acts on it later (a
    /// delay, a reply): void once Reset All Settings ended the session or
    /// the app is on another server than when it started. A new connection
    /// to the same server does not void it: a silent recovery waiting for
    /// the server and the retries of an outage hold are meant to carry over
    /// a reconnect.
    struct RecoveryOperation: Equatable {
        let session: Int
        let ownership: Int
        /// The save the position was read from (`RecoveryStore.ResumeUnit.revision`):
        /// the jump uses up that one, not a later one.
        let revision: Int
        /// The connection it started on.
        let connection: Int
        /// The address commands went to when it started.
        let destination: ServerEndpoint?
    }

    private func beginRecoveryOperation() -> RecoveryOperation {
        let unit = RecoveryStore.shared.resumeUnit()
        return RecoveryOperation(session: currentSessionEpoch, ownership: unit.generation, revision: unit.revision,
                                 connection: streamConnectionEpoch, destination: settingsTarget?.endpoint)
    }

    /// A saved position read for `operation` may be sent as a jump now: it
    /// is still the position of the server the app is on, commands still go
    /// where they went when it was read, and that is this connection's
    /// server. Checked immediately before every jump.
    private func jumpMayGoOut(for operation: RecoveryOperation) -> Bool {
        isCurrent(operation) && operation.destination == settingsTarget?.endpoint
            && recoveryCommandsReachThisConnectionsServer
    }

    /// A recovery is put off just before its jump (the server, the
    /// connection or the address commands go to changed since it read the
    /// saved position, or is changing): it starts over a moment later, on
    /// what is true then. Silent: the mute stays. After `serverWaitAttempts`
    /// in a row it is given up like a wait for the server that ran out.
    private func suspendRecoveryBeforeJump(shouldPlay: Bool, landPausedEvenIfPlaying: Bool, why: String) {
        os_log(.default, log: logger, "[APP-RECOVERY] 🏷️ Not sending the saved position: %{public}s - starting over", why)
        isRecoveryInProgress = false
        recoverySuspensions += 1
        guard recoverySuspensions <= Self.serverWaitAttempts else {
            recoverySuspensions = 0
            if shouldPlay {
                pendingRecoveryTrigger = .networkRestored   // retried by the next reconnect
            } else {
                settleSilentRecoveryAudio(reason: "server changed")
            }
            return
        }
        if !shouldPlay { silentRecoveryWaiting = true }
        let epoch = currentSessionEpoch
        let generation = recoveryGeneration
        // Started by a pending resume: so is the recovery that starts over.
        let resuming = resumeRecovery.flatMap { $0.generation == generation ? $0.intent : nil }
        let wasPausedOffline = lifeboatPausedLocally
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.serverWaitInterval) { [weak self] in
            guard let self = self, self.currentSessionEpoch == epoch else { return }
            if shouldPlay && self.lifeboatPausedLocally && !wasPausedOffline {
                os_log(.info, log: self.logger, "[APP-RECOVERY] 🏷️ Not starting over: paused offline since")
                self.recoverySuspensions = 0
                return
            }
            guard self.recoveryGeneration == generation else {
                // Another recovery ran meanwhile: it owns playback (and the mute).
                if !shouldPlay { self.silentRecoveryWaiting = false }
                return
            }
            self.performPlaylistRecovery(shouldPlay: shouldPlay, serverWaitAttempt: 1,
                                         landPausedEvenIfPlaying: landPausedEvenIfPlaying, resuming: resuming)
        }
    }

    /// A reply to a request `operation` sent may be acted on, with a jump
    /// too: the app is on the server, the connection and the address it
    /// was asked on (the kept-session check, LMS-moved-on, the
    /// forgotten-restart correction, paused-on-server).
    private func stillOnItsConnection(_ operation: RecoveryOperation) -> Bool {
        operation.connection == streamConnectionEpoch && jumpMayGoOut(for: operation)
    }

    private func isCurrent(_ operation: RecoveryOperation) -> Bool {
        guard operation.session == currentSessionEpoch else { return false }
        guard operation.ownership == RecoveryStore.shared.generation else {
            os_log(.default, log: logger, "🏷️ A recovery step started on another server (connection %d, now %d) - dropped",
                   operation.connection, streamConnectionEpoch)
            return false
        }
        return true
    }

    /// The jump targets kept in memory are indexes into one server's queue:
    /// gone when the app is on another server. Call before using one.
    /// The clock was just set from a source of the server the app is on.
    private func clockIsThisServers() {
        dropRecoveryTargetsOfAnotherServer()
        playbackClockIsUnknown = false
    }

    private func dropRecoveryTargetsOfAnotherServer() {
        let now = RecoveryStore.shared.generation
        guard now != recoveryTargetsGeneration else { return }
        recoveryTargetsGeneration = now
        if playbackOwnerIfNotTheSessions == nil, !lifeboatActive, playingCopy == nil {
            // The clock is the server's before (its time, or a position
            // saved for it that a jump went out with): it says nothing about
            // this server, and must not be saved as its.
            playbackClockIsUnknown = true
            suppressServerTimePollsUntil = nil
            os_log(.default, log: logger, "🏷️ The clock is the server's before - nothing is saved from it here until this server reports its time")
            updateServerTime(position: 0.0, isPlaying: false)
            fetchServerTime()
        }
        guard audibleRecoveryTarget != nil || reconnectTarget != nil || handbackCandidate != nil
                || pausedPlace != nil || holdTimeUntilRecoveryJump else { return }
        os_log(.default, log: logger, "🏷️ The app is on another server: the jump targets kept for the one before are dropped")
        audibleRecoveryTarget = nil
        reconnectTarget = nil
        reconnectTargetTrack = nil
        pausedPlace = nil
        handbackCandidate = nil
        holdTimeUntilRecoveryJump = false
    }
    /// Asks the LMS behind each new connection for its uuid. Main thread only.
    private lazy var serverIdentityProbe = makeServerIdentityProbe()
    /// The STMd of a copy queued behind the playing song waits until that copy
    /// plays: at most one song queued behind the playing one.
    private var copyDecodeEndHeld = false {
        didSet { if !copyDecodeEndHeld { copyToRestart = nil } }
    }
    /// The song queued behind the playing one was cut and its copy can't
    /// continue it: the copy starts from the top when that song's turn comes.
    private var copyToRestart: CopySource?
    /// A copy plays the song our reconnect jump is about to target: armed for
    /// real (expectedHandbacks) only when the jump is sent.
    private var handbackCandidate: (index: Int, id: String, at: Date)?
    /// Our reconnect jumps whose 'q' and 's' may still come (handback): the one
    /// just sent, and any that got no reply — LMS can still run such a jump
    /// much later, on top of its retry (device log 2026-10-21 15:52: the first
    /// jump landed 25 s after it was sent, 8 s after the retry's strm). Each
    /// expires at `until`; a strm 's' consumes the one it answers to.
    private var expectedHandbacks: [(target: CopyPlaybackDecision.ExpectedHandback, until: Date)] = []
    /// LMS's strm 'q' for our own jump: the copy keeps playing until the strm 's'.
    private var handbackStopDeferred = false
    /// Asking LMS about a strm 's'; a strm 'p' meanwhile makes it start paused.
    private var copyDecisionPending = false
    private var pausedDuringCopyDecision = false
    /// The output drained (STMu) while we asked LMS about a gapless strm:
    /// nothing is left to queue behind, the song starts fresh (rig O22).
    private var drainedDuringCopyDecision = false

    // MARK: - Legacy Timer (for compatibility)
    private var serverTimeTimer: Timer?
    private var lastServerTimeFetchLog: Date?


    // MARK: - Initialization
    init(audioManager: AudioManager) {
        self.audioManager = audioManager
        self.client = SlimProtoClient()
        self.commandHandler = SlimProtoCommandHandler()
        self.connectionManager = SlimProtoConnectionManager()
        self.simpleTimeTracker = SimpleTimeTracker()
        self.syncController = SyncController(audioManager: audioManager)

        setupDelegation()
        setupAudioCallbacks()
        setupAudioPlayerIntegration()
        setupSyncController()
        replayGainModeObserver = NotificationCenter.default.addObserver(
            forName: .replayGainModeChanged, object: nil, queue: .main) { [weak self] note in
            self?.replayGainModeChanged(note)
        }
        RecoveryStore.shared.connection = { [weak self] in self?.recoveryConnection ?? RecoveryStore.Connection() }
        // The login for a server was entered or changed: ask which LMS this
        // is again now (a 401 may have been the only thing in the way).
        serverLoginObserver = NotificationCenter.default.addObserver(
            forName: .serverLoginChanged, object: nil, queue: .main) { [weak self] _ in
            self?.askServerIdentityAgainIfDue(after: 0)
        }

        #if DEBUG
        os_log(.info, log: logger, "SlimProtoCoordinator initialized with Material-style time tracking")
        #endif
    }
    
    // MARK: - Setup
    private func setupDelegation() {
        // Connect client to coordinator
        client.delegate = self
        
        // Connect command handler to client and coordinator
        commandHandler.slimProtoClient = client
        commandHandler.delegate = self
        
        
        client.commandHandler = commandHandler
        
        // Connect connection manager to coordinator
        connectionManager.delegate = self
    }
    
    private func setupAudioCallbacks() {
        // Set up track ended callback (already invoked on main — the BASS
        // end-sync in AudioPlayer.setupCallbacks marshals before delegating)
        audioManager.onTrackEnded = { [weak self] in
            self?.commandHandler.notifyTrackEnded()
        }
        
        // Connect audio manager back to coordinator for lock screen support
        audioManager.slimClient = self
    }
    
    
    // MARK: - Audio Manager Integration Enhancement
    func setupNowPlayingManagerIntegration() {
        // Simple integration - just set the coordinator reference
        audioManager.getNowPlayingManager().setSlimClient(self)

        os_log(.info, log: logger, "✅ Simplified time tracking connected via AudioManager")
    }


    // MARK: - Public Interface
    func connect() {
        os_log(.info, log: logger, "Starting connection to %{public}s server...", settings.currentActiveServer.displayName)
        // Only a connect to a server opens the session again: after Reset All
        // Settings there is none until setup is done (bd 92bz.11).
        if !settings.activeServerHost.isEmpty {
            sessionLock.lock()
            sessionEndedByReset = false
            sessionLock.unlock()
            RecoveryStore.shared.open()
        }
        
        lastKnownHost = settings.activeServerHost
        lastKnownPort = UInt16(settings.activeServerSlimProtoPort)
        
        connectionManager.willConnect()
        client.updateServerSettings(host: settings.activeServerHost, port: UInt16(settings.activeServerSlimProtoPort))
        connectKeepingFreshSocket()
    }

    /// client.connect(), but when it keeps a socket that's already up, tell the
    /// connection manager: it just set .connecting/.reconnecting and no didConnect
    /// will come to undo that (health checks skip anything not .connected).
    private func connectKeepingFreshSocket() {
        if client.connect() == .keptConnected {
            connectionManager.didConnect()
            // No slimProtoDidConnect will come to run a recovery queued for this connect.
            // Not .networkRestored: the kept socket's own didConnect already ran that.
            if pendingRecoveryTrigger == .appOpen || pendingRecoveryTrigger == .lockScreen {
                handlePendingRecovery()
            }
        }
    }
    
    // MARK: - Ending the session (Reset All Settings, bd 92bz.11)

    /// Runs `body` unless the session was ended, atomically with the ending:
    /// a server reply that arrives on a URLSession thread either writes
    /// before the reset clears the stores or not at all.
    func whileSessionOpen(_ body: () -> Void) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if !sessionEndedByReset { body() }
    }

    /// Read when delayed work is set up (a timer, a request whose failure is
    /// acted on too) and compared before it acts: Reset All Settings ended
    /// the session it belonged to if the two differ.
    private var currentSessionEpoch: Int {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return sessionEpoch
    }

    /// Reset All Settings: end this session for good, before the settings
    /// are cleared. What a stop from the server does (audio, clock, polling,
    /// Now Playing), plus: replies still on their way are dropped, nothing
    /// is left to resume or recover, the offline copies go, and the
    /// connection is closed at once with no position save. Main thread.
    func endSessionForReset() {
        os_log(.default, log: logger, "🧹 Ending the session (Reset All Settings)")
        sessionLock.lock()
        sessionEndedByReset = true
        sessionEpoch += 1
        sessionLock.unlock()
        // No saved position is written from here to the next connect, by
        // anything (the gate is the store's own).
        RecoveryStore.shared.close()

        audioManager.stop()
        // stop() only pauses the push stream. Free it, and forget which server
        // the session was on: the next HELO (even to the same server) must be
        // a plain one, so LMS does its own stop and restart handling, and a
        // later unpause finds no old buffer to resume.
        audioManager.stopPushStreamPlayback()
        sessionServer = nil
        sessionEstablishedOnEpoch = nil
        connectionTearingDown = true   // until the next connection
        copiesSession = nil
        copyOwnership.ended()   // the push stream was freed above; claims made before stay void
        copyOwnership.bufferReleased()
        _ = copyOwnership.settle()
        streamArrivedOnEpoch = nil
        streamArrivedAt = nil
        verifiedOnEpoch = [:]
        failoverPending = nil
        // What the disconnect report does for the stream requests (bd 92bz.30);
        // no report follows this close.
        streamConnectionEpoch += 1
        streamRerequest.void()
        audioManager.forgetSupersededStreamOpen()
        standDownRecovery()
        lifeboatRestartMuted = false
        // Nothing the user asked for is still wanted: a pause LMS never
        // confirmed would hold the next server's unpause and be sent again.
        remotePlayIntent = nil
        resumeInPlaceCheck = nil
        playOverUnconfirmedPause = nil
        playIdentityWaitUntil = nil   // its waiting callback is void
        recoveryStartsBy = nil
        // The stream was freed above: it is not a restart still opening, and
        // the next session's resume is not skipped for it (bd 92bz.43).
        lastServerStreamStartAt = nil
        userPauseIntent = nil
        userPausePendingSince = nil
        commandHandler.isPausedByLockScreen = false
        resetSlowLinkStateForNewStream()
        sendJSONRPCPlayGeneration += 1
        // What the disconnect report does for the server's identity (no report follows).
        serverIdentityProbe.cancel()
        connectionIdentity = nil
        serverVerification = .none
        identityAskedAt = nil
        changedAddressListing = nil
        recoverySession.ended()
        silentResumeAwaitingIdentity = nil
        playbackClockIsUnknown = false
        recoverySuspensions = 0
        audibleRecoveryTarget = nil
        reconnectTarget = nil
        reconnectTargetTrack = nil
        pausedPlace = nil
        handbackCandidate = nil
        copyDecisionGeneration += 1
        copyDecisionPending = false
        decodingCopy = nil
        playingCopy = nil
        abandonLifeboat(stopLocal: false)   // ends the outage hold and the offline bookkeeping
        pendingRecoveryTrigger = .none
        wasPlayingBeforeDisconnect = false
        wasPausedBeforeDisconnect = false
        expectingGaplessTransition = false
        syncGroupID = nil

        updateServerTime(position: 0.0, duration: 0.0, isPlaying: false)
        stopServerTimeFetching()
        stopPlaybackHeartbeat()
        stopRadioMetadataRefreshTimer()
        stopQueueWatch()
        audioManager.getNowPlayingManager().clearNowPlayingInfo()

        lifeboat.removeAll()

        connectionManager.persistForPlayback = false
        connectionManager.sessionEnded()
        client.abandonConnection()
    }

    /// A playlist recovery under way stands down (as when a user play
    /// takes a silent one over): its server wait, its pause and its
    /// re-sends are for the old session. Nothing stays muted for the next.
    /// Stop the audio first.
    private func standDownRecovery() {
        recoveryGeneration += 1
        isRecoveryInProgress = false
        currentRecoveryIsSilent = false
        silentRecoveryPauseGeneration = nil
        silentRecoveryWaiting = false
        awaitingSilentRecoveryUnmute = false
        audioManager.disableSilentRecoveryMode()
    }

    func disconnect() {
        os_log(.info, log: logger, "🔌 Disconnecting from server with position save")
        DispatchQueue.main.async { [weak self] in
            self?.endOutageHold(reason: "user disconnect")
        }
        connectionManager.userInitiatedDisconnection()
        beginConnectionTeardown()
        client.disconnectWithPositionSave()
    }

    /// A deliberate disconnect starts: the socket closes a moment later
    /// (after the SHUT; `restartConnection` waits half a second), and its
    /// report comes later still. From here on the connection's identity is
    /// void: nothing that is still on its way (an identity answer, a reply
    /// that would be taken for this server's) counts. Main thread.
    private func beginConnectionTeardown() {
        guard !connectionTearingDown else { return }
        connectionTearingDown = true
        playOverUnconfirmedPause = nil
        streamConnectionEpoch += 1
        serverIdentityProbe.cancel()
        connectionIdentity = nil
        serverVerification = .none
        identityAskedAt = nil
        changedAddressListing = nil
        identityProbeEndedAt = nil
        followSavedCopiesServer()
    }
    
    func restartConnection() async {
        os_log(.info, log: logger, "🔄 Restarting connection to apply new capabilities...")
        
        // Quick disconnect without position saving (just a reconnect)
        await MainActor.run {
            beginConnectionTeardown()
            client.disconnect()
        }
        
        // Wait briefly for clean disconnect
        try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
        
        // Reconnect with new capabilities
        await MainActor.run {
            connect()
        }
        
        os_log(.info, log: logger, "✅ Connection restart completed")
    }
    
    func updateServerSettings(host: String, port: UInt16) {
        // Store current settings for change detection
        lastKnownHost = host
        lastKnownPort = port
        streamRerequest.void()  // asked of the server we are leaving

        // Update the client
        client.updateServerSettings(host: host, port: port)

        os_log(.info, log: logger, "Server settings updated and tracked - Host: %{public}s, Port: %d", host, port)
    }

    /// Settings › Switch: the user's own change of server. (An automatic
    /// failover connects by itself, see connectionManagerShouldReconnect.)
    func switchToOtherServer() {
        if silentRecoveryOwnsMute {
            // Its muted stream is the old server's: freed before the mute
            // lifts, even while it is still opening.
            audioManager.stop()
            audioManager.stopPushStreamPlayback()
            copyOwnership.bufferReleased()
            standDownRecovery()
        }
        connectionManager.resetAllReconnectionTracking()
        settings.switchToOtherServer()
        updateServerSettings(host: settings.activeServerHost, port: UInt16(settings.activeServerSlimProtoPort))
        Task { await restartConnection() }
    }

    func resetConnectionManager() {
        // Reset ALL reconnection tracking to prevent failover interference when user manually changes servers
        connectionManager.resetAllReconnectionTracking()
        os_log(.info, log: logger, "✅ Connection manager reset - all reconnection tracking cleared")
    }

    private func startPlaybackHeartbeat() {
        stopPlaybackHeartbeat()

        // Only during active playback, send STMt every second like squeezelite
        // NOTE: Position saving is in NowPlayingManager.updateNowPlayingTime() (LMS_StreamTest-6lb)
        // NowPlayingManager's timer never stops, so position is saved even when disconnected
        //
        // Scheduled on RunLoop.main in .common mode (NOT Timer.scheduledTimer which uses
        // .default) so it fires reliably during WebView scroll/animation, lock-screen
        // transitions, and background-audio mode. With .default, multi-room sync would
        // see 3-5s STMt gaps whenever the main thread entered tracking mode, causing
        // the LMS server to bail on the sync group ("playPoint too old"). Same fix as
        // the radio metadata refresh timer (commit 397beac).
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }

            // Only process if actively playing (not paused/stopped)
            let playerState = self.audioManager.getPlayerState()
            if playerState == "Playing" && !self.commandHandler.isPausedByLockScreen {
                // Send STMt to server (will fail silently if disconnected)
                self.client.sendStatus("STMt")
                // Drive SyncController on the same cadence as STMt — server measures
                // drift from STMt timestamps, so our rate corrections decide right when
                // the server sees fresh data.
                self.tickSyncController()
                // Sample wire bitrate from BASS_FILEPOS_DOWNLOAD and apply to
                // AudioPlayer.StreamInfo. Replaces LMS's source-file bitrate
                // with the *actual* stream bitrate — correct for transcoded
                // streams. nil during the initial ~3s prefetch burst, then
                // stabilizes over the measurement window.
                self.audioManager.sampleAndApplyMeasuredBitrate()
            }
        }
        playbackHeartbeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPlaybackHeartbeat() {
        playbackHeartbeatTimer?.invalidate()
        playbackHeartbeatTimer = nil
    }

    /// Polls fresh metadata every 15s for radio streams (duration=0). Mirrors
    /// the lifecycle of startPlaybackHeartbeat — tied to active playback only.
    /// First tick checks duration; if > 0 (track-based content) the timer
    /// stops itself, so this is safe to call unconditionally on stream start.
    /// Scheduled on RunLoop.main in .common mode so it fires reliably while
    /// the app is backgrounded under UIBackgroundModes=audio (the default
    /// .default mode can be paused for non-audio threads in background).
    private func startRadioMetadataRefreshTimer() {
        stopRadioMetadataRefreshTimer()
        os_log(.info, log: logger, "🔄 Starting radio metadata refresh timer (15s interval)")

        let timer = Timer(timeInterval: 15.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }

            // Self-disable for track-based content; sendTrackStarted handles those refreshes.
            let duration = self.audioManager.getDuration()
            if duration > 0 {
                os_log(.info, log: self.logger, "🔄 Stream has duration %.2fs - stopping radio metadata refresh timer", duration)
                self.stopRadioMetadataRefreshTimer()
                return
            }

            // Skip while paused or lock-screen-paused; resume() restarts the timer.
            let playerState = self.audioManager.getPlayerState()
            guard playerState == "Playing", !self.commandHandler.isPausedByLockScreen else { return }

            os_log(.debug, log: self.logger, "🔄 Radio metadata refresh tick")
            self.fetchCurrentTrackMetadata()
        }
        metadataRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopRadioMetadataRefreshTimer() {
        metadataRefreshTimer?.invalidate()
        metadataRefreshTimer = nil
    }

    // MARK: - Connection State (Enhanced)
    var connectionState: String {
        return connectionManager.connectionState.displayName
    }
    
    var isConnected: Bool {
        return connectionManager.connectionState.isConnected
    }

    /// When the current SlimProto connection was established (nil before the first).
    var connectedAt: Date? { lastConnectedAt }

    private func setupAudioPlayerIntegration() {
        audioManager.setCommandHandler(commandHandler)
    }
    
    // MARK: - Audio Player Event Handlers
    func handleAudioPlayerDidStartPlaying() {
        os_log(.info, log: logger, "🎵 Audio playback actually started - sending STMs")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.lifeboatHoldsSession else { return }
            self.endOutageHold(reason: "playback started")
        }

        // This is when we should send STMs (track started playing)
        // Only after RESP and STMc have been sent
        sendPlaybackEvent("STMs")
        // As in handleDecoderDidStartPlayback.
        if holdUnpauseForPendingUserPause() { audioManager.pause() }
    }
    
    deinit {
        stopServerTimeFetching()  // Stop our simplified server time fetching
        stopQueueWatch()
        if let observer = replayGainModeObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = serverLoginObserver { NotificationCenter.default.removeObserver(observer) }
        // Use position-saving disconnect when app is being deallocated
        client.disconnectWithPositionSave()
    }
    
    // MARK: - Recovery State Management
    // All recovery state below is main-thread-confined: check-and-set, clears,
    // and every timeout/completion closure that touches it hops to main first.
    private var isRecoveryInProgress = false
    /// Whether the lock-holding recovery is a silent (shouldPlay=false) one.
    /// A silent recovery rejected by the lock must NOT unmute when the holder
    /// is itself silent — the holder's dance owns the unmute (bd 34l).
    private var currentRecoveryIsSilent = false
    /// Read-only view for ContentView's app-open pre-mute (bd 34l): don't VOL-mute
    /// audio that an in-flight recovery (e.g. lock-screen resume) already owns.
    var isRecoveryActive: Bool { isRecoveryInProgress }
    /// Monotonic token identifying the current recovery. The 10s stuck-lock timeout
    /// and the playlist-jump completion capture their generation and no-op if a
    /// newer recovery has since started — a stale timer must not clear a later
    /// recovery's lock or unmute its mid-establishment silent stream (audio burst).
    private var recoveryGeneration = 0
    // Armed during silent (app-open) recovery once the pause command is sent. The unmute
    // is gated on the real STMp pause confirmation in didPauseStream() rather than a fixed
    // timer, so DSP gain is only restored after audio has actually stopped flowing.
    private var awaitingSilentRecoveryUnmute = false
    /// The silent recovery whose pause hasn't been sent yet. The pause goes out
    /// when its muted stream starts playing, or from the fallback timer.
    private var silentRecoveryPauseGeneration: Int?
    /// Set by a user play: a silent recovery must not keep re-sending its pause.
    private var silentPauseResendCancelled = false
    /// A silent recovery is waiting for the server to talk on the connection.
    private var silentRecoveryWaiting = false
    /// What a silent recovery's jump went out for (`track`: its id, if known).
    private var silentRecoveryJump: (target: RecoveryTarget, track: String?, operation: RecoveryOperation)?
    /// The silent recovery whose stream failed (see `silentRecoveryFailed`).
    private var failedSilentRecovery: (generation: Int, stopSent: Bool)?
    /// Its mute and its pause stay armed until LMS is known to be silent.
    var failedSilentRecoveryHoldsMute: Bool {   // not private: AudioManager's mute ceiling
        failedSilentRecovery?.generation == recoveryGeneration && silentRecoveryPauseGeneration == recoveryGeneration
    }

    /// A silent recovery owns the mute: waiting, mid jump, or waiting to pause or unmute.
    var silentRecoveryOwnsMute: Bool {   // not private: tests
        silentRecoveryWaiting
            || (isRecoveryInProgress && currentRecoveryIsSilent)
            || silentRecoveryPauseGeneration != nil
            || awaitingSilentRecoveryUnmute
    }
    
    // MARK: - Playlist-Based Position Recovery (Home Assistant Approach)
    
    /// Save current playback position and playlist state for recovery
    func saveCurrentPositionForRecovery() {
        // Whose position this is is known on the main thread only.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.saveCurrentPositionForRecovery() }
            return
        }
        // Get current position from SimpleTimeTracker (most accurate, live position)
        let currentPosition = getCurrentTimeForSaving()
        guard currentPosition > 0 else {
            os_log(.info, log: logger, "💾 No current position to save for recovery")
            return
        }
        guard pausedPlace == nil else { return }  // saved at the pause; LMS may be on another song
        // The reply writes later: the index for the server this was asked
        // on, the position for the server whose audio plays (the same one,
        // except just after a switch of server).
        let owner = RecoveryStore.shared.ownerNow()
        let positionOwner = RecoveryStore.shared.positionOwnerNow()

        // The request goes to the web port Settings name NOW. If that is not
        // the session's server (Settings were just edited or switched, and
        // this is the save before the disconnect), its queue index is
        // another server's: keep the position we have, ask nothing.
        guard let session = recoverySession.endpoint, session == settingsTarget?.endpoint else {
            RecoveryStore.shared.save(position: currentPosition, at: Date(), owner: positionOwner)
            os_log(.default, log: logger, "💾 Saved %.2f seconds without asking the server for its index: commands go to another server than the session's now",
                   currentPosition)
            return
        }

        // Query server for current playlist state (but use local time for position)
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1, "tags:u,K,c,V"]]
        ]

        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            // URLSession calls this on its own thread: the save is made on main.
            DispatchQueue.main.async {
                guard let self = self,
                      let result = response["result"] as? [String: Any] else {
                    os_log(.info, log: self?.logger ?? OSLog.default, "💾 Could not get server status for recovery")
                    return
                }

                guard self.pausedPlace == nil else { return }
                // Parse playlist_cur_index - could be Int or String
                let playlistCurIndex: Int
                if let indexAsInt = result["playlist_cur_index"] as? Int {
                    playlistCurIndex = indexAsInt
                } else if let indexAsString = result["playlist_cur_index"] as? String,
                          let indexParsed = Int(indexAsString) {
                    playlistCurIndex = indexParsed
                } else {
                    os_log(.info, log: self.logger, "💾 Could not parse playlist index for recovery: %{public}@",
                           String(describing: result["playlist_cur_index"]))
                    return
                }

                // Save to user preferences for recovery (using live position, not server time).
                // Not after Reset All Settings ended the session this was asked in:
                // the store takes nothing then.
                // One save: track, second and when are stored together.
                RecoveryStore.shared.save(index: self.acceptedServerRecoveryIndex(playlistCurIndex, owner: owner), indexOwner: owner,
                                          position: currentPosition, at: Date(), owner: positionOwner)
                self.noteLiveTrack(result)

                os_log(.info, log: self.logger, "💾 Saved recovery state: track %d at %.2f seconds (live position)", playlistCurIndex, currentPosition)
            }
        }
    }

    // MARK: - Recovery Index (single write path, bd LMS_StreamTest-433.5.4)

    /// lyrplay_recovery_index previously had four racing writers (local
    /// boundary increment, 3s server-time poll, position-save roundtrip, and
    /// two no-op self-assignments). A poll response that left the server
    /// BEFORE a gapless boundary could land AFTER the local increment and
    /// rewind the index — the next recovery then jumped to the PREVIOUS track.
    /// All writes now route through the two methods below. UserDefaults-backed
    /// (thread-safe) because the position-save write arrives on a URLSession
    /// completion thread.

    /// Reject a server-derived index that moves BACKWARD within a short window
    /// after a local boundary bump — it's a stale in-flight response. Backward
    /// moves outside the window are legitimate (user picked an earlier track).
    static func acceptServerRecoveryIndex(current: Int, proposed: Int, secondsSinceBoundaryBump: TimeInterval) -> Bool {
        if proposed >= current { return true }
        return secondsSinceBoundaryBump > 10.0
    }

    /// Local increment at a gapless track boundary — always wins, stamps its time.
    func bumpRecoveryIndexAtBoundary() {
        // Missing index: bumping would invent track 1, a valid jump target.
        // Leave it missing; the 3s poll or recovery's status query fills it in (bd 27ye).
        // The song that just ended came from another server than the session's
        // (it played on after a switch): the session's index is not its.
        guard playbackOwnerIfNotTheSessions == nil else {
            os_log(.info, log: logger, "📍 Track boundary of another server's song - this server's recovery index stays")
            return
        }
        guard let bumped = Self.indexAfterBoundary(RecoveryStore.shared.index().value) else {
            os_log(.info, log: logger, "📍 Track boundary: no recovery index saved - not bumping")
            return
        }
        RecoveryStore.shared.setIndex(bumped)
        RecoveryStore.shared.setIndexBumpedAt(Date().timeIntervalSince1970)
        os_log(.info, log: logger, "📍 Track boundary: recovery index incremented to %d", bumped)
    }

    /// Index after a gapless boundary, or nil when none is saved.
    static func indexAfterBoundary(_ saved: Int?) -> Int? {
        saved.map { $0 + 1 }
    }

    /// Server-derived index (status poll / position-save roundtrip), stale-guarded.
    func setRecoveryIndexFromServer(_ index: Int, owner: RecoveryStore.OwnerAtStart? = nil) {
        if let index = acceptedServerRecoveryIndex(index, owner: owner) {
            RecoveryStore.shared.setIndex(index, owner: owner)
        }
    }

    /// `index` if it may be written as the recovery index; nil when it is not ours or stale.
    private func acceptedServerRecoveryIndex(_ index: Int, owner: RecoveryStore.OwnerAtStart?) -> Int? {
        // Playing downloaded copies: LMS's index is where it was left, not where
        // we are (device log 2026-10-19: a save on a reconnect timeout put back
        // track A after an offline skip to B, and the jump went to A).
        guard !lifeboatUsed else {
            os_log(.info, log: logger, "📍 Ignoring server recovery index %d - playing downloaded copies", index)
            return nil
        }
        // Against the set this index is written to: the owner's, which is
        // not the current one when the reply is for the server before.
        let (current, bumpedAt) = RecoveryStore.shared.indexState(for: owner)
        let sinceBump = Date().timeIntervalSince1970 - bumpedAt
        guard Self.acceptServerRecoveryIndex(current: current, proposed: index, secondsSinceBoundaryBump: sinceBump) else {
            os_log(.info, log: logger, "📍 Rejected stale server recovery index %d (current %d, %.1fs after boundary bump)", index, current, sinceBump)
            return nil
        }
        return index
    }

    /// Clear the silent-recovery unmute latch and restore DSP gain, always on the main
    /// queue so the flag access is serialized with the arming and fallback timers (also on
    /// main). Safe no-op if the latch isn't armed. Call sites (didPauseStream/didStopStream)
    /// run on the socket queue, so this hop also keeps the BASS gain restore off that thread.
    private func finishSilentRecoveryIfArmed(reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.awaitingSilentRecoveryUnmute else { return }
            self.awaitingSilentRecoveryUnmute = false
            self.audioManager.disableSilentRecoveryMode()
            self.refreshMaterialStatus()
            os_log(.info, log: self.logger, "🔊 Silent recovery complete - volume restored (%{public}s)", reason)
        }
    }

    /// How many times `pauseSilentRecoveryWhenPlaying` looks, 0.5 s apart.
    static var silentStreamChecks = 16
    /// Fallback for streams that don't report playback start: pause once the
    /// player says Playing. A pause sent before the stream starts is a no-op on
    /// the server (Pause while buffering), so don't send it early. Checks every
    /// 0.5s, then settles.
    private func pauseSilentRecoveryWhenPlaying(generation: Int, checksLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.silentRecoveryPauseGeneration == generation else { return }
            // A push stream's STMs goes out in handleDecoderDidStartPlayback, which also
            // pauses; until then the server is still buffering and ignores a pause.
            if self.audioManager.getPlayerState() == "Playing" && !self.pendingUnpauseSTMs {
                self.sendSilentRecoveryPause(generation: generation, reason: "player state playing")
            } else if checksLeft > 1 {
                self.pauseSilentRecoveryWhenPlaying(generation: generation, checksLeft: checksLeft - 1)
            } else if self.recoveryGeneration == generation {
                self.silentRecoveryFailed(reason: "silent stream never played")
            } else {
                // The stream never played: end the recovery (pauses locally and on
                // the server if anything is flowing, then unmutes, clears the arm).
                self.settleSilentRecoveryAudio(reason: "silent stream never played")
            }
        }
    }

    /// A silent recovery's stream did not open or never played. LMS is not
    /// told (after an STMn it starts the next song, bd pwi1) but stopped, and
    /// the place goes back into the store for the next Play. Mute and pause
    /// stay armed until LMS is known to be silent: what it starts meanwhile
    /// is paused like the recovery's own stream, and then the mute ends.
    /// Must be called on main.
    private func silentRecoveryFailed(reason: String) {
        os_log(.default, log: logger, "[APP-RECOVERY] ⏹️ Silent recovery failed (%{public}s) - staying muted until LMS is silent", reason)
        audioManager.stop()
        guard !failedSilentRecoveryHoldsMute, let jump = silentRecoveryJump else { return }
        recoveryGeneration += 1   // the jump's reply and timers stand down
        isRecoveryInProgress = false
        awaitingSilentRecoveryUnmute = false
        silentRecoveryPauseGeneration = recoveryGeneration
        failedSilentRecovery = (recoveryGeneration, false)
        lastServerStreamStartAt = nil   // that stream is gone: it must not hold up a Play
        if isCurrent(jump.operation) {
            if !RecoveryStore.shared.hasPositionToRestore {
                RecoveryStore.shared.save(index: jump.target.index, position: jump.target.position, at: Date())
            }
            simpleTimeTracker.updateFromServer(time: jump.target.position, playing: false)
        }
        endFailedSilentRecovery(generation: recoveryGeneration)
    }

    static var failedSilentRecoveryInterval: TimeInterval = 1
    /// Asks LMS until it is silent. Stops it at most once, and only while it
    /// is at our track, on the connection the jump went out on.
    private func endFailedSilentRecovery(generation: Int) {
        // Over once a stream was paused, the user pressed Play, or the session ended.
        guard failedSilentRecoveryHoldsMute, recoveryGeneration == generation, let jump = silentRecoveryJump else { return }
        guard isCurrent(jump.operation), !lifeboatActive, playingCopy == nil else {
            standDownRecovery()   // another server, or the user plays saved copies
            return
        }
        let again = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.failedSilentRecoveryInterval) { [weak self] in
                self?.endFailedSilentRecovery(generation: generation)
            }
        }
        if audioManager.getPlayerState() == "Playing" && !pendingUnpauseSTMs {
            sendSilentRecoveryPause(generation: generation, reason: "player state playing")
            again()   // if a Play was being decided
            return
        }
        guard recoveryCommandsReachThisConnectionsServer else { again(); return }
        let asked = beginRecoveryOperation()
        let player = settings.playerMACAddress
        sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                  "params": [player, ["status", "-", 1, "tags:V"]]], timeout: 2.0) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, self.failedSilentRecoveryHoldsMute, self.recoveryGeneration == generation else { return }
                guard self.remotePlayIntent == nil, self.stillOnItsConnection(asked),
                      let status = response["result"] as? [String: Any], let mode = status["mode"] as? String else { again(); return }
                self.noteLiveTrack(status)
                let synced = status["sync_master"] != nil   // a stop would be the whole group's
                let track = Self.currentTrackID(fromStatus: status)
                if mode != "stop", !synced, self.failedSilentRecovery?.stopSent == false, self.stillOnItsConnection(jump.operation),
                   Self.playlistIndex(fromStatus: status) == jump.target.index, jump.track == nil || track == jump.track {
                    self.failedSilentRecovery?.stopSent = true
                    self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": [player, ["stop"]]],
                                                  timeout: 2.0) { [weak self] _ in
                        DispatchQueue.main.async { self?.endFailedSilentRecovery(generation: generation) }
                    }
                } else if mode == "play", !synced {
                    again()   // its stream is paused when it plays
                } else {
                    self.settleSilentRecoveryAudio(reason: "failed, LMS is silent", pauseOnServer: false)
                }
            }
        }
    }

    /// Paused live radio is not loaded again when the app is opened: there is
    /// no place in it to restore. LMS is left stopped on the station, from
    /// where every Play starts it afresh (from a pause it would only send an
    /// unpause, for a stream that is gone).
    private func leaveLiveRadioStopped(index: Int, generation: Int, operation: RecoveryOperation) {
        os_log(.default, log: logger, "[APP-RECOVERY] 📻 Track %d is live radio - leaving it stopped, not loading it", index)
        let sentAt = Date().timeIntervalSince1970
        let finish = { [weak self] (stopped: Bool) in
            guard let self = self, self.recoveryGeneration == generation, self.isRecoveryInProgress else { return }
            self.isRecoveryInProgress = false
            if stopped && self.stillOnItsConnection(operation) {
                self.simpleTimeTracker.updateFromServer(time: 0, playing: false)
                RecoveryStore.shared.jumpLanded(at: index, sentAt: sentAt, generation: operation.ownership, revision: operation.revision)
            }
            self.settleSilentRecoveryAudio(reason: "live radio", pauseOnServer: false)
        }
        if silentPreflightStatus?["mode"] as? String == "stop" { finish(true); return }
        if silentPreflightStatus?["sync_master"] != nil { finish(false); return }   // not the whole group
        sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                  "params": [settings.playerMACAddress, ["stop"]]]) { response in
            DispatchQueue.main.async { finish(response["result"] != nil) }
        }
    }

    /// A jump to a place in a track. Never with an offset into live radio: LMS
    /// drops that many bytes of the station's stream and then takes audio for
    /// titles, so what arrives can't be decoded (bd pwi1).
    private func jumpCommand(to target: RecoveryTarget, isLive: Bool) -> [Any] {
        let jump: [Any] = ["playlist", "jump", target.index, 1, 0]   // 0: noplay
        return isLive ? jump : jump + [["timeOffset": target.position]]
    }

    /// The pause goes over HTTP while STMs goes over SlimProto, and LMS ignores a
    /// pause that arrives before STMs (Pause while buffering is a no-op,
    /// StreamingController.pm). Simulator 2026-10-16: lost that race once and the
    /// fallback paused 4s late. Re-send until the STMp confirmation lands
    /// (["pause","1"] is idempotent).
    /// Stops early if another recovery took over or the user asked to play.
    private func resendSilentRecoveryPauseIfUnconfirmed(generation: Int, attemptsLeft: Int) {
        // Every 0.25s: each wait is played (muted) past the saved position.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self, self.awaitingSilentRecoveryUnmute, attemptsLeft > 0,
                  self.recoveryGeneration == generation, !self.silentPauseResendCancelled else { return }
            os_log(.info, log: self.logger, "⏸️ Silent recovery: pause not confirmed - sending again")
            self.sendJSONRPCCommand("pause")
            self.resendSilentRecoveryPauseIfUnconfirmed(generation: generation, attemptsLeft: attemptsLeft - 1)
        }
    }

    /// Pause a silent recovery's muted stream, once. Must be called on main.
    private func sendSilentRecoveryPause(generation: Int, reason: String) {
        // If a newer recovery started, it owns the stream now: pausing it or
        // arming our unmute latch would corrupt it.
        guard silentRecoveryPauseGeneration == generation else { return }
        // A user play is being decided: it takes this recovery over when it lands.
        guard remotePlayIntent == nil else { return }
        silentRecoveryPauseGeneration = nil
        guard recoveryGeneration == generation else { return }
        os_log(.info, log: logger, "⏸️ Silent recovery: pausing (%{public}s)", reason)

        // Arm the event-gated unmute BEFORE sending pause. didPauseStream() will
        // restore volume the moment the STMp pause confirmation lands — i.e. once
        // BASS is actually paused. The old fixed +2s timer could fire while the
        // stream was still playing (or before the async STRM start landed), which
        // is what leaked the intermittent (~10%) blip.
        awaitingSilentRecoveryUnmute = true

        sendJSONRPCCommand("pause")
        resendSilentRecoveryPauseIfUnconfirmed(generation: generation, attemptsLeft: 6)

        // Fallback ceiling: if the pause confirmation never arrives, unmute anyway
        // so the engine is never left muted. No-op if didPauseStream already did it.
        // Deliberately NOT generation-gated: its only job is "never stay muted",
        // which is safe to enforce in any generation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self = self, self.awaitingSilentRecoveryUnmute else { return }
            self.awaitingSilentRecoveryUnmute = false
            self.settleSilentRecoveryAudio(reason: "fallback timer")
        }
    }

    /// Nudge Material to poll player status NOW instead of waiting for its own
    /// (background-dazed) Cometd cycle. During app-open recovery the server is
    /// genuinely playing for ~2s before our pause lands; without this nudge
    /// Material can show "playing" for several more seconds after the pause.
    /// Same bus event Material fires internally after its own commands.
    private func refreshMaterialStatus() {
        #if os(iOS)
        guard let webView = webView else { return }
        DispatchQueue.main.async {
            webView.evaluateJavaScript(
                "if (typeof bus !== 'undefined' && bus.$emit) { bus.$emit('refreshStatus'); }",
                completionHandler: nil
            )
        }
        #endif
    }

    /// Timeout-path teardown for silent recovery (bd 34l): the STMp pause
    /// confirmation may never arrive, so unlike finishSilentRecoveryIfArmed
    /// (which runs AFTER a real pause), audio may still be flowing here.
    /// If the engine is muted and not settled ("Buffering"/stalled counts —
    /// BASS auto-resumes a stalled stream when data arrives, so it is NOT
    /// safe to unmute), pause locally, mark the tracker paused, and retry the
    /// server pause before restoring gain. Paused-at-position is silent
    /// recovery's intended end state; the re-sent pause re-aligns the server
    /// whenever it lands (didPauseStream then runs the full bookkeeping).
    /// Must be called on main.
    private func settleSilentRecoveryAudio(reason: String, pauseOnServer: Bool = true) {
        // This recovery is over: its pause must not fire on a later stream (the user's own play).
        silentRecoveryPauseGeneration = nil
        silentRecoveryWaiting = false
        if audioManager.isSilentRecoveryMuted {
            let state = audioManager.getPlayerState()
            if state != "Paused" && state != "Stopped" {
                os_log(.info, log: logger, "⏸️ %{public}s: state '%{public}s' may still be audible - pausing locally + retrying server pause", reason, state)
                audioManager.pause()
                simpleTimeTracker.updateFromServer(time: simpleTimeTracker.getCurrentTimeDouble(), playing: false)
                if pauseOnServer { sendJSONRPCCommand("pause") }
                // The retried pause lands asynchronously — poll Material again
                // after it should have settled so the UI doesn't sit on "playing".
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.refreshMaterialStatus()
                }
            }
        }
        audioManager.disableSilentRecoveryMode()
        refreshMaterialStatus()
        os_log(.info, log: logger, "🔊 Silent recovery complete - volume restored (%{public}s)", reason)
    }

    /// Early-return path when recovery has no data to jump with. THE BLIP (bd 34l,
    /// captured in device log 2026-07-12): a double-triggered app open (.networkRestored
    /// from the background reconnect timer + .appOpen from ContentView) runs two silent
    /// recoveries; the first consumes the recovery data and starts its muted jump→pause
    /// dance, the second lands here, and the old bare disableSilentRecoveryMode()
    /// unmuted the first one's STILL-PLAYING muted stream ~1s before any pause landed.
    /// For !shouldPlay, settle instead: pause BEFORE unmuting. pause is sent as
    /// explicit ["pause","1"], so the extra send is idempotent.
    private func finishRecoveryWithoutJump(shouldPlay: Bool, pauseOnServer: Bool = true) {
        if shouldPlay {
            audioManager.disableSilentRecoveryMode()
            sendJSONRPCCommand("play")
        } else {
            settleSilentRecoveryAudio(reason: "no recovery data", pauseOnServer: pauseOnServer)
            if pauseOnServer { sendJSONRPCCommand("pause") }
        }
        isRecoveryInProgress = false
    }

    /// Recovery waits for the server to talk on the new connection: checks every
    /// `serverWaitInterval`, up to `serverWaitAttempts` times (10s).
    static let serverWaitInterval: TimeInterval = 0.25
    static let serverWaitAttempts = 40
    /// How long a play waits for the server to say which LMS it is.
    static var identityWaitForPlay: TimeInterval = 10
    /// A play waits for the server's identity until then (one wait at a time).
    private var playIdentityWaitUntil: Date?
    /// A recovery was decided on and starts within this time.
    private var recoveryStartsBy: Date?
    /// A recovery on this connection has not decided yet what to do with
    /// the saved position (it is about to start, waits, is under way, or
    /// is a resume pending): the saved target is its, whole, until it has.
    /// Once it has (it ran, was skipped or rejected, is switched off, ran
    /// out of time) the server's status is followed again.
    private var savedTargetAwaitsRecovery: Bool {
        guard RecoveryStore.shared.hasPositionToRestore else { return false }
        return isRecoveryInProgress || silentRecoveryWaiting || silentResumeAwaitingIdentity != nil
            || playIdentityWaitUntil != nil || (recoveryStartsBy.map { $0 > Date() } ?? false)
    }

    /// `landPausedEvenIfPlaying`: a silent recovery lands paused even when LMS
    /// says it's playing (it only "plays" because it never got our offline
    /// pause, or restarted a forgotten player). Carried by the call, not a
    /// shared flag: LMS's own strm s can arrive (on the socket queue) between
    /// the request and the status reply (rig O20, 2026-10-19).
    func performPlaylistRecovery(shouldPlay: Bool = true, serverWaitAttempt: Int = 0,
                                 landPausedEvenIfPlaying: Bool = false, resuming: Int? = nil) {
        // Check-and-set must happen on the same queue that clears the lock (main).
        // The old recoveryQueue hop didn't serialize against main-thread clears, so
        // two near-simultaneous triggers could both pass the guard and interleave
        // (double playlist jump / double mute-unmute). bd LMS_StreamTest-433.3.2
        let epoch = currentSessionEpoch   // Reset All Settings ends what was queued or waiting
        let pauseBefore = userPauseIntent
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.currentSessionEpoch == epoch else { return }
            // A play's next try, and Pause came just before it.
            if shouldPlay && serverWaitAttempt > 0 && self.userPauseIntent != nil && self.userPauseIntent != pauseBefore {
                os_log(.info, log: self.logger, "[APP-RECOVERY] ⏳ Paused meanwhile - not trying again")
                self.playIdentityWaitUntil = nil
                return
            }

            // Saved copies ride out a dead command channel: a recovery started
            // by a status that was already in flight would re-seed the clock to
            // the old target and send a jump over the copy. The probe moves LMS
            // to the copy once it answers (review of db1f166, finding 5).
            if self.copiesOverDeadCommands {
                os_log(.default, log: self.logger, "[APP-RECOVERY] Skipped (shouldPlay: %{public}s) - the saved copy plays until LMS answers",
                       shouldPlay ? "YES" : "NO")
                return
            }

            // Audible recovery = the user wants audio: stay awake until it
            // actually starts (bd 6lvg, 8tjj).
            if shouldPlay {
                self.beginOutageHold(reason: "audible recovery")
            }

            // One silent recovery at a time, from its request to its unmute. A
            // second one (a reconnect's .networkRestored during an app-open wait)
            // would find the data used up and settle the first one's still-playing
            // muted stream: the bd 34l blip. The first one owns the mute.
            if !shouldPlay && serverWaitAttempt == 0 && self.silentRecoveryOwnsMute {
                os_log(.info, log: self.logger, "🔇 Silent recovery already under way - skipping this one")
                return
            }

            // A user play is under way (being decided, recovering under the
            // outage hold, or resumed in place): landing paused would undo it.
            // A reconnect's .networkRestored waits 0.5s, so a lock-screen play
            // can land in between (device log 2026-10-17: the silent jump ran
            // first and Play had to be pressed twice).
            if !shouldPlay && serverWaitAttempt == 0
                && (self.outageHoldActive || self.remotePlayPending || self.resumeInPlaceCheck != nil) {
                os_log(.info, log: self.logger, "🔇 Silent recovery: a play is under way - skipping")
                self.liftPreMuteForAudibleRecovery()
                return
            }

            // Only jump while the server is actually talking to us on this
            // connection — otherwise LMS can't stream to us and runs through the
            // whole queue (see serverHeardRecently). And only once it is known
            // whose saved position this is (see savedPositionWaitsForServer).
            let heard = self.serverHeardRecently
            // A play that waits only for the server's identity: one wait at
            // a time (Play pressed again joins it), until `identityWaitForPlay`
            // is over. Then it goes ahead: with the position if it may be
            // used here by then, else as a plain play.
            let playWaitsForIdentity = heard && shouldPlay && self.recoveryCommandsReachThisConnectionsServer
            if playWaitsForIdentity, serverWaitAttempt == 0, let until = self.playIdentityWaitUntil, until > Date() {
                os_log(.info, log: self.logger, "[APP-RECOVERY] ⏳ A play already waits for the server's identity - this one joins it")
                return
            }
            let identityWaitRanOut = playWaitsForIdentity && (self.playIdentityWaitUntil.map { Date() >= $0 } ?? false)
            if !identityWaitRanOut && (!heard || self.savedPositionWaitsForServer(shouldPlay: shouldPlay)) {
                // LMS answers HELO within milliseconds, so check often; same 10s cap as before.
                if serverWaitAttempt < Self.serverWaitAttempts || playWaitsForIdentity {
                    if playWaitsForIdentity && self.playIdentityWaitUntil == nil {
                        self.playIdentityWaitUntil = Date().addingTimeInterval(Self.identityWaitForPlay)
                    }
                    let waitUntil = self.playIdentityWaitUntil
                    if serverWaitAttempt == 0 {
                        os_log(.info, log: self.logger, "[APP-RECOVERY] ⏳ %{public}s - waiting (up to %.0fs)",
                               heard ? "Which server this is has not been answered yet" : "Server not heard on this connection yet",
                               Double(Self.serverWaitAttempts) * Self.serverWaitInterval)
                    }
                    let connectionStamp = self.lastConnectedAt
                    let generationAtWait = self.recoveryGeneration
                    let copiesOwnedAtWait = self.offlinePlaybackOwnsRecovery
                    // A wait for the server's identity alone (the server is
                    // heard) goes on without an outage hold too (CarPlay's
                    // app-open resume has none); a pause ends it either way.
                    let holdAtWait = self.outageHoldActive
                    let pauseAtWait = self.userPauseIntent
                    if !shouldPlay {
                        self.silentRecoveryWaiting = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.serverWaitInterval) { [weak self] in
                        guard let self = self, self.currentSessionEpoch == epoch else { return }
                        // Silent, but another recovery ran meanwhile (an audible one: it
                        // lifted the mute and owns playback now). Restoring paused would
                        // undo it.
                        if !shouldPlay && self.recoveryGeneration != generationAtWait {
                            os_log(.info, log: self.logger, "[APP-RECOVERY] ⏳ Dropping silent wait (another recovery ran)")
                            self.silentRecoveryWaiting = false
                            return
                        }
                        // Audible: the hold watchdog retries on a new connection, and
                        // once audio has started (hold ended) there is nothing left to do.
                        // Silent: nothing else will run it (its trigger was consumed) and
                        // the engine is already muted, so keep waiting on the new
                        // connection (simulator log 2026-10-16: dropped here, recovery
                        // never ran, muted until the 20s ceiling).
                        // Copies took over during the wait (bd kpu0): the lifeboat jump
                        // moves LMS. (A wait that is the lifeboat jump's own goes on.)
                        let holdAsNeeded = heard ? self.outageHoldActive == holdAtWait && self.userPauseIntent == pauseAtWait
                                                     && self.playIdentityWaitUntil == waitUntil
                                                 : self.outageHoldActive
                        guard !shouldPlay || (self.lastConnectedAt == connectionStamp && holdAsNeeded
                                              && (copiesOwnedAtWait || !self.offlinePlaybackOwnsRecovery)) else {
                            os_log(.info, log: self.logger, "[APP-RECOVERY] ⏳ Dropping stale wait (connection changed or playback started)")
                            if self.playIdentityWaitUntil == waitUntil { self.playIdentityWaitUntil = nil }
                            return
                        }
                        self.performPlaylistRecovery(shouldPlay: shouldPlay, serverWaitAttempt: serverWaitAttempt + 1,
                                                     landPausedEvenIfPlaying: landPausedEvenIfPlaying, resuming: resuming)
                    }
                    return
                }
                os_log(.error, log: self.logger, "[APP-RECOVERY] ⏳ %{public}s - not sending recovery on this connection",
                       heard ? "Settings name another server than this connection's" : "Server still not heard")
                if shouldPlay {
                    // Retried by the next reconnect (health check drops this one).
                    self.pendingRecoveryTrigger = .networkRestored
                } else {
                    self.settleSilentRecoveryAudio(reason: "server not heard")
                }
                return
            }
            if !shouldPlay {
                self.silentRecoveryWaiting = false
            } else {
                self.playIdentityWaitUntil = nil
            }

            // LMS restarts a known playing client by itself on reconnect, and
            // the wait above can outlast the first check in handlePendingRecovery.
            // A jump on top of a stream the server just started collides (one
            // stream per player); the hold watchdog retries if it fails.
            if shouldPlay && self.serverRestartedStreamRecently {
                os_log(.info, log: self.logger, "[APP-RECOVERY] 🔄 Server started a stream recently - skipping jump")
                self.liftPreMuteForAudibleRecovery()
                return
            }

            // Check if recovery is already in progress
            guard !self.isRecoveryInProgress else {
                os_log(.info, log: self.logger, "🔒 Playlist Recovery: Skipping - recovery already in progress")
                // A rejected SILENT recovery already muted the engine
                // (enableSilentRecoveryMode at the .appOpen trigger), and none of
                // its settle paths will ever run. If the lock holder is AUDIBLE it
                // will never unmute either, so do it now. If the holder is itself
                // a silent recovery (double app-open trigger: .networkRestored +
                // .appOpen — the captured bd 34l blip), leave the mute alone: the
                // holder's own jump→pause dance settles it, and unmuting here
                // would blast its still-playing muted stream.
                if !shouldPlay && self.audioManager.isSilentRecoveryMuted && !self.currentRecoveryIsSilent {
                    os_log(.info, log: self.logger, "🔊 Silent recovery rejected by lock - unmuting (owner is audible)")
                    self.audioManager.disableSilentRecoveryMode()
                }
                return
            }

            // Set recovery in progress
            self.isRecoveryInProgress = true
            self.currentRecoveryIsSilent = !shouldPlay
            if !shouldPlay {
                // A user play from here on stops this recovery's pause re-sends.
                self.silentPauseResendCancelled = false
            }
            self.recoveryGeneration += 1
            self.resumeRecovery = resuming.map { (self.recoveryGeneration, $0) }
            os_log(.error, log: self.logger, "[APP-RECOVERY] 🔒 PLAYLIST RECOVERY STARTED (shouldPlay: %{public}s, gen %d)", shouldPlay ? "YES" : "NO", self.recoveryGeneration)

            guard !shouldPlay else {
                self.silentResumeAwaitingIdentity = nil   // the user's play wins
                self.executePlaylistRecovery(shouldPlay: true)
                return
            }
            // Silent: if LMS is already playing us (it restarts a client that was
            // playing when it dropped it, e.g. a quick relaunch after a kill, or Siri
            // started something), the user is listening: unmute and leave it,
            // rather than jump to an old position and land paused.
            let generation = self.recoveryGeneration
            let statusCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": [self.settings.playerMACAddress, ["status", "-", 1]]
            ]
            // The answer is the server's it was asked on, over the connection
            // it was asked on: nothing of it is used on another.
            let asked = self.beginRecoveryOperation()
            self.sendJSONRPCCommandDirect(statusCommand, timeout: 2.0) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self = self, self.recoveryGeneration == generation, self.isRecoveryInProgress else { return }
                    guard asked.connection == self.streamConnectionEpoch, asked.session == self.currentSessionEpoch,
                          asked.destination == self.settingsTarget?.endpoint,
                          self.recoveryCommandsReachThisConnectionsServer else {
                        self.suspendRecoveryBeforeJump(shouldPlay: false, landPausedEvenIfPlaying: landPausedEvenIfPlaying,
                                                       why: "the connection or the server in Settings changed while its status was asked")
                        return
                    }
                    let mode = (response["result"] as? [String: Any])?["mode"] as? String
                    self.silentPreflightServerState = Self.serverStateFingerprint(response["result"] as? [String: Any])
                    self.silentPreflightStatus = response["result"] as? [String: Any]
                    if mode == "play" && !landPausedEvenIfPlaying {
                        os_log(.info, log: self.logger, "[APP-RECOVERY] 🔄 Server is already playing us - not restoring paused")
                        self.isRecoveryInProgress = false
                        self.silentRecoveryPauseGeneration = nil
                        self.audioManager.disableSilentRecoveryMode()
                        return
                    }
                    self.executePlaylistRecovery(shouldPlay: false, landPausedEvenIfPlaying: landPausedEvenIfPlaying)
                }
            }
        }
    }

    /// An audible recovery must not play silently. If a silent recovery's
    /// mute is still engaged, this recovery superseded it (generation bump)
    /// and its settle paths are all dead — fully unmute here. Otherwise
    /// just lift the app-open pre-mute (bd 34l).
    private func liftPreMuteForAudibleRecovery() {
        // A forgotten-player restart over downloaded copies stays muted until
        // our correction jump lands (device test 2026-10-18: lifting it on
        // "server already restarted" played the wrong song for 1.6s).
        guard !lifeboatRestartMuted else { return }
        if audioManager.isSilentRecoveryMuted {
            audioManager.disableSilentRecoveryMode()
        } else {
            audioManager.cancelPreMute(reason: "audible recovery")
        }
    }

    private func executePlaylistRecovery(shouldPlay: Bool, landPausedEvenIfPlaying: Bool = false) {
        os_log(.error, log: logger, "[APP-RECOVERY] 🎯 EXECUTING PLAYLIST RECOVERY (shouldPlay: %{public}s)", shouldPlay ? "YES" : "NO")

        // Capture this recovery's identity: closures below no-op if a newer
        // recovery has started by the time they fire.
        let generation = recoveryGeneration

        // CRITICAL FIX: Add timeout to prevent permanent recovery lock if JSONRPC callback fails
        // This prevents CarPlay "Resume Playback" from hanging on subsequent attempts
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            guard let self = self else { return }
            // Only clear OUR recovery. Without the generation check: recovery A
            // completes at t=3s, recovery B starts at t=8s (silent mute armed),
            // A's timer fires at t=10s → clears B's lock and unmutes B's
            // mid-establishment stream → audible burst.
            guard self.recoveryGeneration == generation else { return }
            if self.isRecoveryInProgress {
                os_log(.error, log: self.logger, "⚠️ RECOVERY TIMEOUT - Clearing lock after 10s (callback likely failed)")
                self.isRecoveryInProgress = false
                // Don't leave audio muted if the jump callback never fires — handlePendingRecovery(.appOpen)
                // sets the mute flags before this function runs, and only the success callback unmutes.
                // settle (not a bare disable): the server may have started the stream even though
                // the callback was lost, so a still-flowing muted stream needs the local pause +
                // server-pause retry before gain is restored (bd 34l). No-op when mute isn't armed.
                self.awaitingSilentRecoveryUnmute = false
                if self.silentRecoveryPauseGeneration == generation {
                    self.silentRecoveryFailed(reason: "recovery timeout")   // the jump may have landed
                } else {
                    self.settleSilentRecoveryAudio(reason: "recovery timeout")
                }
            }
        }

        // Check if we have recovery data (no time limit - like other music players).
        // Read as one unit: index, position and timestamp of ONE save for THIS
        // server (the store exposes no other server's), and what happens to it
        // after the jump is for the same unit (`operation`).
        dropRecoveryTargetsOfAnotherServer()
        let operation = beginRecoveryOperation()
        let unit = RecoveryStore.shared.resumeUnit()
        let hasTimestamp = unit.hasTimestamp
        let savedIndex = unit.index
        let savedPosition = unit.position
        let isAudibleRetry = shouldPlay && outageHoldActive && audibleRecoveryTarget != nil

        // Position saved but no index (before 1.8.1 build 4 a successful jump
        // deleted it, and later saves write only position + timestamp; a
        // phone updated from then can still be in this state). A plain play/pause would lose the position: on a
        // stopped player play starts the track at 0:00, and on a player LMS
        // thinks is playing it does nothing (Commands.pm playcontrolCommand).
        // Ask LMS which track it's on and jump there (bd 27ye).
        if Self.needsServerRecoveryIndex(hasTimestamp: hasTimestamp, hasIndex: savedIndex != nil,
                                         position: savedPosition, isAudibleRetry: isAudibleRetry) {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔍 Recovery index missing - asking server for the current track")
            let statusCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": [settings.playerMACAddress, ["status", "-", 1]]
            ]
            sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self = self, self.recoveryGeneration == generation, self.isRecoveryInProgress else { return }
                    // The app is on another server than the position was read
                    // for: its index says nothing about that position.
                    guard self.isCurrent(operation) else {
                        self.continuePlaylistRecovery(saved: nil, shouldPlay: shouldPlay, isAudibleRetry: false,
                                                      generation: generation, operation: self.beginRecoveryOperation(),
                                                      landPausedEvenIfPlaying: landPausedEvenIfPlaying)
                        return
                    }
                    // Asked on this connection of this server, and still on it.
                    guard operation.connection == self.streamConnectionEpoch, self.jumpMayGoOut(for: operation) else {
                        self.suspendRecoveryBeforeJump(shouldPlay: shouldPlay, landPausedEvenIfPlaying: landPausedEvenIfPlaying,
                                                       why: "the connection or the server in Settings changed while its track was asked")
                        return
                    }
                    let index = Self.serverRecoveryIndex(fromStatus: response["result"] as? [String: Any])
                    if let index = index {
                        self.setRecoveryIndexFromServer(index)
                    } else {
                        os_log(.error, log: self.logger, "[APP-RECOVERY] 🔍 No server index (status failed or empty playlist)")
                    }
                    self.continuePlaylistRecovery(
                        saved: index.map { RecoveryTarget(index: $0, position: savedPosition) },
                        shouldPlay: shouldPlay, isAudibleRetry: isAudibleRetry, generation: generation, operation: operation,
                        landPausedEvenIfPlaying: landPausedEvenIfPlaying)
                }
            }
            return
        }

        let saved = Self.savedRecoveryTarget(hasTimestamp: hasTimestamp, index: savedIndex, position: savedPosition)
        continuePlaylistRecovery(saved: saved, shouldPlay: shouldPlay, isAudibleRetry: isAudibleRetry, generation: generation,
                                 operation: operation, landPausedEvenIfPlaying: landPausedEvenIfPlaying)
    }

    /// A recovery must wait before it reads the saved position: a connection
    /// is up, but it is not known yet whose it is. Either Settings name
    /// another server than this socket's (the connection is about to be
    /// replaced, and commands would go to the other one), or the web port
    /// has not answered on this connection yet and was asked less than
    /// `identityAnswerWait` ago. Only with a saved position that has an
    /// owner: nothing else could be told apart by waiting. Bounded by the
    /// caller's wait for the server.
    ///
    /// The ordinary single-server path: the answer arrives within
    /// milliseconds of the first frame, a 401 at once (then nothing is
    /// awaited), and a web port that does not answer costs at most
    /// `identityAnswerWait` before the position is used as it always was.
    private func savedPositionWaitsForServer(shouldPlay: Bool) -> Bool {
        guard connectionManager.connectionState.isConnected else { return false }
        let store = RecoveryStore.shared
        let unit = store.resumeUnit()
        if unit.hasTimestamp {
            // Being closed, not spoken on yet, or not the server Settings
            // name: the position is not this connection's to use.
            if !recoveryCommandsReachThisConnectionsServer { return true }
            guard unit.owner != nil else { return false }
            if case .failed = serverVerification { askServerIdentityAgainIfDue() }
            return awaitingIdentityAnswer
        }
        // Nothing that may be used here, but a position that may be this
        // server's (review finding 1): ask which LMS this is again, and
        // wait for that answer as for the first.
        guard recoveryCommandsReachThisConnectionsServer, store.hasUndecidedPosition else { return false }
        if shouldPlay {
            // A play the user asked for: a plain play would start the track
            // from its beginning and the position would be gone. It waits
            // for the server to say which LMS it is, asked every second, as
            // long as a recovery waits for a server (review round 2, B1).
            askServerIdentityAgainIfDue(after: 1)
            return true
        }
        askServerIdentityAgainIfDue(after: Self.undecidedReprobeInterval)
        return awaitingIdentityAnswer
    }

    /// Ask LMS for the track index only when there's a position to resume
    /// but no index, and no kept outage target (build 9) to use instead.
    static func needsServerRecoveryIndex(hasTimestamp: Bool, hasIndex: Bool, position: Double, isAudibleRetry: Bool) -> Bool {
        hasTimestamp && !hasIndex && position > 0 && !isAudibleRetry
    }

    /// LMS's current track index from a status result, or nil when the query
    /// failed or the playlist is empty.
    static func serverRecoveryIndex(fromStatus result: [String: Any]?) -> Int? {
        guard let result = result else { return nil }
        let tracks = (result["playlist_tracks"] as? Int) ?? Int(result["playlist_tracks"] as? String ?? "") ?? 0
        guard tracks > 0 else { return nil }
        return playlistIndex(fromStatus: result)
    }

    /// The rest of executePlaylistRecovery, once the saved target is known.
    private func continuePlaylistRecovery(saved: RecoveryTarget?, shouldPlay: Bool, isAudibleRetry: Bool, generation: Int,
                                          operation: RecoveryOperation, landPausedEvenIfPlaying: Bool = false) {
        dropRecoveryTargetsOfAnotherServer()
        let isAudibleRetry = isAudibleRetry && audibleRecoveryTarget != nil
        guard let target = Self.resolveRecoveryTarget(saved: saved, kept: audibleRecoveryTarget, isAudibleRetry: isAudibleRetry) else {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔄 No recovery data - using simple %{public}s command", shouldPlay ? "play" : "pause")
            // A resume that waits for the server's identity sends it no pause of its own meanwhile.
            let waits = keepSilentResumeIfAPositionIsUndecided(shouldPlay: shouldPlay, landPausedEvenIfPlaying: landPausedEvenIfPlaying)
            // (Only when nothing arrived on this connection that could be playing.)
            finishRecoveryWithoutJump(shouldPlay: shouldPlay, pauseOnServer: !waits || serverStartedStreamSinceConnect)
            return
        }
        if isAudibleRetry {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔁 Retrying this outage's jump target: track %d at %.2f", target.index, target.position)
        }

        let savedIndex = target.index
        let savedPosition = target.position

        guard savedPosition > 0 else {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔄 No saved position - using simple %{public}s command", shouldPlay ? "play" : "pause")
            finishRecoveryWithoutJump(shouldPlay: shouldPlay)
            return
        }

        // Immediately before the jump: still this server's position, and
        // commands still reach the server it was read for (review finding 2).
        // A recovery that a pending resume started: only while that intent
        // stands, for the save it was for (review round 3, B3).
        if let resume = resumeRecovery, resume.generation == generation {
            let pending = silentResumeAwaitingIdentity
            guard let pending = pending, pending.intent == resume.intent, pendingResumeStands(pending),
                  pending.revision == operation.revision, silentPreflightServerState == pending.serverState else {
                os_log(.default, log: logger, "[APP-RECOVERY] 🏷️ The resume that waited for the server's identity was ended before its jump - nothing is restored")
                if pending?.intent == resume.intent { silentResumeAwaitingIdentity = nil }
                isRecoveryInProgress = false
                settleSilentRecoveryAudio(reason: "pending resume ended", pauseOnServer: false)
                return
            }
        }
        // And the position read is still the one this server's set holds,
        // usable here now (an outage's kept target is its own).
        let unit = RecoveryStore.shared.resumeUnit()
        guard isAudibleRetry || (unit.hasTimestamp && unit.revision == operation.revision), jumpMayGoOut(for: operation) else {
            suspendRecoveryBeforeJump(shouldPlay: shouldPlay, landPausedEvenIfPlaying: landPausedEvenIfPlaying,
                                      why: "the position, or the server it was read for, is not the one to use now")
            return
        }
        recoverySuspensions = 0
        silentResumeAwaitingIdentity = nil
        pausedPlace = nil  // LMS's next strm is this jump's

        let status = shouldPlay ? nil : silentPreflightStatus
        let isLive = isLiveRadio(at: savedIndex, status: status)
        if isLive && status != nil {
            leaveLiveRadioStopped(index: savedIndex, generation: generation, operation: operation)
            return
        }

        if shouldPlay && outageHoldActive {
            audibleRecoveryTarget = target
        }

        os_log(.error, log: logger, "[APP-RECOVERY] 🎯 Performing playlist recovery: jump to track %d at %.2f seconds (shouldPlay: %{public}s)",
               savedIndex, savedPosition, shouldPlay ? "YES" : "NO")

        // SILENT RECOVERY: Set mute flag BEFORE playlist jump for app foreground recovery
        if !shouldPlay {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔇 ENABLING SILENT RECOVERY MODE BEFORE PLAYLIST JUMP")
            audioManager.enableSilentRecoveryMode()
            os_log(.error, log: logger, "[APP-RECOVERY] ✅ Silent recovery mode enabled - next stream will be muted")
        } else {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔊 Normal recovery mode - no muting needed")
            liftPreMuteForAudibleRecovery()
        }

        // We chose the resume position, so display it immediately and hold it while
        // the server's play point is poisoned (see suppressServerTimePollsUntil).
        // Seed BEFORE the jump so no poll race can paint the spike first.
        simpleTimeTracker.updateFromServer(time: isLive ? 0 : savedPosition, playing: shouldPlay)
        suppressServerTimePollsUntil = Date().addingTimeInterval(3.0)
        holdTimeUntilRecoveryJump = false
        clockIsThisServers()   // if the position turns out to be another server's, so does the clock
        os_log(.info, log: logger, "⏱️ Seeded time tracker at %.2f, suppressing server-time polls for 3s", savedPosition)

        // Arm the pause before the jump: the stream can start before its reply arrives.
        if !shouldPlay {
            silentRecoveryPauseGeneration = generation
            silentRecoveryJumpSentAt = Date()
            silentRecoveryJump = (target, Self.playlistIndex(fromStatus: status) == savedIndex ? Self.currentTrackID(fromStatus: status) : nil,
                                  operation)
        }

        // CRITICAL: Always use noplay=0 (play) because noplay=1 doesn't work on STOPPED clients
        // After 300s server forget, new client is STOPPED, and noplay=1 only calls resetSongqueue()
        // which doesn't actually seek to the position. So we always play, then pause if needed.

        // The jump our offline copies asked for: its strm may hand back (bd 5syr).
        var armedHandback: CopyPlaybackDecision.ExpectedHandback?
        if shouldPlay, let candidate = handbackCandidate, candidate.index == savedIndex,
           Date().timeIntervalSince(candidate.at) < 15 {
            armedHandback = CopyPlaybackDecision.ExpectedHandback(index: savedIndex, id: candidate.id, offset: savedPosition)
            expectHandback(armedHandback!, for: Self.handbackWindow)
        }
        handbackCandidate = nil

        let playlistJumpCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, jumpCommand(to: target, isLive: isLive)]
        ]
        
        let jumpSentAt = Date().timeIntervalSince1970
        sendJSONRPCCommandDirect(playlistJumpCommand) { [weak self] response in
            // URLSession invokes this on a background thread — hop to main, where
            // all recovery state lives.
            DispatchQueue.main.async {
                guard let self = self else { return }

                // A stale completion (our 10s timeout already released the lock and a
                // newer recovery took over) must not clear the newer recovery's lock,
                // run the pause dance against its stream, or delete its recovery data.
                guard self.recoveryGeneration == generation else {
                    os_log(.error, log: self.logger, "🔒 Ignoring stale playlist-jump completion (gen %d, current %d)", generation, self.recoveryGeneration)
                    return
                }

                // sendJSONRPCCommandDirect reports a network failure / timeout as
                // an empty response. Don't treat that as success: keep the saved
                // position and try again (bd 6lvg — the old code deleted it, so a
                // jump lost to an outage left nothing to recover to).
                guard response["result"] != nil else {
                    os_log(.error, log: self.logger, "[APP-RECOVERY] ❌ Playlist jump failed (no server response) - keeping recovery data")
                    self.isRecoveryInProgress = false
                    if shouldPlay {
                        // The request may still reach LMS (a dead link retransmits
                        // it once it is back): its strm must hand back, not restart
                        // the copy the retry has meanwhile handed back.
                        if let armed = armedHandback { self.expectHandback(armed, for: Self.lateJumpWindow) }
                        self.retryAudibleRecovery(reason: "jump failed")
                    } else {
                        self.silentRecoveryFailed(reason: "jump failed")   // it may have landed all the same
                    }
                    return
                }

                os_log(.info, log: self.logger, "🎯 Playlist jump recovery completed")

                // Silent recovery pauses as soon as its muted stream plays
                // (handleDecoderDidStartPlayback, push streams). Other streams don't
                // report it, so also watch the player state.
                if !shouldPlay {
                    os_log(.info, log: self.logger, "⏸️ App foreground recovery: pausing once the silent stream plays")
                    self.pauseSilentRecoveryWhenPlaying(generation: generation, checksLeft: Self.silentStreamChecks)
                }

                // Clear recovery flag after completion
                self.isRecoveryInProgress = false
                os_log(.info, log: self.logger, "🔒 Recovery state cleared - other recovery methods can now proceed")

                // Used: clear the position and its timestamp (the app-open gates look
                // at the timestamp, so nothing jumps here again). Keep the index: it
                // is where LMS now is, the boundary bump and the 3s poll keep it
                // current, and the offline paths (saved copies, offline buttons)
                // read only the index. Deleting it left a car with copies and no
                // way to find them when the next Play hit a weak link (2026-11-17).
                // (A boundary bump since the jump was sent wins: it is newer.)
                // Not if the app is on another server than the position was
                // read for (its identity arrived after the jump went out, or
                // the server changed): the jump cannot be unsent, but that
                // server's position stays its own, and nothing of it is
                // written into this server's.
                switch RecoveryStore.shared.jumpLanded(at: savedIndex, sentAt: jumpSentAt, generation: operation.ownership,
                                                       revision: operation.revision) {
                case .used:
                    break
                case .serverChanged:
                    os_log(.error, log: self.logger, "[APP-RECOVERY] 🏷️ The jump went to a server that turned out not to be the one the position was saved for - its position is kept for that server")
                case .savedSince:
                    os_log(.default, log: self.logger, "[APP-RECOVERY] 💾 A position was saved after this jump read its own - that one is kept")
                }
            }
        }
    }

    // MARK: - A saved position that waits for the server's identity (review finding 1)

    /// A recovery found nothing it may use here. If a saved position may be
    /// this server's (nothing says whose address this is), a silent recovery
    /// is kept pending: the identity is asked again, and the position is
    /// restored when the server says it is its own. An audible one is the
    /// user's play: it goes ahead as it is, and nothing is kept.
    @discardableResult
    private func keepSilentResumeIfAPositionIsUndecided(shouldPlay: Bool, landPausedEvenIfPlaying: Bool) -> Bool {
        guard !shouldPlay else {
            silentResumeAwaitingIdentity = nil
            return false
        }
        guard RecoveryStore.shared.hasUndecidedPosition else { return false }
        let before = silentResumeAwaitingIdentity.flatMap { $0.connection == streamConnectionEpoch ? $0 : nil }
        silentResumeAwaitingIdentity = PendingSilentResume(
            session: currentSessionEpoch, connection: streamConnectionEpoch, destination: settingsTarget?.endpoint,
            landPausedEvenIfPlaying: landPausedEvenIfPlaying, serverState: before?.serverState ?? silentPreflightServerState,
            since: before?.since ?? Date(), asks: before?.asks ?? 0, intent: before?.intent ?? silentResumeIntents + 1)
        silentResumeIntents = max(silentResumeIntents, silentResumeAwaitingIdentity?.intent ?? 0)
        os_log(.default, log: logger, "[APP-RECOVERY] 🏷️ A saved position may be this server's, which has not said which LMS it is - no blind jump; it is restored when it says")
        if before == nil { askIdentityForUndecidedPositionLater() }
        return true
    }

    /// Asks the server's identity again while a silent resume waits for it:
    /// after `undecidedReprobeInterval`, then twice as long each time.
    private func askIdentityForUndecidedPositionLater() {
        guard var pending = silentResumeAwaitingIdentity else { return }
        let delay = min(Self.identityReprobeInterval, Self.undecidedReprobeInterval * pow(2, Double(min(pending.asks, 8))))
        pending.asks += 1
        silentResumeAwaitingIdentity = pending
        let asks = pending.asks
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, let now = self.silentResumeAwaitingIdentity, now.asks == asks,
                  now.session == self.currentSessionEpoch else { return }
            self.resumeSilentlyIfTheServerIsKnownNow()
            guard self.silentResumeAwaitingIdentity != nil else { return }
            self.askServerIdentityAgainIfDue(after: 0)
            self.askIdentityForUndecidedPositionLater()
        }
    }

    /// The server's identity was learned (or anything else changed whose
    /// position is used here): a silent resume that waited for it runs now,
    /// unless playback is under way by then.
    private func resumeSilentlyIfTheServerIsKnownNow() {
        guard var pending = silentResumeAwaitingIdentity else { return }
        guard pendingResumeStands(pending) else {
            os_log(.default, log: logger, "[APP-RECOVERY] 🏷️ The resume that waited for the server's identity is over (server, connection, setting or time) - the position stays saved")
            silentResumeAwaitingIdentity = nil
            return
        }
        guard pending.revision == nil else { return }   // its recheck or its recovery is under way
        let store = RecoveryStore.shared
        let unit = store.resumeUnit()
        guard unit.hasTimestamp else {
            if !store.hasUndecidedPosition {
                // It was another server's after all.
                silentResumeAwaitingIdentity = nil
            }
            return
        }
        guard recoveryCommandsReachThisConnectionsServer, !isRecoveryInProgress else { return }   // asked again later
        guard playbackIsNotUnderWay else {
            os_log(.default, log: logger, "[APP-RECOVERY] 🏷️ The saved position is this server's, but playback is under way - left alone")
            silentResumeAwaitingIdentity = nil
            return
        }
        // The intent stays, and can be ended, until its jump is sent. The
        // player on the server must be as it was when the resume was put
        // off: nobody else has played, moved or changed its queue meanwhile.
        pending.revision = unit.revision
        silentResumeAwaitingIdentity = pending
        let operation = beginRecoveryOperation()
        let status: [String: Any] = ["id": 1, "method": "slim.request", "params": [settings.playerMACAddress, ["status", "-", 1]]]
        sendJSONRPCCommandDirect(status, timeout: 2.0) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, self.silentResumeAwaitingIdentity?.intent == pending.intent else { return }   // ended meanwhile
                let result = response["result"] as? [String: Any]
                guard self.pendingResumeStands(pending), self.stillOnItsConnection(operation),
                      !self.isRecoveryInProgress, self.playbackIsNotUnderWay,
                      RecoveryStore.shared.resumeUnit().revision == pending.revision,
                      let now = Self.serverStateFingerprint(result), result?["mode"] as? String != "play",
                      pending.serverState == now else {
                    os_log(.default, log: self.logger, "[APP-RECOVERY] 🏷️ The saved position is this server's, but the player, the save or the setting changed meanwhile - left alone")
                    self.silentResumeAwaitingIdentity = nil
                    return
                }
                os_log(.default, log: self.logger, "[APP-RECOVERY] 🏷️ The server said which LMS it is: the saved position is its own - restoring it now")
                self.performPlaylistRecovery(shouldPlay: false, landPausedEvenIfPlaying: pending.landPausedEvenIfPlaying,
                                             resuming: pending.intent)
            }
        }
    }

    /// The pending resume is still the one wanted: nothing ended it, and it
    /// is on the session, connection and address it was made for, within
    /// its time, with the setting on.
    private func pendingResumeStands(_ pending: PendingSilentResume) -> Bool {
        silentResumeAwaitingIdentity?.intent == pending.intent
            && pending.session == currentSessionEpoch && pending.connection == streamConnectionEpoch
            && pending.destination == settingsTarget?.endpoint
            && Date().timeIntervalSince(pending.since) < Self.pendingResumeLifetime
            && settings.enableAppOpenRecovery && !offlinePlaybackOwnsRecovery
    }

    /// Nothing plays, is about to, or is being got back.
    private var playbackIsNotUnderWay: Bool {
        let state = audioManager.getPlayerState()
        return state != "Playing" && state != "Buffering" && !outageHoldActive && !remotePlayPending
            && !(serverStartedStreamSinceConnect && serverStartedStreamRecently)
    }

    // MARK: - Unified Recovery Handler (LMS_StreamTest-6lb)

    /// Handle pending recovery based on trigger type - called from slimProtoDidConnect()
    func handlePendingRecovery() {
        let epoch = currentSessionEpoch   // the delayed starts below are dropped after Reset All Settings
        dropRecoveryTargetsOfAnotherServer()
        let trigger = pendingRecoveryTrigger
        pendingRecoveryTrigger = .none  // Reset immediately to prevent double-execution

        // Offline playback (copies or offline buttons): the lifeboat jump moves LMS
        // to us. A second recovery from saved data would fight it (review H3).
        if offlinePlaybackOwnsRecovery, trigger == .appOpen || trigger == .lockScreen {
            os_log(.info, log: logger, "🛟 %{public}s recovery: offline playback owns it - moving LMS to us instead",
                   String(describing: trigger))
            audioManager.cancelPreMute(reason: "offline playback owns recovery")
            if linkUsable { jumpLMSToLifeboatPosition() }
            return
        }

        // LMS stays stopped until Play; `sessionEstablished` sees to it on this connection.
        if pausedPlace != nil { return }

        switch trigger {
        case .appOpen:
            // App open recovery: muted + paused (unique silent recovery feature)
            guard settings.enableAppOpenRecovery else {
                os_log(.info, log: logger, "🔇 App open recovery: disabled in settings - skipping")
                return
            }
            // Left by builds that gated recovery on background time; nothing reads it now.
            RecoveryStore.shared.remove(.backgroundedAt)

            // Double-trigger suppression (bd 34l, captured in device log): the
            // background reconnect timer can race the foreground wake and fire a
            // .networkRestored recovery first. It performs the same silent
            // jump→pause for a paused session — running a second recovery here
            // consumed no data (the first ate it), bumped the generation (killing
            // the first one's pause dance), and bare-unmuted its playing stream.
            // LMS restarted a stream for us on reconnect (it was playing when we
            // were dropped, e.g. a quick relaunch after a kill): leave it playing.
            // (Recently: on a long-lived connection the original stream started on it too.)
            if serverStartedStreamSinceConnect && serverStartedStreamRecently {
                os_log(.info, log: logger, "🔇 App open recovery: server already restarted the stream - skipping")
                audioManager.cancelPreMute(reason: "server restarted stream")
                return
            }

            // An outage hold is already getting playback back (audibly); landing
            // paused on top of it would undo that.
            guard !outageHoldActive else {
                os_log(.info, log: logger, "🔇 App open recovery: outage hold active - it owns playback, skipping")
                audioManager.cancelPreMute(reason: "outage hold active")
                return
            }

            // silentRecoveryOwnsMute also covers a silent recovery that's waiting for
            // the server or for its pause: enableSilentRecoveryMode below would flush
            // that one's muted stream.
            guard !isRecoveryInProgress, !silentRecoveryOwnsMute else {
                os_log(.info, log: logger, "🔇 App open recovery: another recovery already in flight - skipping duplicate")
                return
            }

            // Nothing to recover when audio is actively playing (bd 261, captured
            // device log): opening the phone app during a live CarPlay session
            // cold-launches ContentView, whose recovery gate checks duration/data
            // but not player state — the jump then stops live playback for ~1s
            // and rewinds to a stale saved position. The warm-resume path already
            // skips on Playing; enforce it here so every entry path inherits it.
            if audioManager.getPlayerState() == "Playing" {
                os_log(.info, log: logger, "🔊 App open recovery: already playing - skipping (nothing to recover)")
                audioManager.cancelPreMute(reason: "already playing")
                return
            }

            #if os(iOS)
            // CarPlay returns to the car expecting playback to RESUME, not land paused.
            // The muted "jump → pause" dance fights CarPlay's own autoplay and (when its
            // fixed-timer mute races the async stream) leaks an audible blip. When CarPlay
            // is the active output we still need the playlist jump — the server has forgotten
            // our position after the 300s forget window, so a bare play won't resume — but
            // with shouldPlay=true: jump and play at the saved position, no mute, no pause.
            let carPlayConnected = AVAudioSession.sharedInstance().currentOutputs.contains(.carAudio)
            if carPlayConnected {
                os_log(.info, log: logger, "🚗 App open recovery: CarPlay connected - resuming (jump + play, no mute/pause)")
                recoveryStartsBy = Date().addingTimeInterval(1)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self = self, self.currentSessionEpoch == epoch else { return }
                    self.performPlaylistRecovery(shouldPlay: true)
                }
                return
            }
            #endif

            os_log(.info, log: logger, "🔇 App open recovery: muted + paused")
            audioManager.enableSilentRecoveryMode()  // Mute before server sends audio

            // No settle delay: performPlaylistRecovery waits until the server has
            // talked on this connection (serverHeardRecently), which is what matters.
            performPlaylistRecovery(shouldPlay: false)

        case .lockScreen:
            // Lock screen recovery: not muted + playing
            os_log(.info, log: logger, "🔊 Lock screen recovery: playing")

            recoveryStartsBy = Date().addingTimeInterval(1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.currentSessionEpoch == epoch else { return }
                // A pause meanwhile ended the hold: don't start playing anyway.
                guard self.outageHoldActive else {
                    os_log(.info, log: self.logger, "🔊 Lock screen recovery: paused meanwhile - not playing")
                    return
                }
                self.performPlaylistRecovery(shouldPlay: true)
            }

        case .networkRestored:
            // Network restored: resume previous state
            os_log(.info, log: logger, "🔄 Network restored recovery: wasPlaying=%{public}s", wasPlayingBeforeDisconnect ? "YES" : "NO")

            // Only recover if we were playing or paused before disconnect.
            // Paused sessions additionally honor enableAppOpenRecovery: before
            // the Paused-state fix (433.1.4) a paused push stream misreported
            // "Stopped", so the paused arm here never fired — restoring a
            // paused session is app-open recovery in the user's mental model,
            // and must respect the toggle. Playing sessions always recover
            // (mid-playback continuity, not app-open recovery).
            guard wasPlayingBeforeDisconnect || (wasPausedBeforeDisconnect && settings.enableAppOpenRecovery) else {
                os_log(.info, log: logger, "🔄 Network restored: no recovery needed (playing=%{public}s, paused=%{public}s, appOpenRecovery=%{public}s)",
                       wasPlayingBeforeDisconnect ? "YES" : "NO",
                       wasPausedBeforeDisconnect ? "YES" : "NO",
                       settings.enableAppOpenRecovery ? "ON" : "OFF")
                return
            }

            let shouldPlay = wasPlayingBeforeDisconnect

            recoveryStartsBy = Date().addingTimeInterval(1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.currentSessionEpoch == epoch else { return }
                guard self.pausedPlace == nil else { return }
                // LMS restarts a known playing client itself right after HELO.
                // Jumping on top of that collides; let the server's restart run
                // and the outage-hold watchdog retry if it doesn't produce audio.
                if shouldPlay && self.serverStartedStreamSinceConnect {
                    os_log(.info, log: self.logger, "🔄 Network restored: server already restarted the stream - skipping jump")
                    self.liftPreMuteForAudibleRecovery()
                    if self.client.lastHeloWasReconnect { self.correctForgottenRestart() }
                    return
                }
                if self.client.lastHeloWasReconnect && !self.serverStartedStreamSinceConnect {
                    self.continueAfterReconnectHelo(shouldPlay: shouldPlay)
                    return
                }
                guard shouldPlay else {
                    self.performPlaylistRecovery(shouldPlay: false)
                    return
                }
                self.unlessPausedOnServer {
                    self.performPlaylistRecovery(shouldPlay: true)
                }
            }

        case .none:
            // A reconnect that came from the network monitor rather than the
            // connection manager sets no trigger, but an outage hold means
            // playback was interrupted: check it like a network-restored one.
            if client.lastHeloWasReconnect && outageHoldActive {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self = self else { return }
                    if self.serverStartedStreamSinceConnect {
                        self.correctForgottenRestart()
                        return
                    }
                    guard self.outageHoldActive else { return }
                    self.continueAfterReconnectHelo(shouldPlay: true)
                }
                return
            }
            // No recovery needed - normal connect (e.g., initial app launch)
            os_log(.info, log: logger, "📡 Normal connect - no recovery needed")
        }
    }
}

// MARK: - SlimProtoClientDelegate
extension SlimProtoCoordinator: SlimProtoClientDelegate {
    
    func slimProtoShouldHeloReconnect() -> Bool {
        // In a sync group LMS doesn't restart a reconnecting member (restoreSync),
        // so our buffer would play on out of sync with the others: keep the fresh HELO.
        let reconnect = settings.loadSyncGroupID() == nil && Self.heloShouldReconnect(
            enabled: settings.seamlessReconnect,
            // The socket this HELO goes out on, not Settings (bd 92bz.3 part 4).
            sameServerAsSession: sessionServer != nil && sessionServer == socketSessionServer,
            // Offline playback: we still hold the session even when stopped
            // (copies ran out) or with an app-open trigger (review H3).
            trigger: offlinePlaybackOwnsRecovery ? .none : pendingRecoveryTrigger,
            playerState: audioManager.getPlayerState(),
            stalled: audioManager.isPushStreamStalled(),
            outageHold: outageHoldActive || offlinePlaybackOwnsRecovery)
        if lifeboatUsed {
            // Their track events describe what we played offline, not what LMS has.
            client.discardHeldEvents()
        }
        reconnectTargetFromLifeboat = lifeboatUsed
        reconnectedPausedOffline = lifeboatPausedLocally
        dropRecoveryTargetsOfAnotherServer()
        reconnectTarget = (reconnect && (outageHoldActive || lifeboatUsed)) ? Self.savedRecoveryTarget(
            hasTimestamp: true,
            index: RecoveryStore.shared.index().value,
            position: getCurrentTimeForSaving()) : nil
        reconnectTargetIsLive = reconnectTarget.map { isLiveRadio(at: $0.index, status: nil) } ?? false
        reconnectTargetTrack = reconnectTarget.flatMap { lifeboat.track(at: $0.index) }.map { ($0.id, $0.duration) }
        os_log(.info, log: logger, "🤝 HELO: %{public}s (trigger %{public}s, player %{public}s, hold %{public}s)",
               reconnect ? "reconnect - LMS keeps the session" : "fresh",
               String(describing: pendingRecoveryTrigger), audioManager.getPlayerState(),
               outageHoldActive ? "ON" : "OFF")
        return reconnect
    }

    func slimProtoDidConnect() {
        os_log(.info, log: logger, "✅ Connection established")
        lastConnectedAt = Date()
        streamConnectionEpoch += 1
        connectionTearingDown = false
        serverVerification = .none   // until the server speaks on it (sessionEstablished)
        audibleRecoveryRetries = 0  // retry budget is per connection (bd 6lvg)
        connectionManager.didConnect()
        syncControllerReset(reason: "slimProtoDidConnect")

        // Don't start any status timers here
        // Heartbeat only starts during playback

        setupNowPlayingManagerIntegration()

        // Apply tvOS volume policy if user opted in (fixOutputAt100Percent).
        // Disables LMS software volume attenuation and forces volume to 100%.
        applyFixedOutputPolicyIfNeeded()

        // Radio: make LMS proxy internet streams for our player (GH #97).
        applyProxiedStreamingPolicy()

        let reconnectHelo = client.lastHeloWasReconnect
        // The session (whose reconnect HELO, whose saved copies, whose saved
        // position) is handed to this connection when the server speaks on
        // it: `sessionEstablished`. A socket that only connects takes nothing.
        queueTimestampSeen = false  // this connection's first status reply plans the copies
        serverPrioritizeNative = nil  // another server, or the setting changed meanwhile
        prioritizeNativeOneShot = nil
        serverReplayGainMode = nil
        startQueueWatch()
        identityProbeEndedAt = nil

        // UNIFIED RECOVERY: Handle based on trigger type (LMS_StreamTest-6lb)
        // This replaces separate recovery calls in ContentView and sendLockScreenCommand
        handlePendingRecovery()

        if lifeboatUsed || lifeboatPausedLocally {
            // Offline we played copies or used the buttons: LMS has to come to us,
            // whatever recovery trigger this connect has (a pause offline ends the hold).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, self.lifeboatUsed || self.lifeboatPausedLocally, self.serverHeardRecently else { return }
                self.clearHeldTrackEnd()
                self.jumpLMSToLifeboatPosition()
            }
        }

        if reconnectHelo && decodeEndHeld {
            resolveHeldTrackEnd()
        } else if !reconnectHelo {
            clearHeldTrackEnd()  // LMS restarts the stream or we recover: the held end means nothing now
        }

        // Notify observers (CarPlay uses this for event-driven data loading)
        NotificationCenter.default.post(name: .slimProtoDidConnect, object: nil)
    }

    /// The server sent its first frame on the current connection: the
    /// session is this connection's from here (bd 92bz.20). Until then a
    /// socket that connected to another address than the session's (a
    /// failover whose backup address is answered by a tunnel or proxy with
    /// no LMS behind it) changes nothing: the reconnect HELO decision, the
    /// saved copies and the saved position stay the session's. Main thread.
    private func sessionEstablished() {
        sessionEstablishedOnEpoch = streamConnectionEpoch
        recoverySession.connectionEstablished(to: client.socketServer?.endpoint)
        sessionServer = socketSessionServer
        copiesSession = client.socketServer
        failoverPending = nil      // a server is reached: Settings are what they say again
        // No token (Settings name another server than this socket's): the
        // probe asks nothing, so it counts as ended and may be asked again.
        if serverConnectionToken == nil {
            identityProbeEndedAt = Date()
            serverVerification = .failed(answered: nil)
            identityAskedAt = nil
        } else {
            identityProbeEndedAt = nil
            serverVerification = .pending(answered: nil)
            identityAskedAt = Date()
        }
        changedAddressListing = nil
        followSavedCopiesServer()  // the saved copies exposed are this socket's server's from here on
        dropRecoveryTargetsOfAnotherServer()
        if pausedPlace != nil {   // LMS may have restarted, or loaded its queue, again
            reconnectTarget = nil   // the place has it
            stopLMSForPausedPlace()
        }
        serverIdentityProbe.start()
        NotificationCenter.default.post(name: .slimProtoSessionEstablished, object: nil)
    }

    /// Playing, or silent only because the data ran out.
    private var meantToBePlaying: Bool {
        let playerState = audioManager.getPlayerState()
        return playerState == "Playing" || playerState == "Buffering" || audioManager.isPushStreamStalled()
            || rebufferPausedByServer  // LMS paused us only to refill
    }

    func slimProtoDidDisconnect(error: Error?) {
        os_log(.info, log: logger, "🔌 Connection lost")
        playOverUnconfirmedPause = nil
        streamConnectionEpoch += 1
        streamRerequest.void()  // the failed open belonged to this connection
        heldStream = nil
        serverIdentityProbe.cancel()
        connectionIdentity = nil
        serverVerification = .none
        identityAskedAt = nil
        changedAddressListing = nil
        identityProbeEndedAt = nil
        followSavedCopiesServer()  // no verified server now: the copies' downloads stop here
        audioManager.forgetSupersededStreamOpen()
        serverUnreachableSince = serverUnreachableSince ?? Date()
        // Copies riding out a dead command channel: now a plain outage, and the
        // reconnect moves LMS to them as after any other.
        endCopiesOverDeadCommands(reason: "SlimProto dropped")
        stopQueueWatch()
        // A strm being decided died with the connection: its status reply is
        // void, and hasActiveStream must not call the reconnect's 'u' a resume.
        copyDecisionGeneration += 1
        copyDecisionPending = false
        reportZeroElapsedWhileDeciding = false
        pausedDuringCopyDecision = false
        if copyDecodeEndHeld, !audioManager.pushStreamState().decodingAhead {
            // The playing song's decode end was held for that decision: let it
            // take the usual path now (a copy queued behind keeps its hold).
            copyDecodeEndHeld = false
            DispatchQueue.main.async { [weak self] in self?.sendTrackDecodeComplete() }  // after this handler's bookkeeping
        }

        // UNIFIED RECOVERY: Capture playback state for networkRestored recovery (LMS_StreamTest-6lb)
        let playerState = audioManager.getPlayerState()
        // An active outage hold means a previous drop interrupted playback
        // we're still trying to resume (bd 6lvg).
        wasPlayingBeforeDisconnect = outageHoldActive || meantToBePlaying
        wasPausedBeforeDisconnect = (playerState == "Paused") && !wasPlayingBeforeDisconnect
        os_log(.info, log: logger, "📊 Disconnect state: wasPlaying=%{public}s, wasPaused=%{public}s (player: %{public}s, hold: %{public}s)",
               wasPlayingBeforeDisconnect ? "YES" : "NO", wasPausedBeforeDisconnect ? "YES" : "NO",
               playerState, outageHoldActive ? "ON" : "OFF")
        if wasPlayingBeforeDisconnect && !connectionManager.isUserInitiatedDisconnect {
            beginOutageHold(reason: "connection lost while playing")
        }

        // UNIFIED RECOVERY: Save position immediately (don't wait for timer)
        // Use interpolated server time (not decoder position) for accurate recovery
        let position = getCurrentTimeForSaving()
        if position > 0 {
            RecoveryStore.shared.save(position: position, at: Date())
            os_log(.info, log: logger, "💾 Saved recovery state on disconnect: %.2f seconds (interpolated)", position)
        }

        // Track if we were disconnected while in background (for app open recovery)
        if isAppInBackground {
            wasDisconnectedWhileInBackground = true
            os_log(.info, log: logger, "📱 Disconnected while in background - recovery will be needed")
        }

        // CRITICAL: Also save full recovery state (includes track index from server)
        saveCurrentPositionForRecovery()

        // Trust server-master architecture: Server controls playback via STRM commands
        // Don't send local stop commands - let server decide when to stop/start via STRM

        connectionManager.didDisconnect(error: error)

        stopPlaybackHeartbeat()
    }
    
    func slimProtoDidReceiveCommand(_ command: SlimProtoCommand) {
        // Record that we received a command (shows connection is alive)
        let silence = lastServerMessageAt.map { Date().timeIntervalSince($0) } ?? 0
        lastServerMessageAt = Date()
        serverUnreachableSince = nil
        if sessionEstablishedOnEpoch != streamConnectionEpoch && !connectionTearingDown {
            sessionEstablished()
        }
        if offlinePlaybackOwnsRecovery && silence > Self.liveConnectionWindow {
            // The socket never dropped (no reconnect will run), but we played or
            // paused offline meanwhile: move LMS to us now (review M4).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, self.offlinePlaybackOwnsRecovery, self.linkUsable else { return }
                self.jumpLMSToLifeboatPosition()
            }
        }
        connectionManager.recordHeartbeatResponse()

        // A decode end held while the connection was quiet but never dropped:
        // the server is talking again, so settle it now (no reconnect will).
        if decodeEndHeld && !resolvingHeldTrackEnd {
            resolveHeldTrackEnd()
        }

        // Handle serv packet for sync group persistence
        if command.type == "serv" {
            handleServPacket(command.payload)
        }

        // Forward to command handler
        commandHandler.processCommand(command)
    }
}

// MARK: - Enhanced SlimProtoConnectionManagerDelegate
extension SlimProtoCoordinator: SlimProtoConnectionManagerDelegate {
    
    func connectionManagerShouldReconnect() {
        os_log(.info, log: logger, "🔄 Connection manager requesting reconnection")

        // UNIFIED RECOVERY: Set trigger if we were playing/paused before disconnect (LMS_StreamTest-6lb)
        if wasPlayingBeforeDisconnect || wasPausedBeforeDisconnect {
            pendingRecoveryTrigger = .networkRestored
            os_log(.info, log: logger, "🔄 Network restored trigger set (wasPlaying: %{public}s)",
                   wasPlayingBeforeDisconnect ? "YES" : "NO")
        }

        // IMPROVED FAILOVER: Switch servers if current server keeps failing
        let reconnectionAttempts = connectionManager.getReconnectionAttempts()

        // Riding out a dead spot (outage hold, or copies / offline buttons in
        // use): the session and the copies belong to this server, and the
        // backup is as unreachable. Alternating would flip the offline UI and
        // could hand the return to the backup (review 2026-10-19, F6).
        let ridingOutOutage = outageHoldActive || offlinePlaybackOwnsRecovery
        // Try backup server if primary fails twice (fast failover, issue #76).
        // >= 2 (not >= 1) so a single transient blip on a normally-reachable
        // primary — dropped first SYN, momentary Wi-Fi stall, server mid-restart —
        // gets one free retry before we abandon it for backup.
        if !ridingOutOutage &&
           settings.automaticFailoverEnabled &&
           settings.currentActiveServer == .primary &&
           reconnectionAttempts >= 2 &&
           settings.isBackupServerEnabled &&
           !settings.backupServerHost.isEmpty {

            os_log(.info, log: logger, "🔄 Primary server failed after %d attempts - switching to backup (session-only)", reconnectionAttempts)
            noteAutomaticFailover()
            settings.failoverToBackupServer()
            followSavedCopiesServer()

            // Update client with backup server settings
            updateServerSettings(
                host: settings.activeServerHost,
                port: UInt16(settings.activeServerSlimProtoPort)
            )

            // CRITICAL: Reset reconnection counter when switching servers
            connectionManager.resetReconnectionAttempts()
        }
        // Try primary server if backup fails twice (fast failover).
        // Symmetric with the forward branch: >= 2 absorbs one transient backup
        // blip, and the non-empty primary-host guard prevents snapping to an
        // empty/unreachable primary and reconnect-looping.
        else if !ridingOutOutage &&
                settings.automaticFailoverEnabled &&
                settings.currentActiveServer == .backup &&
                reconnectionAttempts >= 2 &&
                !settings.serverHost.isEmpty {

            os_log(.info, log: logger, "🔄 Backup server failed after %d attempts - falling back to primary (session-only)", reconnectionAttempts)
            noteAutomaticFailover()
            settings.failoverToPrimaryServer()
            followSavedCopiesServer()

            // Update client with primary server settings
            updateServerSettings(
                host: settings.activeServerHost,
                port: UInt16(settings.activeServerSlimProtoPort)
            )

            // CRITICAL: Reset reconnection counter when switching servers
            connectionManager.resetReconnectionAttempts()
        }

        connectKeepingFreshSocket()
    }
    
    func connectionManagerDidEnterBackground() {
        isAppInBackground = true
        
        os_log(.info, log: logger, "📱 App backgrounded - saving position for potential recovery")
        
        // CRITICAL: Save current position for playlist recovery
        saveCurrentPositionForRecovery()
        
        let isLockScreenPaused = commandHandler.isPausedByLockScreen
        let playerState = audioManager.getPlayerState()
        
        
        // Position will be saved automatically by server's power management
        
        if playerState == "Paused" || playerState == "Stopped" {
            backgroundedWhilePlaying = false
            os_log(.info, log: logger, "⏸️ App backgrounded while paused - staying connected (will disconnect when iOS background time expires)")
            
            // DON'T disconnect immediately - let connection manager handle background time limits
            // This allows for quick resume if user returns to app soon
            
        } else {
            backgroundedWhilePlaying = true
            os_log(.info, log: logger, "▶️ App backgrounded while playing - maintaining connection for background audio")
            // Keep connection alive for active playback
        }
    }
    
    func connectionManagerDidEnterForeground() {
        isAppInBackground = false
        backgroundedWhilePlaying = false
        // A suspended app couldn't try: give this foreground's reconnect 8 s
        // before the offer shows (no flash over a healthy reconnect, bd kpu0).
        if serverUnreachableSince != nil { serverUnreachableSince = Date() }
        // Note: Don't clear wasDisconnectedWhileInBackground here - let recovery handle it
        
        os_log(.info, log: logger, "📱 App foregrounded")
        
        if connectionManager.connectionState.isConnected {
            os_log(.info, log: logger, "Already connected - server auto-resume will handle position recovery")
        } else {
            connect()
        }
    }
    
    
    
    // MARK: - Fixed Output Volume Policy (tvOS — see Elissen #10 design doc)

    /// Disables LMS software volume attenuation on the player and forces volume
    /// to 100%. Maps to the same setting Material exposes as Player Settings →
    /// Audio → "Output level is fixed at 100%". Used on tvOS so the TV / AVR /
    /// soundbar owns the volume axis — the LMS player stays out of the chain.
    ///
    /// Called from `slimProtoDidConnect` when `settings.fixOutputAt100Percent` is
    /// true, and from the tvOS Settings toggle handler when the user flips it ON.
    func applyFixedOutputPolicy() {
        let playerID = settings.playerMACAddress
        guard !playerID.isEmpty else {
            os_log(.info, log: logger, "🔇 Skipping fixed-output policy — no playerID yet")
            return
        }

        let prefCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playerpref", "digitalVolumeControl", 0]]
        ]
        let volumeCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["mixer", "volume", 100]]
        ]

        os_log(.info, log: logger, "🔊 Applying fixed-output policy (digitalVolumeControl=0, volume=100)")
        sendJSONRPCCommandDirect(prefCommand) { _ in }
        sendJSONRPCCommandDirect(volumeCommand) { _ in }
    }

    /// Restores LMS software volume control (`digitalVolumeControl=1`). Called
    /// from the tvOS Settings toggle handler when the user flips
    /// `fixOutputAt100Percent` OFF. Does NOT touch the current volume — leaves
    /// it at whatever LMS has.
    func restoreSoftwareVolumeControl() {
        let playerID = settings.playerMACAddress
        guard !playerID.isEmpty else { return }

        let prefCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playerpref", "digitalVolumeControl", 1]]
        ]

        os_log(.info, log: logger, "🔊 Restoring software volume control (digitalVolumeControl=1)")
        sendJSONRPCCommandDirect(prefCommand) { _ in }
    }

    /// On-connect hook. Re-applies the fixed-output policy if the user has it
    /// enabled. Behavior chosen for predictability: every successful tvOS
    /// connect re-asserts the policy. A user who wants software volume on the
    /// tvOS player toggles the Settings option OFF — that path doesn't call
    /// this method.
    private func applyFixedOutputPolicyIfNeeded() {
        guard settings.fixOutputAt100Percent else { return }
        applyFixedOutputPolicy()
    }

    /// Sets LMS "Streaming Method" to Proxied Streaming (`mp3StreamingMethod=1`)
    /// for our own player on every connect (GH #97, forum DI.fm report).
    ///
    /// With Direct Streaming (the LMS default), plain-http radio is sent as a
    /// strm whose server IP/port is the radio station, and squeezelite connects
    /// there. LyrPlay always fetches the strm path from the LMS host
    /// (`extractURLFromHTTPRequest`), so direct streams fail and the server sits
    /// at "play 0:00". Proxied makes LMS fetch the station and relay it, the same
    /// path HTTPS radio already takes. Synced players are always proxied anyway.
    ///
    /// On a brand-new player the request can land before LMS has processed our
    /// HELO; LMS then drops the connection with no reply, so retry a few times.
    private func applyProxiedStreamingPolicy(attempt: Int = 1) {
        let playerID = settings.playerMACAddress
        guard !playerID.isEmpty else { return }

        let prefCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playerpref", "mp3StreamingMethod", "1"]]
        ]

        sendJSONRPCCommandDirect(prefCommand) { [weak self] result in
            guard let self = self else { return }
            if result["result"] != nil {
                os_log(.info, log: self.logger, "📻 Streaming method set to proxied (attempt %d)", attempt)
                return
            }
            guard attempt < 3 else {
                os_log(.error, log: self.logger, "📻 Could not set proxied streaming after %d attempts - plain-http radio may not play", attempt)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.applyProxiedStreamingPolicy(attempt: attempt + 1)
            }
        }
    }

    // MARK: - Custom Position Banking (Server Preferences)

    private func savePositionToServerPreferences() {
        let (currentTime, _) = getCurrentInterpolatedTime()
        let playerState = audioManager.getPlayerState()
        
        guard currentTime > 0.1 else {
            os_log(.info, log: logger, "⚠️ No valid position to save to server preferences")
            return
        }
        
        os_log(.info, log: logger, "💾 Saving position to server preferences: %.2f seconds (state: %{public}s)", 
               currentTime, playerState)
        
        let playerID = settings.playerMACAddress
        
        // Save position
        let savePositionCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playerpref", "lyrPlayLastPosition", String(format: "%.2f", currentTime)]]
        ]
        
        // Save player state (paused/playing)
        let saveStateCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request", 
            "params": [playerID, ["playerpref", "lyrPlayLastState", playerState]]
        ]
        
        // Save timestamp for validation
        let saveTimestampCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playerpref", "lyrPlaySaveTime", String(Int(Date().timeIntervalSince1970))]]
        ]
        
        // Send all preference updates (fire and forget - no completion needed)
        sendJSONRPCCommandDirect(savePositionCommand) { _ in }
        sendJSONRPCCommandDirect(saveStateCommand) { _ in }
        sendJSONRPCCommandDirect(saveTimestampCommand) { _ in }
    }
    
    func connectionManagerNetworkPathChanged() {
        os_log(.info, log: logger, "🌐 Network path changed - the next connect replaces the socket")
        client.markSocketStale()
    }

    func connectionManagerNetworkDidChange(isAvailable: Bool, isExpensive: Bool) {
        os_log(.info, log: logger, "🌐 Network change - Available: %{public}s, Expensive: %{public}s",
               isAvailable ? "YES" : "NO", isExpensive ? "YES" : "NO")
        
        if isAvailable {
            // Network became available - adjust strategy if needed
            if connectionManager.connectionState.canAttemptConnection {
                os_log(.info, log: logger, "🌐 Network available - attempting connection")
                connect()
            } else if connectionManager.connectionState.isConnected {
                // Network restored - server time sync will continue
            }
        } else {
            // Network lost - server time sync will automatically handle this
            os_log(.debug, log: logger, "🌐 Network lost - server time sync will fall back to local time")
        }
        
    }
    
    func connectionManagerShouldCheckHealth() {
        // Server polls us with strm 't' commands
        // No need to send unsolicited status
    }
    
    
}

// MARK: - SlimProtoCommandHandlerDelegate
extension SlimProtoCoordinator: SlimProtoCommandHandlerDelegate {
    
    func didStartStream(url: String, format: String, startTime: Double, replayGain: Float) {
        if holdForPausedPlace({ [weak self] in
            self?.didStartStream(url: url, format: format, startTime: startTime, replayGain: replayGain)
        }) { return }
        // What a change of server left to stop is stopped before this stream
        // starts (not after), no copy's late result is wanted any more, and
        // a push stream that holds copy audio is freed: this stream plays
        // on the URL player, and an unpause would find the copy's.
        stopStaleCopies()
        copyOwnership.ended()
        freeBufferedCopyAudio()
        DispatchQueue.main.async { [weak self] in
            // The server plays something: a position restored later would stop it.
            guard let self = self, self.silentResumeAwaitingIdentity != nil, !self.isRecoveryInProgress else { return }
            self.silentResumeAwaitingIdentity = nil
        }
        streamArrivedOnEpoch = streamConnectionEpoch
        streamArrivedAt = client.socketServer?.endpoint
        lastServerStreamStartAt = Date()
        RecoveryStore.shared.setLiveTrack(nil)   // until LMS says so of this one
        streamCommandSerial += 1
        streamRerequest.streamStartAccepted()
        userPlayUndeliveredSince = nil
        resetSlowLinkStateForNewStream()
        clearHeldTrackEnd()
        decodingCopy = nil
        playingCopy = nil
        statElapsedOffset = 0
        // An HTTP stream is never a copy: void a pending decision, and the
        // deferred stop's timer must not stop this stream 5 s from now.
        copyDecisionGeneration += 1
        copyDecisionPending = false
        reportZeroElapsedWhileDeciding = false
        copyDecodeEndHeld = false
        handbackStopDeferred = false
        os_log(.info, log: logger, "🎵 Starting stream: %{public}s from %.2f with replayGain %.4f", format, startTime, replayGain)

        // Stop any existing playback and timers first
        stopPlaybackHeartbeat()

        if startTime > 0 {
            audioManager.playStreamAtPositionWithFormat(urlString: url, startTime: startTime, format: format, replayGain: replayGain)
        } else {
            audioManager.playStreamWithFormat(urlString: url, format: format, replayGain: replayGain)
        }
        // The stream opened and the song before it was freed: nothing to queue the next song behind.
        if !audioManager.hasPushStream() { expectingGaplessTransition = false }
        
        // Start periodic server time fetching for lock screen updates
        startServerTimeFetching()

        // Start the 1-second heartbeat timer (like squeezelite)
        startPlaybackHeartbeat()

        // Start radio metadata refresh poll (self-disables for non-radio streams).
        startRadioMetadataRefreshTimer()

        // Get initial metadata for new stream
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.fetchCurrentTrackMetadata()
        }

        // Fetch server time after connection stabilizes
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            self.fetchServerTime()
        }
    }

    func didStartDirectStream(url: String, format: String, startTime: Double, replayGain: Float, autostart: UInt8) {
        if holdForPausedPlace({ [weak self] in
            self?.didStartDirectStream(url: url, format: format, startTime: startTime, replayGain: replayGain, autostart: autostart)
        }) { return }
        userPlayUndeliveredSince = nil
        streamArrivedOnEpoch = streamConnectionEpoch
        streamArrivedAt = client.socketServer?.endpoint
        lastServerStreamStartAt = Date()
        RecoveryStore.shared.setLiveTrack(nil)   // until LMS says so of this one
        streamCommandSerial += 1
        DispatchQueue.main.async { [weak self] in
            // The server plays something: a position restored later would stop it.
            guard let self = self, self.silentResumeAwaitingIdentity != nil, !self.isRecoveryInProgress else { return }
            self.silentResumeAwaitingIdentity = nil
        }
        // A stream that starts while we play is the next track's (LMS sends it
        // after our STMd); a start, seek or jump flushes playback first.
        // (A copy kept playing over our own jump's stop is not a next track.)
        streamIsForNextTrack = audioManager.getPlayerState() == "Playing" && !handbackStopDeferred
        clearHeldTrackEnd()
        currentStreamFormat = format
        lastStreamReplayGain = replayGain
        // The player's ReplayGain mode may have changed in Material or the LMS
        // web UI (no notification reaches us): ask again at this song's plan.
        serverReplayGainMode = nil
        if settings.lifeboatMode == 0 && !lifeboatCacheCleared {
            lifeboatCacheCleared = true
            lifeboat.removeAll()  // switched off: don't keep copies around
        }
        muteForgottenRestartOverCopies()
        streamRerequest.streamStartAccepted()  // after the mute above: it counts as a recovery
        // A saved copy riding out a dead command channel: this strm may be a
        // late landing of the press's jump or play. If LMS can't answer which
        // song it is, its stream can't load either: keep the copy (below).
        let riding = copiesOverDeadCommands && lifeboatActive && playingCopy != nil
            ? (paused: lifeboatPausedLocally, startedOffline: savedMusicStartedOffline) : nil
        if lifeboatActive || lifeboatUsed {
            os_log(.info, log: logger, "🛟 LMS is streaming again - leaving the downloaded copies")
        }
        endCopiesOverDeadCommands(reason: "LMS is streaming again")
        lifeboatActive = false
        lifeboatUsed = false
        // A muted forgotten-player restart is LMS's stream, not our jump: the
        // offline pause is still to be restored over it (rig O20).
        if !lifeboatRestartMuted { lifeboatPausedLocally = false }
        savedMusicStartedOffline = false
        if !outageHoldActive { connectionManager.persistForPlayback = false }
        scheduleLifeboatPlan(after: 3)
        // autostart byte from the SlimProto strm packet (per Squeezebox.pm:519):
        //   '0' (0x30) = WAIT for unpause ('u')                           — used for sync groups + fade-in transitions
        //   '1' (0x31) = autoplay immediately
        //   '2' (0x32) = direct streaming variant of '0' — also WAIT      — sent when LMS adds +2 for direct-streaming handlers
        //   '3' (0x33) = direct streaming variant of '1' — autoplay
        // For '0' or '2' we must defer BASS_ChannelPlay until 'u' arrives; otherwise
        // BASS gets ~300ms of head start over squeezelite peers in a sync group, OR
        // races with the server's fade-in volume ramp. Either is audible.
        let waitForUnpause = (autostart == UInt8(ascii: "0") || autostart == UInt8(ascii: "2"))
        // Reset the deferred-STMs flag at the start of every track. This guards
        // against the flag leaking if a sync-wait track is interrupted before its
        // 'u' arrives (e.g., user hits next, server sends strm 'q' then a new 's').
        pendingUnpauseSTMs = false
        os_log(.info, log: logger, "📊 Starting DIRECT stream (gapless mode): %{public}s from %.2f with replayGain %.4f (autostart='%c', waitForSync=%{public}s)",
               format, startTime, replayGain, Int32(autostart), waitForUnpause ? "YES" : "NO")
        os_log(.debug, log: logger, "📊 Stream URL: %{public}s", url.maskingURLCredentials)

        // Stop any existing playback and timers first
        stopPlaybackHeartbeat()

        // Check if this is a gapless transition (track decode completed naturally)
        let isGapless = expectingGaplessTransition
        if isGapless {
            os_log(.info, log: logger, "🎵 Gapless transition detected - queuing next track while old audio plays")
        }
        // Reset gapless flag after use
        expectingGaplessTransition = false

        copyDecisionGeneration += 1
        copyDecodeEndHeld = false
        reportZeroElapsedWhileDeciding = false
        handbackStopDeferred = false
        copyDecisionPending = false
        pausedDuringCopyDecision = false
        drainedDuringCopyDecision = false
        let afterDecodeError = decodeErrorSinceStrm
        decodeErrorSinceStrm = false
        // Our jumps still awaiting their strm: the status below says which one this is.
        let handbacks = isGapless ? [] : liveHandbacks()

        // A saved copy of the song may play instead of the stream (bd 5syr).
        // With no copy at all there is nothing to ask. (autostart '0' is not
        // only sync groups: LMS starts a playlist jump with it too. The status
        // below tells a sync group.)
        guard lifeboatEnabled, lifeboat.server != nil,
              !handbacks.isEmpty || lifeboat.hasSavedCopies else {
            if !isGapless { statElapsedOffset = 0 }  // gapless: the handed-back song still plays
            startDirectStream(url: url, format: format, startTime: startTime, replayGain: replayGain,
                              waitForUnpause: waitForUnpause, isGapless: isGapless, copy: nil, connectedSent: false)
            return
        }

        // LMS needs STMc after every strm 's' (Squeezebox2.pm statHandler ignores
        // every other STAT until then). The strm names no song and no start time:
        // ask LMS. A non-gapless strm follows a flush, so our STATs report 0
        // elapsed meanwhile (squeezelite does too) and LMS's status time is then
        // the strm's start offset.
        let staleElapsed = getCurrentAudioTime()  // what LMS may still add to the start offset
        reportZeroElapsedWhileDeciding = !isGapless
        copyDecisionPending = true
        os_log(.info, log: logger, "🔗 strm 's' - sending STMc, asking LMS which song this is")
        client.sendStatus("STMc")
        let generation = copyDecisionGeneration
        // Only a first answer that may be a stale view of a start from 0, or
        // of our jump, is worth asking again: a seek streams either way.
        let indexBefore = indexAtLastStop   // the song we were on when LMS stopped us for this strm
        indexAtLastStop = nil
        askLMSAboutStrm(generation: generation, startMayBeStale: !isGapless,
                        staleElapsed: handbacks.isEmpty ? staleElapsed : nil, indexBefore: indexBefore) { [weak self] status in
            guard let self = self else { return }
            self.reportZeroElapsedWhileDeciding = false
            self.copyDecisionPending = false
            // A decode end held while we asked is moot: a start flushes it, a
            // handback works it out again below.
            self.copyDecodeEndHeld = false
            if status == nil, let riding = riding, self.playingCopy != nil {
                // Web side still dead: LMS's stream would never load. The copy
                // plays on and the probe moves LMS to it once LMS answers.
                os_log(.default, log: self.logger, "📼 strm 's' while the web side is dead - the saved copy plays on")
                self.pausedDuringCopyDecision = false
                self.lifeboatActive = true
                self.lifeboatUsed = true
                self.lifeboatPausedLocally = riding.paused
                self.savedMusicStartedOffline = riding.startedOffline
                self.connectionManager.persistForPlayback = true
                self.beginCopiesOverDeadCommands()
                return
            }
            // LMS paused us meanwhile: start, but play only on its 'u'.
            let paused = self.pausedDuringCopyDecision || waitForUnpause
            let decision = self.copyDecision(strmFormat: format, afterDecodeEnd: isGapless,
                                             afterDecodeError: afterDecodeError,
                                             handbacks: self.pausedDuringCopyDecision ? [] : handbacks,
                                             status: status)
            self.pausedDuringCopyDecision = false
            // The old song drained while we asked: queued "gaplessly" onto a
            // drained push stream its boundary never fires (no STMs, rig O22).
            let gapless = isGapless && !self.drainedDuringCopyDecision
            if isGapless && !gapless {
                os_log(.default, log: self.logger, "📼 The song before drained while asking LMS - starting the next one fresh")
            }
            if !gapless { self.statElapsedOffset = 0 }  // gapless: the handed-back song still plays
            switch decision {
            case .file(let index):
                if let file = self.lifeboat.fileURL(forIndex: index), let id = self.lifeboat.track(at: index)?.id {
                    // .default: persisted, so the rig can count it (P1-P9).
                    os_log(.default, log: self.logger, "📼 Playing the saved copy of track %d instead of the stream (%{public}s)",
                           index, isGapless ? "next song" : "from the start")
                    self.startDirectStream(url: file.absoluteString, format: format, startTime: 0, replayGain: replayGain,
                                           waitForUnpause: paused, isGapless: gapless,
                                           copy: CopySource(index: index, id: id), connectedSent: true)
                    return
                }
                os_log(.default, log: self.logger, "📼 Streaming: the copy of track %d is gone", index)
            case .handback(let startOffset):
                self.handBackToServer(startOffset: startOffset, waitForUnpause: waitForUnpause)
                return
            case .stream(let reason):
                os_log(.default, log: self.logger, "📼 Streaming: %{public}s", reason)
            }
            self.startDirectStream(url: url, format: format, startTime: startTime, replayGain: replayGain,
                                   waitForUnpause: paused, isGapless: gapless, copy: nil, connectedSent: true)
        }
    }

    /// `status - 2` for a strm 's', on main (nil = no answer). LMS reads our
    /// STATs and the JSON request in whatever order its select loop finds
    /// them, so the first answer may predate the 0-elapsed STMc and show the
    /// old song's elapsed on top of the start offset. A time of ~0 still
    /// proves a start from 0; anything else is asked again once, when the
    /// STMc has long been read.
    /// `staleElapsed`: the elapsed our STATs reported before the strm (nil:
    /// always ask again); a first answer far from it is no stale view of a start from 0.
    private func askLMSAboutStrm(generation: Int, startMayBeStale: Bool, staleElapsed: Double?, indexBefore: Int?,
                                 attempt: Int = 0, completion: @escaping ([String: Any]?) -> Void) {
        let statusCommand: [String: Any] = [
            "id": 1, "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 2, "tags:o"]]
        ]
        sendJSONRPCCommandDirect(statusCommand, timeout: 2.0) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard generation == self.copyDecisionGeneration else {
                    os_log(.info, log: self.logger, "📼 Status reply for an older strm - ignored")
                    return
                }
                let result = response["result"] as? [String: Any]
                let time = (result?["time"] as? Double) ?? (result?["time"] as? Int).map(Double.init)
                if startMayBeStale,
                   let delay = CopyPlaybackDecision.askAgainDelay(attempt: attempt, time: time, indexBefore: indexBefore,
                                                                  index: Self.playlistIndex(fromStatus: result),
                                                                  staleElapsed: staleElapsed) {
                    os_log(.info, log: self.logger, "📼 LMS's time %.1fs may be the song before (track %{public}s → %{public}s) - asking again in %.1fs",
                           time ?? -1, indexBefore.map(String.init) ?? "?",
                           Self.playlistIndex(fromStatus: result).map(String.init) ?? "?", delay)
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self = self, generation == self.copyDecisionGeneration else { return }
                        self.askLMSAboutStrm(generation: generation, startMayBeStale: true, staleElapsed: staleElapsed,
                                             indexBefore: indexBefore, attempt: attempt + 1, completion: completion)
                    }
                    return
                }
                completion(result)
            }
        }
    }

    /// The facts for `CopyPlaybackDecision` from a fresh `status - 2` (nil = no answer).
    private func copyDecision(strmFormat: String, afterDecodeEnd: Bool, afterDecodeError: Bool,
                              handbacks: [CopyPlaybackDecision.ExpectedHandback],
                              status result: [String: Any]?) -> CopyPlaybackDecision {
        guard let result = result else { return .stream("no answer from LMS") }
        func number(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) ?? (v as? String).flatMap(Double.init) }
        var ids: [Int: String] = [:]
        for item in result["playlist_loop"] as? [[String: Any]] ?? [] {
            if let index = number(item["playlist index"]).map({ Int($0) }), let id = item["id"] {
                ids[index] = "\(id)"
            }
        }
        let server = CopyPlaybackDecision.ServerState(
            index: Self.playlistIndex(fromStatus: result),
            tracks: Self.playlistTracks(fromStatus: result) ?? 0,
            repeatMode: Self.playlistRepeat(fromStatus: result) ?? 0,
            time: number(result["time"]),
            duration: number(result["duration"]),
            remote: (number(result["remote"]) ?? 0) != 0,
            synced: result["sync_master"] != nil || result["sync_slaves"] != nil,
            ids: ids)
        var copies: [Int: CopyPlaybackDecision.SavedCopy] = [:]
        for index in Set(ids.keys).union([0]) {
            copies[index] = lifeboat.savedCopy(forIndex: index)
        }
        // A copy plays now (and nothing is queued behind it): the handback candidate.
        let playing = playingCopy.flatMap { copy -> CopyPlaybackDecision.PlayingCopy? in
            guard audioManager.getPlayerState() == "Playing", !audioManager.pushStreamState().decodingAhead else { return nil }
            return CopyPlaybackDecision.PlayingCopy(id: copy.id, position: audioManager.getAudioPlayerTimeForFallback())
        }
        // Several of our jumps may be out (a retry on top of one that got no
        // reply): this strm answers the one LMS's time is nearest to.
        let handback = CopyPlaybackDecision.expectedJump(handbacks, nearest: server.time)
        let decision = CopyPlaybackDecision.decide(
            strmFormat: strmFormat, enabled: lifeboatEnabled, sameServer: lifeboat.server != nil,
            serverVerified: lifeboat.token != nil,  // on THIS connection: until its probe answers, the song streams
            afterDecodeEnd: afterDecodeEnd, afterDecodeError: afterDecodeError,
            server: server, copies: copies, playing: playing, handback: handback)
        if case .handback = decision, let handback = handback {
            expectedHandbacks.removeAll { $0.target == handback }  // answered; the others may still come
        }
        return decision
    }

    /// From our jump to its strm 'q' (or 's' without one): the reply can take
    /// seconds on a link that just came back, and the strm follows it.
    static let handbackWindow: TimeInterval = 15
    /// A jump that got no reply may still reach LMS once the link carries
    /// again (TCP keeps resending it): expect its strm this long.
    static let lateJumpWindow: TimeInterval = 60

    /// Expect the 'q' and 's' of this jump of ours for `window` seconds (a
    /// renewed expectation replaces the old one).
    private func expectHandback(_ target: CopyPlaybackDecision.ExpectedHandback, for window: TimeInterval) {
        expectedHandbacks.removeAll { $0.target == target }
        expectedHandbacks.append((target, Date().addingTimeInterval(window)))
    }

    /// Our jumps whose strm may still come; expired ones are dropped.
    private func liveHandbacks() -> [CopyPlaybackDecision.ExpectedHandback] {
        let now = Date()
        expectedHandbacks.removeAll { $0.until < now }
        return expectedHandbacks.map { $0.target }
    }

    /// LMS restarted the song a saved copy is playing, where our reconnect jump
    /// asked: keep the decoder and the time, tell LMS it is connected and
    /// playing. Our STATs report song time; LMS adds the strm's start offset.
    /// A jump comes with autostart '0': LMS starts it with 'u' once we report
    /// the buffer loaded (STMl), and STMs answers the 'u' as for any start.
    private func handBackToServer(startOffset: Double, waitForUnpause: Bool) {
        os_log(.default, log: logger, "📼 Handback: LMS restarted track %{public}s at %.1fs where the saved copy plays - keeping it, no stream",
               playingCopy.map { String($0.index) } ?? "?", startOffset)
        statElapsedOffset = startOffset
        // The recovery's hold waits for a playback start that never comes now.
        endOutageHold(reason: "handed back to LMS")
        // The copy may have finished decoding already (offline): LMS needs that
        // STMd after the STMs, to send the next song.
        let stream = audioManager.pushStreamState()
        copyDecodeEndHeld = stream.completedNaturally && !stream.decodingAhead
        if waitForUnpause {
            pendingUnpauseSTMs = true
            client.sendStatus("STMl")
        } else {
            client.sendStatus("STMs")
            releaseHeldCopyDecodeEnd()
        }
        startServerTimeFetching()
        startPlaybackHeartbeat()
        startRadioMetadataRefreshTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.fetchCurrentTrackMetadata()
        }
    }

    /// A copy's STMd held until its STMs went out: send it now (on main, once
    /// the decoder has cleared any boundary it is reporting).
    private func releaseHeldCopyDecodeEnd() {
        guard copyDecodeEndHeld else { return }
        DispatchQueue.main.async { [weak self] in
            // Not if a stop or another song came in between.
            guard let self = self, self.copyDecodeEndHeld else { return }
            let restart = self.copyToRestart
            self.copyDecodeEndHeld = false
            // By its id: the queue may have been edited since.
            let index = restart.flatMap { copy in
                self.lifeboat.plan.filter { $0.id == copy.id }.map { $0.index }.min { abs($0 - copy.index) < abs($1 - copy.index) }
            }
            if let index = index, self.restartCopy(index: index, at: 0) {
                os_log(.default, log: self.logger, "🛟 Starting the copy of track %d (its stream was cut while it was queued)", index)
                if self.linkUsable { self.lifeboatUsed = false }  // LMS is at the start of this song too
                RecoveryStore.shared.setIndex(index)
                if let track = self.lifeboat.track(at: index) {
                    self.audioManager.updateTrackMetadata(title: track.title, artist: track.artist, album: track.album,
                                                          artworkURL: self.lifeboat.artworkURL(forIndex: index)?.absoluteString,
                                                          duration: track.duration)
                }
                return
            }
            self.sendTrackDecodeComplete(mayHold: restart == nil)
        }
    }

    /// Start decoding the strm's song: LMS's stream, or the saved copy chosen for it.
    private func startDirectStream(url: String, format: String, startTime: Double, replayGain: Float,
                                   waitForUnpause: Bool, isGapless: Bool, copy: CopySource?, connectedSent: Bool) {
        if copy != nil {
            guard claimCopy() != nil else {
                // Its server's copies stopped being exposed since the caller looked: nothing of it plays.
                os_log(.error, log: logger, "📼 The saved copy's server is not the one exposed any more - not started")
                return
            }
        } else {
            stopStaleCopies()
            copyOwnership.ended()  // LMS's stream supersedes a copy's pending results (a splice)
            if !isGapless { copyOwnership.bufferReleased() }  // flushed: no copy audio is left
        }
        decodingCopy = copy
        if !isGapless {
            playingCopy = copy  // flushed: nothing else plays
        }

        // Start push stream playback with AudioStreamDecoder
        // isGapless: true means DON'T flush buffer, let old audio finish
        // waitForUnpause: true means defer BASS_ChannelPlay until 'u' with sync jiffies arrives
        audioManager.startPushStreamPlayback(url: url, format: format, replayGain: replayGain, isGapless: isGapless, startTime: startTime, waitForUnpause: waitForUnpause)

        if !connectedSent {
            // Send STMc (stream connected) - matches URL stream behavior
            os_log(.info, log: logger, "🔗 Push stream connected - sending STMc")
            client.sendStatus("STMc")
        }

        // Send STMs only when BASS actually starts producing audio — mirrors
        // squeezelite's output.track_started. The decoder fires the
        // audioStreamDecoderDidStartPlayback delegate callback after every
        // successful BASS_ChannelPlay; that path flushes the pending flag.
        //
        // - autostart='1'/'3' (immediate play): BASS_ChannelPlay fires inside
        //   startPlayback (via startPushStreamPlayback below) → callback → flush.
        // - autostart='0'/'2' (wait-for-unpause): startPlayback early-returns,
        //   no callback yet; BASS_ChannelPlay fires later in resumePlayback or
        //   in the sync-start timer (when 'u' arrives) → callback → flush.
        //
        // Sending STMs synchronously here was wrong for both: it told the server
        // "track started" before BASS had played a single frame, which jumped
        // the controller state machine to PLAYING and broke the autostart='0'
        // unpause handshake (BUFFERING+Started → _Playing; subsequent STMl
        // dropped as _Invalid; server never issued 'u'). Sit-and-defer fixes
        // it and also closes the false-STMs hole if BASS_ChannelPlay fails.
        if !isGapless {
            pendingUnpauseSTMs = true
            os_log(.info, log: logger, "🎵 STMs deferred — will fire on actual BASS playback start (wait=%{public}s)", waitForUnpause ? "YES" : "NO")
        } else {
            os_log(.info, log: logger, "🎵 Gapless track - STMs will be sent at track boundary")
        }

        // Start periodic server time fetching for lock screen updates
        startServerTimeFetching()

        // Start the 1-second heartbeat timer (like squeezelite)
        startPlaybackHeartbeat()

        // Start radio metadata refresh poll (self-disables for non-radio streams).
        startRadioMetadataRefreshTimer()

        // Get initial metadata for new stream
        // CRITICAL: For gapless transitions, defer metadata until track boundary!
        // sendTrackStarted() will call fetchCurrentTrackMetadata() at the right time.
        // Otherwise we show next track's info while old track still plays!
        if !isGapless {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.fetchCurrentTrackMetadata()
            }
        } else {
            os_log(.info, log: logger, "🎵 Gapless - deferring metadata fetch until track boundary (sendTrackStarted)")
        }

        // Fetch server time after connection stabilizes
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            self.fetchServerTime()
        }

        os_log(.info, log: logger, "✅ Direct stream (push mode) playback started")
    }

    func didPauseStream() {
        os_log(.info, log: logger, "⏸️ Server pause command")
        listenerVolume?.serverPaused()
        playOverUnconfirmedPause = nil
        if userPausePendingSince != nil {
            // Right after our STMo this may be LMS's rebuffer, which resumes by itself.
            if !OutputUnderrunPolicy.pauseIsRebuffer(reportedAt: outputUnderrunReportedAt, now: Date()) {
                os_log(.default, log: logger, "⏸️ LMS confirmed the user's pause")
                userPausePendingSince = nil
            }
            rebufferPausedByServer = false
        } else {
            rebufferPausedByServer = OutputUnderrunPolicy.pauseIsRebuffer(reportedAt: outputUnderrunReportedAt, now: Date())
            if rebufferPausedByServer {
                os_log(.default, log: logger, "📉 LMS paused us to rebuffer - it resumes us when the buffer has refilled")
            }
        }
        if copyDecisionPending { pausedDuringCopyDecision = true }
        syncControllerReset(reason: "didPauseStream")
        endOutageHold(reason: "paused")
        // Paused on purpose (Material, another controller): don't treat the
        // missing audio as a failed resume.
        resumeInPlaceCheck = nil

        // CRITICAL FIX: Update SimpleTimeTracker with pause state
        let currentTime = simpleTimeTracker.getCurrentTimeDouble()
        simpleTimeTracker.updateFromServer(time: currentTime, playing: false)
        
        // Normal foreground or background pause - let background handler deal with position saving
        audioManager.pause()

        // Event-gated silent-recovery unmute: now that BASS is actually paused (no audio
        // flowing), it is safe to restore DSP gain. Gating on this real pause confirmation
        // instead of a fixed timer removes the unmute-vs-playback race behind the blip.
        finishSilentRecoveryIfArmed(reason: "pause confirmed")

        stopPlaybackHeartbeat()
        stopRadioMetadataRefreshTimer()

        if !isAppInBackground {
            client.sendStatus("STMp")
        }
    }

    func didResumeStream() {
        os_log(.info, log: logger, "▶️ Server unpause command")
        userPlayUndeliveredSince = nil
        lastServerResumeAt = Date()
        if rebufferPausedByServer {
            os_log(.default, log: logger, "📉 Rebuffer done - LMS resumed us (%d so far on this song)", outputUnderrunReportsThisStream)
            rebufferPausedByServer = false
        }
        outputUnderrunReportedAt = nil   // a later drain on this song is a new underrun
        streamPlaybackStarted = true
        pausedDuringCopyDecision = false

        // STMs flush for sync-wait tracks now happens in
        // handleDecoderDidStartPlayback (fired by the decoder when BASS_ChannelPlay
        // actually succeeds). The audioManager.play() below routes to
        // resumePlayback which triggers that callback.

        // CRITICAL FIX: Update SimpleTimeTracker with resume state
        let currentTime = simpleTimeTracker.getCurrentTimeDouble()
        simpleTimeTracker.updateFromServer(time: currentTime, playing: true)

        #if os(iOS)
        audioManager.activateAudioSession(context: .serverResume)
        #else
        audioManager.activateAudioSession()
        #endif
        audioManager.play()

        // Restart heartbeat when resumed
        startPlaybackHeartbeat()

        // Restart radio metadata refresh poll when resumed
        startRadioMetadataRefreshTimer()

        // Fetch initial metadata after resume
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.fetchCurrentTrackMetadata()
        }

        // STMr is sent by the command handler (handleUnpauseCommand) — one
        // owner per protocol reply. bd LMS_StreamTest-433.3.3
    }

    /// strm 'f': LMS flushes the song it was streaming ahead; handled as a
    /// stop, as before, except that a copy's push stream is kept (the
    /// playing song may go on: only 'q' ends it).
    func didFlushStream() {
        stopStream(freeCopyAudio: false)
    }

    func didStopStream() {
        stopStream(freeCopyAudio: true)
    }

    private func stopStream(freeCopyAudio: Bool) {
        if holdForPausedPlace(nil) { return }
        os_log(.info, log: logger, "⏹️ Server stop command")
        streamCommandSerial += 1
        streamRerequest.void()
        // The strm after this stop may be another song: its first status
        // answer can still carry this song's elapsed (CopyPlaybackDecision.askAgainDelay).
        indexAtLastStop = RecoveryStore.shared.index().value
        resetSlowLinkStateForNewStream()
        copyDecisionGeneration += 1  // a status reply for the strm before this stop is void
        reportZeroElapsedWhileDeciding = false
        copyDecisionPending = false
        copyDecodeEndHeld = false
        if let copy = playingCopy, liveHandbacks().contains(where: { $0.id == copy.id }),
           audioManager.getPlayerState() == "Playing", !audioManager.pushStreamState().decodingAhead {
            // LMS stops us for a jump we asked for (StreamingController
            // _JumpToTime: stop, then stream). Its strm 's' follows at once and
            // decides: handback keeps the copy playing, a stream flushes it.
            // (While a jump that got no reply may still land, a Stop in
            // Material waits the 5 s below too: the strm tells them apart.)
            os_log(.default, log: logger, "📼 LMS stopped us for our jump - the saved copy plays on until its strm")
            handbackStopDeferred = true
            expectingGaplessTransition = false
            let generation = copyDecisionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.handbackStopDeferred, self.copyDecisionGeneration == generation else { return }
                self.handbackStopDeferred = false
                self.expectedHandbacks = []  // nothing to hand back once the copy stops
                if !self.linkUsable {
                    // The link died before the strm came: the copy rides out
                    // the outage as before, the next reconnect jumps to it again.
                    os_log(.default, log: self.logger, "📼 No strm after LMS's stop and the connection is gone - the saved copy plays on")
                    return
                }
                os_log(.default, log: self.logger, "📼 No strm after LMS's stop - stopping the saved copy")
                self.didStopStream()
            }
            return
        }
        handbackStopDeferred = false
        statElapsedOffset = 0
        decodingCopy = nil
        playingCopy = nil
        copyOwnership.ended()  // a splice still under way ends with this stop: its result starts nothing
        // LMS's forgotten-player restart is q then s: decide before the flags clear.
        muteForgottenRestartOverCopies()
        clearHeldTrackEnd()
        endCopiesOverDeadCommands(reason: "LMS stopped the stream")
        lifeboatActive = false
        lifeboatUsed = false
        savedMusicStartedOffline = false
        resumeInPlaceCheck = nil

        let shownPosition = getCurrentInterpolatedTime().time
        let reconnectStop = Self.isReconnectStop(
            connectedFor: lastConnectedAt.map { Date().timeIntervalSince($0) },
            localState: audioManager.getPlayerState(),
            shownPosition: shownPosition,
            savedPosition: RecoveryStore.shared.position().value)

        audioManager.stop()
        // stop() pauses the push stream and keeps what is buffered. A copy's
        // audio must not wait there for an unpause: after a change of server
        // the next 'u' would play it (bd 92bz.3). LMS's own stream is left
        // as before. Not for strm 'f'.
        if freeCopyAudio { freeBufferedCopyAudio() }

        // If a silent-recovery pause was turned into a STOP by the server, didPauseStream
        // never fires — clear the latch here too so it can't unmute a later unrelated pause.
        // (The +3.5s fallback timer would also catch it; this just closes the window sooner.)
        finishSilentRecoveryIfArmed(reason: "stop")

        // CRITICAL: Clear gapless flag - stop command means next track is manual skip, not gapless!
        // If we don't clear this, old buffered audio keeps playing after skip
        expectingGaplessTransition = false
        os_log(.info, log: logger, "🧹 Cleared gapless flag - next track will flush buffer")

        // CRITICAL FIX: Update both SimpleTimeTracker AND NowPlayingManager to stop interpolating
        // Skipped during a recovery window: the server sends strm 'q' as part of executing
        // the playlist jump, and zeroing here would repaint the lock screen at 0:00 until
        // the window closes — the "backward" leg of the timer-hunting bug.
        if serverTimeUpdatesSuppressed() {
            os_log(.info, log: logger, "⏱️ Skipping time reset on strm 'q' during recovery window")
        } else if reconnectStop {
            // Play recovers to the saved position, so show that instead of 0:00.
            os_log(.info, log: logger, "⏱️ Reconnect stop while paused - lock screen stays at %.2f", shownPosition)
            updateServerTime(position: shownPosition, isPlaying: false)
        } else {
            updateServerTime(position: 0.0, duration: 0.0, isPlaying: false)
        }

        // Stop periodic server time fetching
        stopServerTimeFetching()

        // Stop heartbeat when stopped
        stopPlaybackHeartbeat()

        // Stop radio metadata refresh poll
        stopRadioMetadataRefreshTimer()

        // STMf is sent by the command handler (handleStopCommand/
        // handleFlushCommand) — one owner per protocol reply. bd LMS_StreamTest-433.3.3
    }

    // MARK: - Gapless Playback - Track Decode Complete

    /// Send STMd message when decoder completes naturally (like squeezelite DECODE_COMPLETE)
    /// This tells the server the track finished decoding and triggers next track queueing
    func sendTrackDecodeComplete(mayHold: Bool = true) {
        if handbackStopDeferred {
            // Our jump's strm decides: a handback sends this STMd after its STMs.
            os_log(.info, log: logger, "📼 Decode ended while LMS restarts us - the handback sends the STMd")
            return
        }
        if copyDecisionPending {
            // LMS's strm 's' is being decided: an STMd now would come before
            // its STMs (a handback near the song's end sends it after; a
            // start flushes the song, so the hold is dropped then).
            copyDecodeEndHeld = true
            os_log(.default, log: logger, "📼 Decode ended while asking LMS about the strm - STMd waits")
            return
        }
        if mayHold, let copy = decodingCopy, Self.holdsCopyDecodeEnd(
            live: linkUsable, decodingCopy: true, decodingAhead: audioManager.pushStreamState().decodingAhead) {
            // A copy decodes in a moment, not in real time like a stream: its
            // STMd now would make LMS send the song after it while the one
            // before still plays. One song queued behind the playing one at most.
            copyDecodeEndHeld = true
            os_log(.default, log: logger, "📼 Saved copy of track %d decoded behind the playing song - STMd waits for its STMs", copy.index)
            return
        }
        if mayHold && settings.seamlessReconnect && handleDownloadEnd() {
            return
        }
        let timestamp = Date()
        decodeEndSentAt = timestamp
        os_log(.error, log: logger, "✅✅✅ TRACK DECODE COMPLETE - sending STMd to server")
        os_log(.error, log: logger, "📊 Timestamp: %{public}s", timestamp.description)
        os_log(.error, log: logger, "📊 This means: All track data decoded, boundary marked, audio still playing from buffer")

        // CRITICAL: Mark gapless flag BEFORE sending STMd to prevent race condition!
        // If server responds very quickly (local network), the new STRM could arrive
        // before the next line executes, causing isGapless to be false when it should be true
        expectingGaplessTransition = true

        // Like squeezelite: decode.state = DECODE_COMPLETE → wake_controller() → sendSTAT("STMd", 0)
        sendPlaybackEvent("STMd")

        // Server will respond with new STRM command for next track
        // With autostart=2 or 3 (wait for CONT before starting decode)
        os_log(.error, log: logger, "📊 Waiting for server to queue next track (gapless mode enabled)...")
        os_log(.error, log: logger, "📊 When playback reaches boundary → STMs will be sent → Material will update")
    }

    /// Send STMn message when decoder encounters error (like squeezelite DECODE_ERROR)
    func sendTrackDecodeError(keepGaplessQueue: Bool = false) {
        if silentRecoveryPauseGeneration == recoveryGeneration || (awaitingSilentRecoveryUnmute && currentRecoveryIsSilent) {
            silentRecoveryFailed(reason: "its stream failed")
            return
        }
        decodeErrorSinceStrm = true
        // A gapless start that failed to open pushed nothing: the previous
        // track's tail is still playing. After STMn in PLAYING the server
        // sends the replacement strm 's' with no 'q' first (_SyncStopNext),
        // so re-arm the gapless flag (set BEFORE STMn, same race as STMd) —
        // otherwise the replacement is treated as a manual skip and flushes
        // the tail (GH #102). A real skip still sends 'q', which clears it.
        if keepGaplessQueue {
            expectingGaplessTransition = true
            os_log(.error, log: logger, "🎵 Failed gapless start - keeping buffered audio for the server's replacement track")
        }
        os_log(.error, log: logger, "❌ Track decode error - sending STMn to server")
        client.sendStatus("STMn")
    }

    /// The open for the current strm found no start of the song because a
    /// superseded request had taken it: see StreamRerequest. bd 92bz.30
    func rerequestStreamLostToSupersededOpen() {
        streamRerequest.openLostStream()
    }

    private func makeStreamRerequest() -> StreamRerequest {
        func request(_ command: [Any]) -> (TimeInterval, @escaping ([String: Any]) -> Void) -> StreamRerequestCancellable? {
            return { [weak self] timeout, completion in
                guard let self = self else { return nil }
                let jsonRPC: [String: Any] = ["id": 1, "method": "slim.request",
                                              "params": [self.settings.playerMACAddress, command]]
                return self.sendJSONRPCCommandDirect(jsonRPC, timeout: timeout) { reply in
                    DispatchQueue.main.async { completion(reply) }
                }
            }
        }
        return StreamRerequest(environment: StreamRerequest.Environment(
            origin: { [unowned self] in
                StreamRerequest.Origin(connectionEpoch: self.streamConnectionEpoch,
                                       streamCommands: self.streamCommandSerial,
                                       server: self.settings.buildURLString(path: "/jsonrpc.js"))
            },
            conditions: { [unowned self] in
                StreamRerequest.Conditions(
                    connectionLive: self.connectionIsLive,
                    playingCopies: self.decodingCopy != nil || self.playingCopy != nil || self.lifeboatActive
                        || self.copiesOverDeadCommands,
                    inSyncGroup: self.syncGroupID != nil,
                    recovering: self.isRecoveryInProgress || self.silentRecoveryOwnsMute
                        || self.audioManager.isSilentRecoveryMuted || self.lifeboatRestartMuted)
            },
            requestStatus: request(["status", "-", 1, "tags:"]),
            requestRestart: request(["time", "+0"]),
            reportFailedOpen: { [weak self] in self?.sendTrackDecodeError() },
            after: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }))
    }

    // MARK: - Server identity (bd 92bz.3)

    /// The connection as it is now: what a probe reply and a stored identity
    /// are compared with. nil when Settings name another server than the
    /// socket was opened to (and before the first connection attempt).
    var serverConnectionToken: ServerIdentityProbe.Token? {
        ServerIdentityProbe.Token.current(
            connectionEpoch: streamConnectionEpoch, socket: client.socketServer,
            settings: ServerIdentityProbe.Target(host: settings.activeServerHost, webPort: settings.activeServerWebPort,
                                                 slimProtoPort: settings.activeServerSlimProtoPort,
                                                 webUseHTTPS: settings.activeServerWebUseHTTPS))
    }

    /// The LMS on the current connection, once it has answered `serverstatus`
    /// on this connection and listed our player as connected. nil before that,
    /// after a disconnect or a change of server, and when the server could not
    /// be asked (password without a login, no answer).
    var verifiedServerIdentity: ServerIdentity? {
        guard let found = connectionIdentity, found.verified, found.token == serverConnectionToken else { return nil }
        return found.identity
    }

    /// The identity the current connection's web port answered with, verified
    /// or not (not verified: the server does not list our player as connected).
    var currentConnectionIdentity: ConnectionIdentity? {
        guard let found = connectionIdentity, found.token == serverConnectionToken else { return nil }
        return found
    }

    private func makeServerIdentityProbe() -> ServerIdentityProbe {
        ServerIdentityProbe(environment: ServerIdentityProbe.Environment(
            token: { [unowned self] in self.serverConnectionToken },
            playerMAC: { [unowned self] in self.settings.playerMACAddress },
            send: { [weak self] token, timeout, completion in
                self?.sendServerIdentityRequest(to: token, timeout: timeout, completion: completion)
            },
            schedule: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) },
            deliver: { [weak self] token, outcome in self?.applyServerIdentity(outcome, for: token) },
            observe: { [weak self] token, identity in self?.serverIdentityObserved(identity, for: token) }))
    }

    /// `serverstatus 0 999` to the token's server, which is the one Settings
    /// name (checked here again, so the login and the session are its own).
    /// Its own request (not sendJSONRPCCommandDirect): the HTTP status and
    /// the answering URL are needed, and a probe must not count for or
    /// against the command channel's health.
    private func sendServerIdentityRequest(to token: ServerIdentityProbe.Token, timeout: TimeInterval,
                                           completion: @escaping (ServerIdentityProbe.Transport) -> Void) -> ServerIdentityProbeCancellable? {
        let jsonRPC: [String: Any] = ["id": 1, "method": "slim.request", "params": ["", ServerIdentityProbe.command]]
        guard token == serverConnectionToken,
              let url = URL(string: LMSConnections.buildURLString(useHTTPS: token.target.webUseHTTPS, host: token.endpoint.host,
                                                                  port: token.endpoint.webPort, path: "/jsonrpc.js")),
              let body = try? JSONSerialization.data(withJSONObject: jsonRPC) else {
            DispatchQueue.main.async { completion(ServerIdentityProbe.Transport(statusCode: nil, json: nil)) }
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(settings.customUserAgent, forHTTPHeaderField: "User-Agent")
        if let authHeader = settings.generateAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body
        request.timeoutInterval = timeout
        let task = URLSession.lms.dataTask(with: request) { data, response, _ in
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let redirected = response != nil && !ServerIdentityProbe.sameOrigin(asked: url, answered: response?.url)
            DispatchQueue.main.async {
                completion(ServerIdentityProbe.Transport(statusCode: statusCode, json: json, redirected: redirected))
            }
        }
        task.resume()
        return task
    }

    /// The probe's result for the current connection.
    private func applyServerIdentity(_ outcome: ServerIdentityProbe.Outcome, for token: ServerIdentityProbe.Token) {
        guard token == serverConnectionToken else { return }  // the probe checked; a second look costs nothing
        switch outcome {
        case .identified(let reply):
            connectionIdentity = ConnectionIdentity(token: token, identity: reply.identity, verified: reply.verified)
            defer { savedCopiesIdentityResolved(verified: reply.verified) }
            noteServerAnswered(reply.identity, for: token)
            guard reply.verified else {
                // The address is not recorded as this LMS: the SlimProto port may lead elsewhere.
                if case .pending = serverVerification { serverVerification = .failed(answered: reply.identity) }
                os_log(.default, log: logger,
                       "🪪 Server identity %{public}s at %{public}s NOT verified - our player is %{public}s there (connection %d)",
                       reply.identity.logDescription, token.endpoint.logDescription,
                       reply.player == .notListed ? "not listed" : "listed, not connected", token.connectionEpoch)
                return
            }
            // Which server supplied a stream that arrived on this connection (or will).
            verifiedOnEpoch = verifiedOnEpoch.filter { $0.key == streamArrivedOnEpoch }
            verifiedOnEpoch[token.connectionEpoch] = reply.identity
            recordVerified(reply.identity, for: token)
        case .unknown(let why):
            connectionIdentity = nil
            // What the web port answered as earlier on this connection
            // stands: a later request that fails (a 401 once the phone is
            // locked, a timeout) says nothing new about which LMS this is.
            switch serverVerification {
            case .verified, .conflict: break
            default: serverVerification = .failed(answered: serverVerification.answered)
            }
            savedCopiesIdentityResolved(verified: false)
            os_log(.default, log: logger, "🪪 Server identity unknown at %{public}s - %{public}s (connection %d)",
                   token.endpoint.logDescription, why == .unauthorized ? "the server asks for a login (401)" : "no usable answer",
                   token.connectionEpoch)
        }
        dropRecoveryTargetsOfAnotherServer()
        resumeSilentlyIfTheServerIsKnownNow()
    }

    /// The web port of the current connection's server answered as
    /// `identity`, listing our player or not. That is the LMS the saved
    /// position is read from (`status`) and applied to (`playlist jump`):
    /// both go to the web port, and SlimProto carries no identity. So this
    /// is the session's owner from here, and RecoveryStore decides by it.
    /// Whether the address is RECORDED as this LMS is a separate matter
    /// (`recordVerified`).
    private func noteServerAnswered(_ identity: ServerIdentity, for token: ServerIdentityProbe.Token) {
        recoverySession.verified(identity, at: token.endpoint)
        if serverIdentityStore.noteAnswer(identity, at: token.endpoint) {
            if serverVerification != .conflict(identity) {
                os_log(.default, log: logger,
                       "🪪 %{public}s answers as server %{public}s, not the one recorded for it (%{public}s) - what was saved for that one is not used here (connection %d)",
                       token.endpoint.logDescription, identity.logDescription,
                       serverIdentityStore.identity(for: token.endpoint)?.logDescription ?? "?", token.connectionEpoch)
            }
            serverVerification = .conflict(identity)
        } else if case .pending = serverVerification {
            serverVerification = .pending(answered: identity)
        }
    }

    /// The LMS at the token's address lists our player as connected. That
    /// is not proof of THIS socket: LMS goes on listing a player for up to
    /// ~20 s after its connection died silently, and a second device with
    /// our MAC is listed as well. For an address with no record, or the
    /// record of this same LMS, nothing rests on the difference: it is
    /// recorded now. An address recorded as ANOTHER LMS is only recorded
    /// anew after a second listing `staleListingWindow` later on the same
    /// connection; until then the address stays in conflict (trusted for
    /// nobody without an answer).
    private func recordVerified(_ identity: ServerIdentity, for token: ServerIdentityProbe.Token) {
        let recorded = serverIdentityStore.identity(for: token.endpoint)
        if let recorded = recorded, recorded != identity {
            if let first = changedAddressListing, first.token == token, first.identity == identity {
                guard Date().timeIntervalSince(first.at) >= Self.staleListingWindow else { return }
                // Listed twice, the stale window apart: recorded below.
            } else {
                changedAddressListing = (token, identity, Date())
                os_log(.default, log: logger,
                       "🪪 Server identity %{public}s at %{public}s lists our player, but the address is recorded as %{public}s - asking again in %.0fs before recording it (connection %d)",
                       identity.logDescription, token.endpoint.logDescription, recorded.logDescription,
                       Self.staleListingWindow, token.connectionEpoch)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.staleListingWindow) { [weak self] in
                    guard let self = self, token == self.serverConnectionToken,
                          self.changedAddressListing?.token == token else { return }
                    self.serverIdentityProbe.start()
                }
                return
            }
        }
        changedAddressListing = nil
        var configured: Set<ServerEndpoint> = [token.endpoint]
        failoverTargets.filter { !$0.endpoint.host.isEmpty }.forEach { configured.insert($0.endpoint) }
        let alias: String
        switch serverIdentityStore.record(identity, for: token.endpoint, keeping: configured) {
        case .new: alias = "new address"
        case .unchanged: alias = "known address"
        case .changed(let old): alias = "address was \(old.logDescription)"
        }
        serverVerification = .verified(identity)
        os_log(.default, log: logger,
               "🪪 Server identity %{public}s at %{public}s verified - our player is connected (%{public}s, connection %d)",
               identity.logDescription, token.endpoint.logDescription, alias, token.connectionEpoch)
    }

    /// The identity request gave up on this connection (a 401 while the
    /// phone was locked, no answer, our player not listed): one more round,
    /// at most every `identityReprobeInterval`, on a connection that is
    /// still live. Asked when something needs the answer: a download plan
    /// (`reprobeServerIdentityIfDue`) or a recovery about to use the saved
    /// position.
    private func askServerIdentityAgainIfDue(after interval: TimeInterval = SlimProtoCoordinator.identityReprobeInterval) {
        guard let ended = identityProbeEndedAt, Date().timeIntervalSince(ended) >= interval,
              serverConnectionToken != nil, verifiedServerIdentity == nil, connectionIsLive,
              serverSpokeOnThisConnection else { return }
        identityProbeEndedAt = nil
        serverVerification = .pending(answered: serverVerification.answered)
        identityAskedAt = Date()
        os_log(.default, log: logger, "🪪 Server identity asked again on this connection")
        serverIdentityProbe.start()
    }

    // MARK: - Saved copies and the server's identity (bd 92bz.3, part 3 of 4)

    /// The active server in Settings as a connection addresses it; nil with none set.
    private var settingsTarget: ServerIdentityProbe.Target? {
        let host = settings.activeServerHost
        guard !host.isEmpty else { return nil }
        return ServerIdentityProbe.Target(host: host, webPort: settings.activeServerWebPort,
                                          slimProtoPort: settings.activeServerSlimProtoPort,
                                          webUseHTTPS: settings.activeServerWebUseHTTPS)
    }

    /// The socket was opened to another address (host, either port, http or
    /// https) than Settings name now. The server's identity is only asked,
    /// and copies only downloaded, on a connection to the server in
    /// Settings: after an edit of any of these the connection is replaced.
    var connectionIsToAnotherAddressThanSettings: Bool {
        guard let socket = client.socketServer else { return false }
        return socket != settingsTarget
    }

    /// What the saved copies need to know about the server now. The cache
    /// (LifeboatCache) asks before every use and exposes one LMS's copies:
    /// the rule is `LifeboatCache.Connection.resolve`.
    var lifeboatConnection: LifeboatCache.Connection {
        var configured: Set<ServerEndpoint> = []
        if !settings.serverHost.isEmpty {
            configured.insert(ServerEndpoint(host: settings.serverHost, webPort: settings.serverWebPort))
        }
        if settings.isBackupServerEnabled, !settings.backupServerHost.isEmpty {
            configured.insert(ServerEndpoint(host: settings.backupServerHost, webPort: settings.backupServerWebPort))
        }
        // `verifiedServerIdentity` is for the current token: this socket was
        // opened to the server Settings still name.
        let verified = currentConnectionIdentity.flatMap { found in
            found.verified ? LifeboatCache.Connection.Verified(identity: found.identity,
                                                               connectionEpoch: found.token.connectionEpoch) : nil
        }
        return .resolve(settings: copiesSettingsTarget, session: copiesSession, verified: verified, configured: configured)
    }

    /// The server in Settings as the saved copies see it. Automatic failover
    /// moves Settings to the other server before anything has connected
    /// there: until a socket is established, that is an attempt, and the
    /// copies stay those of the server Settings named before it (paused
    /// when the connection was lost, they must still play). The user's own
    /// switch to the other server, or an edit of a server's address, is
    /// taken at once.
    private var copiesSettingsTarget: ServerIdentityProbe.Target? {
        guard let pending = failoverPending else { return settingsTarget }
        // Both addresses as they were: an edit of either (the one that
        // supplied the copies too, while Settings name the other) ends it.
        guard pending.configured == failoverTargets, pending.userSwitches == settings.userServerSwitches else {
            failoverPending = nil
            return settingsTarget
        }
        return pending.from
    }

    /// The primary and the backup as Settings have them.
    private var failoverTargets: [ServerIdentityProbe.Target] {
        [ServerIdentityProbe.Target(host: settings.serverHost, webPort: settings.serverWebPort,
                                    slimProtoPort: settings.serverSlimProtoPort, webUseHTTPS: settings.serverWebUseHTTPS),
         ServerIdentityProbe.Target(host: settings.backupServerHost, webPort: settings.backupServerWebPort,
                                    slimProtoPort: settings.backupServerSlimProtoPort,
                                    webUseHTTPS: settings.backupServerWebUseHTTPS)]
    }

    /// Automatic failover is about to move Settings to the other server (no connection is up).
    private func noteAutomaticFailover() {
        guard failoverPending == nil, let from = settingsTarget else { return }
        failoverPending = (from, failoverTargets, settings.userServerSwitches)
    }

    /// The server that supplied LMS's current stream, if it was verified on
    /// the connection the stream arrived on.
    private var streamOwner: ServerIdentity? {
        streamArrivedOnEpoch.flatMap { verifiedOnEpoch[$0] }
    }

    /// LMS's current stream came from the server whose copies are exposed:
    /// only then may a copy continue it or follow it. A stream from a
    /// connection that was never verified (another LMS may answer at the
    /// address now) is continued by nothing.
    private var streamIsFromCopiesServer: Bool {
        guard let server = lifeboat.server else { return false }
        return streamOwner == server
    }

    /// The push stream holds a copy's audio (playing, or paused by a stop):
    /// free it, so no unpause plays it.
    private func freeBufferedCopyAudio() {
        guard copyOwnership.bufferedOwner != nil else { return }
        audioManager.stopPushStreamPlayback()
        copyOwnership.bufferReleased()
    }

    /// The LMS whose saved copies are exposed now (nil: none).
    var savedCopiesServer: ServerIdentity? { lifeboat.server }

    /// The web port of the current connection's server answered as
    /// `identity` (any usable reply of the probe, verified or not).
    private func serverIdentityObserved(_ identity: ServerIdentity, for token: ServerIdentityProbe.Token) {
        guard token == serverConnectionToken else { return }
        noteServerAnswered(identity, for: token)
        dropRecoveryTargetsOfAnotherServer()
        lifeboat.noteObserved(identity, at: token.endpoint)
        stopStaleCopies()
        resumeSilentlyIfTheServerIsKnownNow()
    }

    /// Takes in where the connection is now, and stops at once what the
    /// change left playing of another server's copies.
    private func followSavedCopiesServer() {
        _ = lifeboat.server
        stopStaleCopies()
    }

    /// The probe of this connection ended. Verified: the copies' plan and
    /// downloads, which waited for it, start. Not verified: asked again
    /// later, while a plan waits (`reprobeServerIdentityIfDue`).
    private func savedCopiesIdentityResolved(verified: Bool) {
        followSavedCopiesServer()  // the cache takes the result in now
        guard verified else {
            identityProbeEndedAt = Date()
            return
        }
        identityProbeEndedAt = nil
        lifeboatPlanAt = nil
        scheduleLifeboatPlan(after: 0)
    }

    /// The probe gave up on this connection (a 401 while the phone was
    /// locked, our player not listed yet) and a download plan waits for the
    /// server's identity: one more round of the probe, at most every
    /// `identityReprobeInterval`, on a connection that is still live.
    private func reprobeServerIdentityIfDue() {
        askServerIdentityAgainIfDue()
    }

    /// The cache exposes another server's copies than a moment ago, or none:
    /// Settings name another server, or the LMS at this address is not the
    /// one the copies came from. A copy of the server before must not go on
    /// playing or be taken for this server's song. The cache calls this
    /// while it answers a call of ours, so here the copy in use is only
    /// marked (from now on no result that comes back for it is acted on:
    /// `copyOwnership`). It is stopped by `stopStaleCopies`: at once where
    /// the coordinator itself took the change in (`followSavedCopiesServer`),
    /// before any other copy or stream starts, and otherwise in the next
    /// turn of the main queue.
    func savedCopiesServerChanged(to server: ServerIdentity?) {
        copyOwnership.serverChanged(to: server,
                                    copyInUse: lifeboatActive || decodingCopy != nil || playingCopy != nil,
                                    offlineState: lifeboatUsed || lifeboatPausedLocally)
        guard copyOwnership.stale != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.stopStaleCopies() }
    }

    /// Stops what `savedCopiesServerChanged` marked, once. Whatever started
    /// since is not touched: every start of a copy or a stream settles this
    /// first, so there is nothing left to stop by then.
    func stopStaleCopies() {
        guard let stale = copyOwnership.settle() else { return }
        os_log(.default, log: logger, "🛟 The saved copies in use are another server's than the one in Settings or on this connection - stopping them, following the server")
        if stale.audio {
            // stop() only pauses the push stream, and a paused stream is
            // resumed by the next unpause: free it, so nothing of the other
            // server's song is left to play (as endSessionForReset does).
            audioManager.stop()
            audioManager.stopPushStreamPlayback()
            decodingCopy = nil
            playingCopy = nil
            copyDecodeEndHeld = false
            expectingGaplessTransition = false  // nothing to queue the next song behind
            // A strm 's' being decided as "next song" has nothing to follow either.
            if copyDecisionPending { drainedDuringCopyDecision = true }
        }
        // Our jumps to the copy's song are not answered by a handback any more.
        expectedHandbacks = []
        handbackCandidate = nil
        handbackStopDeferred = false
        // A strm 's' being decided is left to its status reply: it finds no
        // copy of this server and streams.
        abandonLifeboat(stopLocal: false)
    }

    /// A copy of the exposed server starts decoding or playing: what a
    /// change of server left is stopped first, and the copy is this
    /// server's from here. nil: no server's copies are exposed.
    private func claimCopy() -> CopyOwnership.Claim? {
        let server = lifeboat.server
        stopStaleCopies()
        return server.map { copyOwnership.started(for: $0) }
    }

    /// Send STMu when the output buffer drains after a natural decode completion —
    /// squeezelite's output-underrun signal (slimproto.c:716). The server maps it
    /// to its Stopped event: end-of-playlist → clean stop (strm 'q'); next track
    /// still being prepared → plays it when ready. bd LMS_StreamTest-nzj
    func sendPlaybackComplete() {
        if decodeEndHeld {
            drainHeld = true
            os_log(.info, log: logger, "📬 Output drained after a held decode end - holding STMu too")
            return
        }
        // The link died in the 10 s before the decode ended, so the STMd went out
        // as if online and LMS's next strm never came (bd sqat): with the server
        // unreachable and the next song's copy on disk, play it from the start
        // instead of holding the STMu in silence until the reconnect (which then
        // moves LMS to us, as after any copy played offline). Fresh, not gapless:
        // queued onto the drained push stream its boundary never fires (rig O22).
        if !linkUsable, lifeboatEnabled, !lifeboatActive,
           let index = decodingCopy?.index ?? RecoveryStore.shared.index().value,
           startCopyAfterDrain(index: index + 1) {
            return
        }
        os_log(.info, log: logger, "🏁 Playback complete (output drained) - sending STMu to server")
        sendPlaybackEvent("STMu")
        // An STMd lost on a one-way link is not sent again (LMS's frames kept
        // arriving, so it looked delivered): LMS then has no next track (bd v4bu).
        // A strm since the STMd is the next song on its way, however slowly.
        if linkUsable, (lastServerStreamStartAt ?? .distantPast) < (decodeEndSentAt ?? .distantPast),
           let index = RecoveryStore.shared.index().value {
            let track = lifeboat.track(at: index)
            confirmLMSMovedOn(fromIndex: index, id: track?.id, duration: track?.duration)
        }
        // Nothing is left to play out: the next strm starts fresh. Queued
        // "gaplessly" onto a drained push stream its boundary never fires, so
        // no STMs goes out and LMS stays on the old track (rig O22).
        expectingGaplessTransition = false
        if copyDecisionPending { drainedDuringCopyDecision = true }  // the strm already came; its start is fresh
    }

    /// Send STMs message when playback reaches track boundary (like squeezelite output.track_started)
    /// This keeps Material UI in sync with actual audio playback
    func sendTrackStarted() {
        let timestamp = Date()
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 🎯🎯🎯 SENDING STMs TO SERVER - Material UI should update NOW")
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 Timestamp: %{public}s", timestamp.description)
        syncControllerReset(reason: "sendTrackStarted/STMs")
        playingCopy = decodingCopy
        statElapsedOffset = 0

        // UNIFIED RECOVERY: Increment track index on boundary (LMS_StreamTest-6lb)
        // This works even when disconnected - ensures our local index tracks gapless transitions
        bumpRecoveryIndexAtBoundary()

        // CRITICAL FIX: Reset SimpleTimeTracker to 0 when new track starts
        // This ensures lock screen shows 0:00 for the new track, not stale time from previous track
        simpleTimeTracker.updateFromServer(time: 0.0, duration: 0.0, playing: true)
        clockIsThisServers()   // a track that starts here is this server's
        os_log(.info, log: logger, "[BOUNDARY-DRIFT] 🔄 Reset SimpleTimeTracker to 0.0 for new track start")

        if lifeboatActive || !linkUsable, let index = RecoveryStore.shared.index().value,
           let track = lifeboat.track(at: index) {
            // Offline: LMS can't tell us what's playing.
            audioManager.updateTrackMetadata(title: track.title, artist: track.artist, album: track.album,
                                             artworkURL: lifeboat.artworkURL(forIndex: index)?.absoluteString,
                                             duration: track.duration)
            os_log(.info, log: logger, "🛟 Now playing the downloaded copy of track %d: %{public}s", index, track.title)
        } else {
            scheduleLifeboatPlan(after: 2)
        }

        // Like squeezelite output.c:155 - output.track_started = true → send STMs
        // This updates Material to show the track that's NOW PLAYING (not just queued)
        sendPlaybackEvent("STMs")
        // The copy queued behind the last song plays now: its STMd may go.
        releaseHeldCopyDecodeEnd()

        // CRITICAL FIX: Delay metadata fetch to avoid race condition with server
        // Server needs time to process STMs before we query metadata, otherwise it may
        // return stale data (previous track) if metadata query arrives before STMs
        os_log(.info, log: logger, "[BOUNDARY-DRIFT] 🔄 Delaying metadata fetch 500ms to let server process STMs first")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            os_log(.info, log: self.logger, "[BOUNDARY-DRIFT] 🔄 Now fetching metadata after STMs processing delay")
            self.fetchCurrentTrackMetadata()
        }

        os_log(.error, log: logger, "[BOUNDARY-DRIFT] ✅ STMs sent + time reset + metadata refresh scheduled - lock screen should update in 500ms")
    }

    /// Send STMl (buffer loaded) status to server
    /// This signals that buffer has reached threshold and player is ready for synchronized start
    func sendBufferLoaded() {
        os_log(.info, log: logger, "📊 Sending STMl (buffer loaded) to server")
        // Like squeezelite: buffer reaches threshold → send STMl
        // This allows server to check if ALL players are ready and transition from WAITING_TO_SYNC
        client.sendStatus("STMl")
    }

    func getCurrentAudioTime() -> Double {
        // IMPORTANT: This is for SlimProto status reporting - use AudioPlayer time
        // AudioPlayer time resets to 0 for new tracks, which is what SlimProto expects
        // For recovery operations, use getCurrentInterpolatedTime() instead
        return Self.statElapsed(decoderSeconds: audioManager.getAudioPlayerTimeForFallback(),
                                startOffset: statElapsedOffset, deciding: reportZeroElapsedWhileDeciding)
    }

    /// STAT elapsed: relative to the strm's start (LMS adds the start offset,
    /// StreamingController playingSongElapsed). 0 while we ask LMS about a new
    /// strm; after a handback the copy's song time minus the strm's start offset.
    static func statElapsed(decoderSeconds: Double, startOffset: Double, deciding: Bool) -> Double {
        deciding ? 0 : max(0, decoderSeconds - startOffset)
    }

    /// A copy's decode end waits while the song before it still plays (online):
    /// STMd then would queue a second song behind the playing one.
    static func holdsCopyDecodeEnd(live: Bool, decodingCopy: Bool, decodingAhead: Bool) -> Bool {
        live && decodingCopy && decodingAhead
    }

    /// Real STAT buffer/byte telemetry for status packets (bd LMS_StreamTest-433.4.3).
    func getStatTelemetry() -> SlimProtoStatTelemetry {
        return audioManager.statTelemetry()
    }

    func hasActiveStream() -> Bool {
        // A strm 's' being decided has no decoder yet: a 'u' meanwhile is a
        // plain resume, not a lost stream to recover.
        if copyDecisionPending { return true }
        // Check if we have an active BASS stream (not stale after reconnect)
        // This includes both URL streams (audioPlayer) and push streams (streamDecoder)
        let playerState = audioManager.getPlayerState()
        let hasPushStream = audioManager.hasPushStream()
        return playerState != "No Stream" || hasPushStream
    }

    func didReceiveStatusRequest() {
        // Bookkeeping only. The command handler owns the protocol reply — it
        // sends STMt/STMp WITH the server-timestamp echo (LMS uses the echo
        // for playPoint/RTT in sync groups). Sending a second, timestamp-less
        // STAT from here doubled STAT volume and perturbed the sync math.
        // bd LMS_StreamTest-433.3.3
        connectionManager.recordHeartbeatResponse()
        if rebufferPausedByServer, lastRebufferTelemetryLog.map({ Date().timeIntervalSince($0) >= 2 }) ?? true {
            // What LMS's rebuffer check (Player.pm _buffering) sees in our STATs.
            let t = audioManager.statTelemetry()
            lastRebufferTelemetryLog = Date()
            os_log(.default, log: logger, "📉 Rebuffering: %llu KB downloaded ahead of the decoder, %llu KB of audio queued for output",
                   t.streamBufferedBytes / 1024, t.outputBufferedBytes / 1024)
        }
    }
    
    
}

// MARK: - Material-Style Time Tracking (Simplified)
extension SlimProtoCoordinator {

    // MARK: - Player Synchronization: Jiffies Epoch Tracking

    /// Track jiffies epoch for player synchronization (multi-room audio)
    /// This maintains agreement on time base between player and server for synchronized playback
    private func trackJiffiesEpoch(jiffies: UInt32, serverTimestamp: TimeInterval) {
        // Convert jiffies (milliseconds) to seconds for comparison with server time
        let jiffiesTime = Double(jiffies) / 1000.0

        // Calculate offset between server time and local jiffies time
        let offset = serverTimestamp - jiffiesTime

        // Adjust epoch if we get a better estimate or handle wrap-around
        // Update if offset is significantly different (>50s) or if this is first measurement
        if jiffiesEpoch == 0 || offset < jiffiesEpoch || offset - jiffiesEpoch > 50 {
            jiffiesEpoch = offset
            os_log(.info, log: logger, "🔄 Jiffies epoch updated: %.3f (server: %.3f, jiffies: %.3f)",
                   jiffiesEpoch, serverTimestamp, jiffiesTime)
        }

        // Track drift for sync corrections (like squeezelite)
        let drift = offset - jiffiesEpoch
        jiffiesOffsetList.insert(drift, at: 0)

        // Keep only last 8 measurements for drift calculation
        if jiffiesOffsetList.count > 8 {
            jiffiesOffsetList.removeLast()
        }

        // Log drift if significant (for debugging sync issues)
        if abs(drift) > 0.010 {  // Log if drift > 10ms
            os_log(.debug, log: logger, "📊 Sync drift: %.3f ms (offset: %.3f, epoch: %.3f)",
                   drift * 1000, offset, jiffiesEpoch)
        }
    }

    /// Get current jiffies (milliseconds since app start)
    /// This is the player's local timer that gets synchronized with server
    private func gettime_ms() -> UInt32 {
        // The same clock as the STAT jiffies (monotonic, doesn't change with clock adjustments)
        // Wraps at UInt32.max (~49.7 days) like squeezelite's gettime_ms —
        // trackJiffiesEpoch re-syncs the epoch after a wrap
        return SlimProtoClient.appJiffies()
    }

    // MARK: - Sync Group Persistence

    /// Parse the sync-group ID out of a serv payload. Real LMS layout
    /// (slimserver/Slim/Control/Commands.pm:312): `pack 'NA10'` = 4-byte server
    /// IP + 10 ASCII digits when the player is in a sync group, or `pack 'N'` =
    /// bare 4-byte IP when not. (The old parser expected an invented
    /// IP+HTTP-port+CLI-port+group layout ≥18 bytes that never matched, so the
    /// group was never saved. bd LMS_StreamTest-433.4.2)
    /// Returns nil when there is no group; "0000000000" is the unset pref.
    static func syncGroup(fromServPayload payload: Data) -> String? {
        guard payload.count >= 14 else { return nil }
        let idData = payload.subdata(in: 4..<14)
        guard let id = String(data: idData, encoding: .ascii),
              id.count == 10,
              id.allSatisfy({ $0.isNumber }),
              id != "0000000000" else { return nil }
        return id
    }

    /// Parse serv packet and extract sync group ID for multi-room persistence
    private func handleServPacket(_ payload: Data) {
        guard payload.count >= 4 else {
            os_log(.error, log: logger, "⚠️ serv packet too short: %d bytes (expected >= 4)", payload.count)
            return
        }

        if let group = Self.syncGroup(fromServPayload: payload) {
            os_log(.info, log: logger, "🔗 Sync group ID received: %{public}s", group)
            syncGroupID = group
            settings.saveSyncGroupID(group)
        } else {
            // No sync group - clear stored value
            os_log(.info, log: logger, "🔗 No sync group (player not synced)")
            syncGroupID = nil
            settings.clearSyncGroupID()
        }
    }

    /// Update current server time from actual server responses (Material-style approach)
    func updateServerTime(position: Double, duration: Double = 0.0, isPlaying: Bool) {
        // SIMPLIFIED: Update SimpleTimeTracker with Material-style approach
        simpleTimeTracker.updateFromServer(time: position, duration: duration, playing: isPlaying)

        // Update NowPlayingManager with fresh server time
        audioManager.getNowPlayingManager().updateFromSlimProto(
            currentTime: position,
            duration: duration > 0 ? duration : simpleTimeTracker.getTrackDuration(),
            isPlaying: isPlaying
        )

        // Too spammy - uncomment only for debugging server time sync
        // os_log(.debug, log: logger, "📍 Updated server time: %.2f (playing: %{public}s) [Material-style]",
        //        position, isPlaying ? "YES" : "NO")
    }
    
    /// The server a status poll is sent to and its reply is checked against.
    /// The string the URL is built from, never URL.absoluteString: Foundation
    /// rewrites it (müsik.example → punycode, the % of an IPv6 zone → %25), and
    /// a stamp that never matches drops every reply.
    private var statusPollServer: String {
        settings.buildURLString(path: "/jsonrpc.js")
    }

    /// Fetch actual server time via JSON-RPC (not audio player time)
    func fetchServerTime() {
        guard !settings.activeServerHost.isEmpty else {
            os_log(.debug, log: logger, "⏱️ fetchServerTime: No active server host")
            return
        }

        // Too spammy - removed, throttled log added to parseServerTimeResponse instead

        let playerID = settings.playerMACAddress
        let jsonRPC = [
            "id": 1,
            "method": "slim.request",
            "params": [
                playerID,
                ["status", "-", "1", "tags:u,d,t,K,c,V"]
            ]
        ] as [String : Any]
        
        guard let jsonData = try? JSONSerialization.data(withJSONObject: jsonRPC) else {
            return
        }
        
        let pollServer = statusPollServer
        guard let url = URL(string: pollServer) else {
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(settings.customUserAgent, forHTTPHeaderField: "User-Agent")

        // Add HTTP Basic Authentication if configured
        if let authHeader = settings.generateAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            os_log(.debug, log: logger, "🔐 Added auth to JSON-RPC request (user: %{public}s)", settings.activeServerUsername)
        }

        request.httpBody = jsonData
        request.timeoutInterval = 5.0
        
        let started = Date()
        let stamp = statusPollGate.stamp(server: pollServer, connection: lastConnectedAt)
        URLSession.lms.dataTask(with: request) { [weak self] data, response, error in
            self?.noteCommandResult(started: started, response: response, error: error)
            DispatchQueue.main.async {
                self?.parseServerTimeResponse(data: data, error: error, stamp: stamp)
            }
        }.resume()
    }
    
    /// Parse JSON-RPC response to extract real server time
    private func parseServerTimeResponse(data: Data?, error: Error?, stamp: StatusPollGate.Stamp) {
        guard let data = data, error == nil else {
            if let error = error {
                os_log(.error, log: logger, "⏱️ Server time fetch FAILED: %{public}s", error.localizedDescription)
            } else {
                os_log(.error, log: logger, "⏱️ Server time fetch FAILED: No data received")
            }
            return
        }

        // Too spammy - uncomment only for debugging server time responses
        // os_log(.debug, log: logger, "⏱️ Server time response received, parsing...")

        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = json["result"] as? [String: Any] else {
                os_log(.error, log: logger, "⏱️ Server time parse FAILED: Invalid JSON structure")
                return
            }

            // Polls overlap (3 s apart, 5 s timeout): a late reply must not put an
            // older time over a newer one, nor one from another server or connection.
            guard statusPollGate.admit(stamp, server: statusPollServer,
                                       connection: lastConnectedAt) else {
                os_log(.info, log: logger, "⏱️ Dropping stale server-time poll reply (seq %d)", stamp.seq)
                return
            }
            
            noteQueueTimestamp(result)
            #if os(tvOS)
            NotificationCenter.default.post(name: .lmsPlayerStatusPolled, object: self, userInfo: ["result": result])
            #endif

            // Extract REAL server time from server response
            let serverTime = result["time"] as? Double ?? 0.0
            let duration = result["duration"] as? Double ?? 0.0
            let mode = result["mode"] as? String ?? "stop"
            // Rebuffering: LMS says "play" while nothing sounds; keep the clock still.
            let isPlaying = (mode == "play") && !rebufferPausedByServer

            if UserPausePolicy.resendsOnPoll(pendingSince: userPausePendingSince, now: Date(), serverMode: mode,
                                             minimumAge: 4, resends: userPausePollResends,
                                             maxResends: Self.maxUserPauseResends) {
                userPausePollResends += 1
                os_log(.default, log: logger, "⏸️ User pause: LMS still playing - sending the pause again (%d/%d)",
                       userPausePollResends, Self.maxUserPauseResends)
                sendJSONRPCCommand("pause")
            }
            if userPausePendingSince != nil {
                // The phone is paused where the user pressed; LMS's running clock is not ours yet.
                os_log(.info, log: logger, "⏱️ Ignoring server-time poll while the user's pause awaits LMS (server=%.2f)", serverTime)
                return
            }

            // During a playlist-jump recovery the server's reported time is
            // poisoned by our own stale STATs (startOffset + dead stream's
            // elapsed). The tracker was seeded with the true resume position
            // when the jump was issued — hold it until the window closes.
            if serverTimeUpdatesSuppressed() {
                os_log(.info, log: logger, "⏱️ Ignoring server-time poll during recovery window (server=%.2f)", serverTime)
                return
            }

            // A player LMS has marked disconnected has a frozen time (where the
            // outage began) while our buffer plays on. Taking it would rewind
            // the tracker, and a recovery would jump back to it.
            if lifeboatUsed || outageHoldActive {
                // Through an outage our tracker is the truth (frozen where the
                // audio stopped, or following local audio) until playback from
                // the server resumes and ends the hold. Right after a reconnect
                // LMS's time is our drained stream's 0 (rig O4) or stale (O9:
                // 260s replaced our paused 42.8s), and a recovery would jump there.
                os_log(.info, log: logger, "⏱️ Ignoring server-time poll during the outage (server=%.2f)", serverTime)
                return
            }
            if Self.statusPlayerConnected(result) != true {
                os_log(.info, log: logger, "⏱️ Ignoring server-time poll: LMS has us disconnected (frozen time %.2f)", serverTime)
                return
            }
            // Neither the clock nor the saved track: a save meanwhile would
            // put this time against that target's track (review round 4, F1).
            if savedTargetAwaitsRecovery {
                os_log(.info, log: logger, "⏱️ Ignoring server-time poll: the saved position waits for its recovery (server=%.2f)", serverTime)
                return
            }

            // Track jiffies epoch for player synchronization
            // Get current local jiffies (milliseconds since app start)
            let currentJiffies = gettime_ms()
            // Update epoch tracking with server timestamp and local jiffies
            trackJiffiesEpoch(jiffies: currentJiffies, serverTimestamp: serverTime)

            // A live stream has no length, and every duration store keeps its
            // last positive value when told 0, so the previous song's length
            // stayed on the lock screen and in CarPlay (GH #96).
            if Self.statusIsLiveStream(result) {
                if simpleTimeTracker.getTrackDuration() > 0 {
                    os_log(.default, log: logger, "⏱️ Live stream: dropping the previous song's duration (%.0fs)",
                           simpleTimeTracker.getTrackDuration())
                }
                simpleTimeTracker.clearTrackDuration()
                audioManager.clearTrackDuration()
                // A station queued behind a song: the title poll was started
                // while the song still played, saw its duration and stopped.
                if isPlaying && metadataRefreshTimer == nil {
                    os_log(.default, log: logger, "🔄 Live stream without a title poll - starting it")
                    startRadioMetadataRefreshTimer()
                }
            }

            // The time is the session's server's; the audio is still the
            // server's before (its song plays on after the switch).
            guard playbackOwnerIfNotTheSessions == nil else {
                os_log(.info, log: logger, "⏱️ Ignoring server-time poll: the song playing is the server's before (server=%.2f)", serverTime)
                return
            }

            // Update our time tracking with REAL server time
            clockIsThisServers()
            updateServerTime(position: serverTime, duration: duration, isPlaying: isPlaying)

            // Throttle logging to every 10 seconds to reduce spam
            let shouldLog: Bool
            if let lastLog = lastServerTimeFetchLog {
                shouldLog = Date().timeIntervalSince(lastLog) >= 10.0
            } else {
                shouldLog = true
            }

            // UNIFIED RECOVERY: Sync track index from server when connected (LMS_StreamTest-6lb)
            // Stale-guarded: a poll response predating a gapless boundary must
            // not rewind the locally-incremented index (bd LMS_StreamTest-433.5.4).
            let serverIndex = (result["playlist_cur_index"] as? Int) ?? (result["playlist_cur_index"] as? String).flatMap { Int($0) }
            if let serverIndex = serverIndex {
                let store = RecoveryStore.shared
                if store.hasPositionToRestore && audioManager.getPlayerState() != "Playing" {
                    // A saved position that no recovery is deciding on, and
                    // nothing plays: its track and seconds are one target,
                    // so the server's place replaces both or neither (not
                    // its 0 of a stopped player, and nothing of a position
                    // that is not known to be this server's).
                    let unit = store.resumeUnit()
                    if unit.hasTimestamp, serverTime > 0, let index = acceptedServerRecoveryIndex(serverIndex, owner: nil),
                       unit.index != index || abs(unit.position - serverTime) > 1 {
                        store.save(index: index, position: serverTime, at: Date())
                    }
                } else {
                    setRecoveryIndexFromServer(serverIndex)
                }
                noteLiveTrack(result)
            }

            if shouldLog {
                os_log(.info, log: logger, "⏱️ Server time: %.2f (playing: %{public}s)",
                       serverTime, isPlaying ? "YES" : "NO")
                lastServerTimeFetchLog = Date()
            }
            
        } catch {
            os_log(.error, log: logger, "❌ Failed to parse server time response: %{public}s", error.localizedDescription)
        }
    }
    
    /// LMS stops a paused player when it reconnects (Squeezebox.pm reconnect:
    /// "If we were paused, then stop"), right after HELO. That stop isn't the
    /// user's: the paused position is still where Play will resume.
    /// (A player already stopped shows 0 and stays there: after any stop the
    /// local state still reads "Paused", so that alone doesn't say paused.)
    static func isReconnectStop(connectedFor: TimeInterval?, localState: String,
                                shownPosition: Double, savedPosition: Double) -> Bool {
        guard let connectedFor = connectedFor, connectedFor < 2.0 else { return false }
        return localState == "Paused" && shownPosition > 0 && savedPosition > 0
    }

    /// True while inside the post-jump recovery window during which server-derived
    /// time (polls, strm 'q' resets) must not overwrite the seeded tracker position.
    /// Clears the window lazily once it has expired. Main thread only.
    private func serverTimeUpdatesSuppressed() -> Bool {
        if holdTimeUntilRecoveryJump { return true }
        guard let until = suppressServerTimePollsUntil else { return false }
        if Date() < until { return true }
        suppressServerTimePollsUntil = nil
        return false
    }

    /// Get current interpolated time (Material-style approach only)
    func getCurrentInterpolatedTime() -> (time: Double, playing: Bool) {
        // SIMPLIFIED: Use only SimpleTimeTracker (Material-style approach)
        return simpleTimeTracker.getCurrentTime()
    }

    /// Toggle play/pause for SwiftUI HW handlers (.onPlayPauseCommand on tvOS).
    ///
    func toggleLockScreenPlayPause() {
        sendLockScreenCommand(isPlayingOrAboutTo ? "pause" : "play")
    }

    /// Follows the audio engine: every pause stops it at once, whether it came
    /// from here, from LMS or while offline. `commandHandler.isPausedByLockScreen`
    /// only knows pauses sent from here, so it decides only while no song has
    /// started.
    private var isPlayingOrAboutTo: Bool {
        // Our own Play is on its way: to LMS, or not yet carried out by it.
        if remotePlayPending || resumeInPlaceCheck != nil || userPlayUndeliveredSince != nil { return true }
        // A strm 's' whose audio has not begun. The engine may still say
        // "Paused" (the song before) and the clock "stopped".
        let songIsStarting = copyDecisionPending || (pendingUnpauseSTMs && commandHandler.isStreamActive)
        if songIsStarting { return !commandHandler.isPausedByLockScreen }

        switch audioManager.getPlayerState() {
        case "Playing", "Buffering": return true
        // Pauses that end by themselves: LMS refilling the buffer, a drift correction.
        case "Paused": return rebufferPausedByServer || audioManager.isPausedForDriftCorrection
        default: return !commandHandler.isPausedByLockScreen && getCurrentInterpolatedTime().playing
        }
    }
    
    /// Get current time for position saving
    func getCurrentTimeForSaving() -> Double {
        // The clock of the server before: not this server's to save.
        if Thread.isMainThread { dropRecoveryTargetsOfAnotherServer() }
        guard !playbackClockIsUnknown else { return 0 }
        let (time, _) = getCurrentInterpolatedTime()
        return time
    }
    
    #if os(iOS)
    /// Set WebView reference for Material UI refresh
    func setWebView(_ webView: WKWebView) {
        self.webView = webView
        os_log(.info, log: logger, "✅ WebView reference set for Material UI refresh")
    }
    #endif
    
    /// Public method to refresh Material UI (can be called externally)
    /// Start periodic server time fetching
    func startServerTimeFetching() {
        // CRITICAL: Timer must be created on main thread to ensure it has a RunLoop
        // Background DispatchQueues don't have RunLoops, so timers won't fire repeatedly
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            // Stop any existing timer directly (not via async method to avoid race condition)
            self.serverTimeTimer?.invalidate()
            self.serverTimeTimer = nil

            // Fetch immediately
            self.fetchServerTime()

            // Start periodic timer (every 3 seconds for responsive lock screen)
            // MUST be on main thread RunLoop to fire repeatedly
            self.serverTimeTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                self?.fetchServerTime()
            }

            os_log(.debug, log: self.logger, "🔄 Started periodic server time fetching (on main thread)")
        }
    }
    
    /// Stop periodic server time fetching
    func stopServerTimeFetching() {
        // Also ensure stop happens on main thread where timer was created
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.serverTimeTimer?.invalidate()
            self.serverTimeTimer = nil
            os_log(.debug, log: self.logger, "⏹️ Stopped periodic server time fetching")
        }
    }
}

// MARK: - Enhanced Lock Screen Integration with SlimProto Connection Fix
extension SlimProtoCoordinator {
    
    /// Paused offline, back online, and LMS is not told yet (or kept stopped at
    /// our place): the buttons act on the phone, as offline.
    private var buttonsActOnThePhone: Bool {
        guard connectionIsLive else { return false }
        if pausedPlace != nil { return true }
        return lifeboatPausedLocally && !copiesOverDeadCommands && lifeboatJumpConnection != lastConnectedAt
            && !silentRecoveryOwnsMute
    }

    func sendLockScreenCommand(_ command: String) {
        os_log(.default, log: logger, "🔒 Lock Screen command: %{public}s", command)
        // Saving a position and the user's intent are the main thread's
        // (a route change calls this from its notification's thread).
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.sendLockScreenCommand(command) }
            return
        }
        silentResumeAwaitingIdentity = nil   // what the user asks for now wins

        // A user pause/stop ends any attempt to resume playback (bd 6lvg).
        if command.lowercased() == "pause" || command.lowercased() == "stop" {
            endOutageHold(reason: "user \(command.lowercased())")
            playIdentityWaitUntil = nil
            userPlayUndeliveredSince = nil
            remotePlayIntent = nil
            copyFallbackForPlay = nil
            sendJSONRPCPlayGeneration += 1   // no late retry of a failed Play
        }

        resumeInPlaceCheck = nil
        let overUnconfirmedPause = userPausePendingSince != nil || playOverUnconfirmedPause != nil
        playOverUnconfirmedPause = command.lowercased() == "play" && overUnconfirmedPause ? Self.audioOutputs : nil
        if command.lowercased() != "pause" {
            // Play, next, previous, stop: LMS's next 'u' is wanted again.
            userPausePendingSince = nil
            userPauseIntent = nil
        } else {
            userPauseIntent = UUID()
        }

        // Save position on pause commands (creates save point for future recovery)
        if command.lowercased() == "pause" {
            // Local save first (instant, survives network transitions like CarPlay disconnect)
            let position = getCurrentTimeForSaving()
            if position > 0 {
                RecoveryStore.shared.save(position: position, at: Date())
            }
            // Server roundtrip overwrites with authoritative data if reachable
            saveCurrentPositionForRecovery()
            os_log(.info, log: logger, "💾 Saved position on pause command for future recovery")
        }

        // A Next, or a saved copy that plays now, is to be heard.
        let endsFailedRecovery = failedSilentRecoveryHoldsMute && !["pause", "stop"].contains(command.lowercased())
        if handleOfflineCommand(command.lowercased()) {
            if endsFailedRecovery { standDownRecovery() }
            return
        }
        if endsFailedRecovery && command.lowercased() != "play" { standDownRecovery() }

        if command.lowercased() == "pause" { pauseLocallyForUser() }

        #if os(iOS)
        // CRITICAL: Always activate audio session for lock screen commands (ensures iOS readiness)
        let context: PlaybackSessionController.ActivationContext = command.lowercased() == "play" ? .userInitiatedPlay : .backgroundRefresh
        audioManager.activateAudioSession(context: context)
        #else
        audioManager.activateAudioSession()
        #endif

        // Lock screen PLAY: Use duration-based recovery (only reconnect if long background)
        // For PAUSE/other: Just send command normally (no need to disconnect)

        if command.lowercased() == "play" {
            // The user wants audio: a silent recovery's pause re-sends must stop.
            silentPauseResendCancelled = true
            if takeOverSilentRecoveryForUserPlay() {
                return
            }
            let intent = UUID()
            remotePlayIntent = intent
            decideResumeRoute { [weak self] route in
                // A pause or stop pressed while we asked LMS wins.
                guard let self = self, self.remotePlayIntent == intent else { return }
                self.remotePlayIntent = nil
                // A silent recovery may have started while we asked (app came forward).
                if self.takeOverSilentRecoveryForUserPlay() {
                    return
                }
                if route == .resumeInPlace || route == .leaveAlone {
                    // LMS still has our paused stream: a plain unpause resumes it
                    // instantly from the buffer.
                    os_log(.info, log: self.logger, "🔒 Lock screen PLAY: resuming in place")
                    self.sendJSONRPCCommand("play")
                    self.checkResumedInPlace()
                } else {
                    os_log(.info, log: self.logger, "🔄 Lock screen PLAY: reconnect if needed + recover")
                    self.startLockScreenRecovery()
                }
            }
        } else {
            // PAUSE or other commands: Send normally without forced reconnect
            // This prevents disconnecting unnecessarily and keeps server interface in sync

            if !connectionManager.connectionState.isConnected {
                os_log(.info, log: logger, "🔄 Lock screen %{public}s: Not connected, reconnecting", command)
                connect()

                // Wait briefly for connection
                let pauseIntent = userPauseIntent
                let epoch = currentSessionEpoch
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    guard self.currentSessionEpoch == epoch else { return }
                    guard self.delayedPauseStillWanted(command, intent: pauseIntent) else { return }
                    self.sendJSONRPCCommand(command)
                }
            } else {
                // Already connected - send command immediately
                os_log(.info, log: logger, "🔒 Lock screen %{public}s: Sending on existing connection", command)
                sendJSONRPCCommand(command)
            }
        }
        
        // Track lock screen pause state
        if command.lowercased() == "pause" {
            commandHandler.isPausedByLockScreen = true
        }
    }

    /// A user play during a silent (app-open) recovery takes it over: the silent
    /// pause would otherwise land on top of it. If the jump already went out the
    /// stream is at the saved position, so unmute and play; if it's still
    /// waiting, cancel it and let the normal play route recover audibly.
    /// Returns true when the play has been handled.
    private func takeOverSilentRecoveryForUserPlay() -> Bool {
        guard silentRecoveryOwnsMute else { return false }
        let jumpSent = (silentRecoveryPauseGeneration != nil || awaitingSilentRecoveryUnmute) && !failedSilentRecoveryHoldsMute
        // An audible recovery holds the lock (a silent one's leftover arm is all
        // that's left): clear the leftovers, never its lock or generation.
        if isRecoveryInProgress && !currentRecoveryIsSilent {
            silentRecoveryPauseGeneration = nil
            awaitingSilentRecoveryUnmute = false
            silentRecoveryWaiting = false
            audioManager.disableSilentRecoveryMode()
            return false
        }
        os_log(.info, log: logger, "🔒 Lock screen PLAY: taking over the silent recovery (jump sent: %{public}s)",
               jumpSent ? "yes" : "no")
        recoveryGeneration += 1   // its pause, re-sends and timers stand down
        silentRecoveryPauseGeneration = nil
        awaitingSilentRecoveryUnmute = false
        silentRecoveryWaiting = false
        isRecoveryInProgress = false
        audioManager.disableSilentRecoveryMode()
        guard jumpSent else {
            // Nothing streaming yet (its buffer was flushed): recover audibly.
            startLockScreenRecovery()
            return true
        }
        // The jump is out and its stream sits at the saved position: play it. Its
        // completion is now stale, so stay awake with the target in hand: the
        // hold's watchdog retries if that jump failed.
        beginOutageHold(reason: "user play took over silent recovery")
        dropRecoveryTargetsOfAnotherServer()
        if audibleRecoveryTarget == nil {
            let unit = RecoveryStore.shared.resumeUnit()
            audibleRecoveryTarget = Self.savedRecoveryTarget(
                hasTimestamp: unit.hasTimestamp, index: unit.index, position: unit.position)
        }
        sendJSONRPCCommand("play")
        return true
    }

    /// Reconnect and recover for a remote play: recovery runs from
    /// slimProtoDidConnect via the .lockScreen trigger.
    private func startLockScreenRecovery() {
        // (takeOverSilentRecoveryForUserPlay calls this after taking over, so
        // there is no silent owner left by then.)
        if silentRecoveryOwnsMute && takeOverSilentRecoveryForUserPlay() {
            return
        }
        // UNIFIED RECOVERY: Set trigger and let slimProtoDidConnect handle recovery (LMS_StreamTest-6lb)
        pendingRecoveryTrigger = .lockScreen

        // Stay awake until the reconnect + recovery gets audio going:
        // in the car the network may not be up yet (bd 8tjj).
        beginOutageHold(reason: "remote play, connection not live")
        userPlayUndeliveredSince = Date()
        // A weak link may never let the server answer: then the copies play.
        scheduleCopyFallbackForPlay()

        let savedPosition = RecoveryStore.shared.position().value
        if savedPosition > 0 && outageHoldActive {
            simpleTimeTracker.updateFromServer(time: savedPosition, playing: false)
            clockIsThisServers()
            holdTimeUntilRecoveryJump = true
            os_log(.info, log: logger, "⏱️ Holding lock screen at %.2f until the recovery jump", savedPosition)
        }

        if connectionIsLive {
            // The connection is fine; LMS just doesn't hold our stream. Recover here.
            handlePendingRecovery()
            return
        }
        // Connected but quiet: possibly a zombie left by suspension, so replace it.
        // (A connecting socket is left alone: its didConnect runs the recovery.)
        if connectionManager.connectionState.isConnected {
            client.markSocketStale()
        }
        connect()
        // slimProtoDidConnect will call handlePendingRecovery()
    }

    private static var audioOutputs: [String] { AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid) }

    static var resumedInPlaceWait: TimeInterval = 3
    /// A plain unpause should have audio within a moment. If it doesn't (the
    /// socket died just after the liveness check, or LMS had stopped the
    /// player), recover. Cancelled by any pause or stop meanwhile.
    private func checkResumedInPlace() {
        let check = UUID()
        resumeInPlaceCheck = check
        let operation = beginRecoveryOperation()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resumedInPlaceWait) { [weak self] in
            guard let self = self, self.resumeInPlaceCheck == check else { return }
            let state = self.audioManager.getPlayerState()
            guard state != "Playing", state != "Buffering",
                  !self.isRecoveryInProgress, self.pendingRecoveryTrigger == .none else {
                self.resumeInPlaceCheck = nil
                return
            }
            // Slow but on its way (LMS says play): leave it.
            let statusCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": [self.settings.playerMACAddress, ["status", "-", 1]]
            ]
            let epoch = self.currentSessionEpoch
            self.sendJSONRPCCommandDirect(statusCommand, timeout: 2.0) { [weak self] response in
                DispatchQueue.main.async {
                    // A pause, a stop or a newer command while LMS was asked wins.
                    guard let self = self, self.resumeInPlaceCheck == check else { return }
                    self.resumeInPlaceCheck = nil
                    guard self.currentSessionEpoch == epoch, operation.destination == self.settingsTarget?.endpoint,
                          !self.isRecoveryInProgress, self.pendingRecoveryTrigger == .none else { return }
                    let result = response["result"] as? [String: Any]
                    let mode = result?["mode"] as? String
                    // LMS never got the pause, so it ignored the Play: end our pause here.
                    // Not in a sync group (we are behind it), nor while LMS rebuffers or a song opens.
                    if mode == "play", self.stillOnItsConnection(operation), Self.statusPlayerConnected(result) == true,
                       self.playOverUnconfirmedPause == Self.audioOutputs, BASS_IsStarted() != 3,  // 3: interrupted
                       result?["sync_master"] == nil, !self.silentRecoveryOwnsMute, self.streamPlaybackStarted,
                       self.outputUnderrunReportedAt == nil, self.audioManager.getPlayerState() == "Paused" {
                        os_log(.default, log: self.logger, "🔒 Lock screen PLAY: LMS never got the pause - resuming on the phone")
                        self.commandHandler.handleUnpauseCommand()
                        return
                    }
                    guard mode != "play", self.audioManager.getPlayerState() != "Playing" else { return }
                    os_log(.error, log: self.logger, "🔒 Lock screen PLAY: no audio 3s after resuming in place (server mode %{public}s) - recovering",
                           mode ?? "none")
                    self.startLockScreenRecovery()
                }
            }
        }
    }

    /// False for a pause that was waiting to be sent when a newer command replaced it.
    private func delayedPauseStillWanted(_ command: String, intent: UUID?) -> Bool {
        guard UserPausePolicy.sendsDelayedPause(command: command, intentAtPress: intent, intentNow: userPauseIntent) else {
            os_log(.default, log: logger, "⏸️ User pause: a newer command came before this pause was sent - dropping it")
            return false
        }
        return true
    }

    private func sendJSONRPCCommand(_ command: String, retryCount: Int = 0) {
        let playerID = settings.playerMACAddress
        
        var jsonRPCCommand: [String: Any]
        
        switch command.lowercased() {
        case "pause":
            jsonRPCCommand = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["pause", "1"]]
            ]
        case "play":
            jsonRPCCommand = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["pause", "0"]]
            ]
        case "stop":
            jsonRPCCommand = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["stop"]]
            ]
        case "next":
            // CRITICAL: Prevent track end detection during manual skip
            commandHandler.startSkipProtection()
            
            jsonRPCCommand = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["playlist", "index", "+1"]]
            ]
        case "previous":
            // CRITICAL: Prevent track end detection during manual skip
            commandHandler.startSkipProtection()
            
            jsonRPCCommand = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["playlist", "index", "-1"]]
            ]
        default:
            os_log(.error, log: logger, "Unknown JSON-RPC command: %{public}s", command)
            return
        }
        
        sendJSONCommand(jsonRPCCommand, command: command, retryCount: retryCount)
    }
    
    private func sendJSONCommand(_ jsonRPC: [String: Any], command: String, retryCount: Int = 0) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: jsonRPC) else {
            os_log(.error, log: logger, "Failed to create JSON-RPC command for %{public}s", command)
            return
        }
        
        guard let url = URL(string: settings.buildURLString(path: "/jsonrpc.js")) else {
            os_log(.error, log: logger, "Invalid server URL for JSON-RPC")
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(settings.customUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = jsonData
        request.timeoutInterval = 10.0

        // Add HTTP Basic Authentication if configured
        if let authHeader = settings.generateAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        let started = Date()
        let playGeneration = sendJSONRPCPlayGeneration
        let pauseIntent = userPauseIntent
        let epoch = currentSessionEpoch
        let task = URLSession.lms.dataTask(with: request) { data, response, error in
            // Sent in a session Reset All Settings ended: no retry, no reconnect.
            guard self.currentSessionEpoch == epoch else { return }
            self.noteCommandResult(started: started, response: response, error: error)
            DispatchQueue.main.async {
                guard self.currentSessionEpoch == epoch else { return }
                if let error = error {
                    os_log(.error, log: self.logger, "JSON-RPC %{public}s failed: %{public}s", command, error.localizedDescription)
                    
                    if retryCount < 2 && (command.lowercased() == "play" || command.lowercased() == "pause") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            guard self.currentSessionEpoch == epoch else { return }
                            // Saved copies took over the Play: a late plain play would restart LMS's stream over them.
                            guard command.lowercased() != "play" || playGeneration == self.sendJSONRPCPlayGeneration else { return }
                            guard self.delayedPauseStillWanted(command, intent: pauseIntent) else { return }
                            // LMS paused, only its reply was lost.
                            guard command.lowercased() != "pause" || pauseIntent == nil || self.userPausePendingSince != nil else { return }
                            self.sendJSONRPCCommand(command, retryCount: retryCount + 1)
                        }
                    }
                } else {
                    // An answer is not an acceptance (401, a proxy's 502, a body that
                    // is not LMS's). Not retried: LMS may have run the command.
                    let status = (response as? HTTPURLResponse)?.statusCode
                    if Self.jsonRPCReplyAccepted(statusCode: status, data: data) {
                        os_log(.info, log: self.logger, "✅ JSON-RPC %{public}s command sent successfully", command)
                        if command.lowercased() == "pause" { self.settlePauseLMSNeedNotAnswer(intent: pauseIntent) }
                    } else {
                        os_log(.error, log: self.logger, "❌ JSON-RPC %{public}s was answered but not accepted (HTTP %d)", command, status ?? 0)
                    }
                    
                    // CRITICAL: For play commands, ensure we have a working SlimProto connection
                    if command.lowercased() == "play" {
                        self.ensureSlimProtoConnection()
                    }
                    
                    // Server time sync continues automatically - no additional action needed
                    // Note: Metadata will be refreshed automatically when server sends new stream
                }
            }
        }
        
        task.resume()
        os_log(.info, log: logger, "🌐 Sent JSON-RPC %{public}s command to LMS", command)
    }
    
    
    
    
    /// Whether a JSON-RPC reply says LMS accepted the command: HTTP 2xx and a
    /// JSON object with a `result` and no `error` (LMS always writes `result`,
    /// see Slim/Web/JSONRPC.pm). Says nothing about the link: any HTTP response
    /// proves that (noteCommandResult).
    static func jsonRPCReplyAccepted(statusCode: Int?, data: Data?) -> Bool {
        guard let statusCode = statusCode, (200..<300).contains(statusCode), let data = data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["result"] != nil else { return false }
        return json["error"] == nil || json["error"] is NSNull
    }

    // Direct JSON-RPC command sender for preference testing and CarPlay services
    public func sendJSONRPCCommandDirect(_ jsonRPC: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        sendJSONRPCCommandDirect(jsonRPC, timeout: 5.0, completion: completion)
    }

    /// Same as above with a caller-chosen timeout, for server commands that hold
    /// the request open while they work (e.g. HitsPlaylist waits on Last.fm).
    @discardableResult
    public func sendJSONRPCCommandDirect(_ jsonRPC: [String: Any], timeout: TimeInterval, completion: @escaping ([String: Any]) -> Void) -> URLSessionDataTask? {
        sendJSONRPCCommandDirect(jsonRPC, timeout: timeout, sameOriginOnly: false, completion: completion)
    }

    /// `sameOriginOnly`: an answer from another scheme, host or port than the
    /// one asked (a redirect) is reported as no answer (the saved copies'
    /// plan: another server's queue must not be planned into this one's folder).
    @discardableResult
    func sendJSONRPCCommandDirect(_ jsonRPC: [String: Any], timeout: TimeInterval, sameOriginOnly: Bool,
                                  completion: @escaping ([String: Any]) -> Void) -> URLSessionDataTask? {
        // os_log builds its arguments before it checks the level, so only
        // describe the request when debug logging is on (bd 92bz.10).
        if logger.isEnabled(type: .debug) {
            os_log(.debug, log: logger, "🌐 Sending JSON-RPC command: %{public}s", String(describing: jsonRPC))
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: jsonRPC) else {
            os_log(.error, log: logger, "❌ Failed to create JSON-RPC command")
            completion([:])
            return nil
        }

        // CRITICAL FIX: Use direct LMS endpoint instead of Material's /material/jsonrpc.js
        // Material endpoint can apply commands to wrong player based on Material UI session state
        // Direct endpoint ensures player MAC in params[0] is always respected
        let urlString = settings.buildURLString(path: "/jsonrpc.js")
        os_log(.debug, log: logger, "🌐 JSON-RPC URL: %{public}s", urlString)
        
        guard let url = URL(string: urlString) else {
            os_log(.error, log: logger, "❌ Invalid JSON-RPC URL: %{public}s", urlString)
            completion([:])
            return nil
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(settings.customUserAgent, forHTTPHeaderField: "User-Agent")

        // Add HTTP Basic Authentication if configured
        if let authHeader = settings.generateAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            os_log(.debug, log: logger, "🔐 Added auth to JSON-RPC request (user: %{public}s)", settings.activeServerUsername)
        }

        request.httpBody = jsonData
        request.timeoutInterval = timeout
        
        let started = Date()
        let epoch = currentSessionEpoch
        let task = URLSession.lms.dataTask(with: request) { data, response, error in
            guard self.currentSessionEpoch == epoch else {
                // Reset All Settings ended the session this was sent in: the
                // answer is about a server we no longer have (bd 92bz.11).
                os_log(.info, log: self.logger, "🧹 JSON-RPC reply from an ended session - dropped")
                completion([:])
                return
            }
            self.noteCommandResult(started: started, response: response, error: error)
            if let error = error {
                os_log(.error, log: self.logger, "❌ JSON-RPC request failed: %{public}s", error.localizedDescription)
                completion([:])
                return
            }
            
            if let httpResponse = response as? HTTPURLResponse {
                os_log(.debug, log: self.logger, "🌐 JSON-RPC response status: %d", httpResponse.statusCode)
            }
            if sameOriginOnly, !ServerIdentityProbe.sameOrigin(asked: url, answered: response?.url) {
                os_log(.default, log: self.logger, "❌ JSON-RPC answer came from another server than the one asked - not used")
                completion([:])
                return
            }

            guard let data = data else {
                os_log(.error, log: self.logger, "❌ No data received from JSON-RPC request")
                completion([:])
                return
            }

            do {
                if let jsonResult = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if self.logger.isEnabled(type: .debug) {
                        os_log(.debug, log: self.logger, "✅ JSON-RPC response: %{public}s", String(describing: jsonResult))
                    }
                    completion(jsonResult)
                } else {
                    os_log(.error, log: self.logger, "❌ Invalid JSON-RPC response format")
                    completion([:])
                }
            } catch {
                os_log(.error, log: self.logger, "❌ Failed to parse JSON-RPC response: %{public}s", error.localizedDescription)
                completion([:])
            }
        }
        
        task.resume()
        return task
    }

    /// Toggles shuffle mode through LMS's 3-state cycle: off→songs→albums→off
    /// Called by CarPlay shuffle button and MPRemoteCommandCenter
    /// - Parameter completion: Optional callback with new shuffle mode (0=off, 1=songs, 2=albums)
    public func toggleShuffleMode(completion: ((Int) -> Void)? = nil) {
        let playerID = settings.playerMACAddress

        // Query current shuffle state
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:"]]
        ]

        os_log(.info, log: logger, "🔀 Shuffle toggle requested...")

        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            guard let self = self else { return }

            let currentShuffle: Int
            if let result = response["result"] as? [String: Any],
               let shuffleMode = result["playlist shuffle"] as? Int {
                currentShuffle = shuffleMode
            } else {
                currentShuffle = 0
                os_log(.info, log: self.logger, "⚠️ Could not read shuffle state, defaulting to 0")
            }

            // Toggle to next state (0→1→2→0)
            let newMode = PlaylistModeCycle.nextShuffle(currentShuffle)

            os_log(.info, log: self.logger, "🔀 Shuffle: %d → %d", currentShuffle, newMode)

            // Send shuffle command
            let shuffleCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["playlist", "shuffle", newMode]]
            ]

            self.sendJSONRPCCommandDirect(shuffleCommand) { [weak self] shuffleResponse in
                guard let self = self else { return }

                if !shuffleResponse.isEmpty {
                    os_log(.info, log: self.logger, "✅ Shuffle mode set to %d", newMode)

                    #if os(iOS)
                    // Update MPRemoteCommandCenter for lock screen/Control Center
                    DispatchQueue.main.async {
                        let shuffleType: MPShuffleType = newMode == 1 ? .items : (newMode == 2 ? .collections : .off)
                        MPRemoteCommandCenter.shared().changeShuffleModeCommand.currentShuffleType = shuffleType
                        os_log(.info, log: self.logger, "🔀 Remote command center updated: %{public}s",
                               shuffleType == .off ? "off" : (shuffleType == .items ? "songs" : "albums"))
                    }
                    #endif

                    // Notify CarPlay to update button icon
                    completion?(newMode)
                }
            }
        }
    }

    /// Toggles repeat mode through LMS's 3-state cycle: off→all→one→off
    /// (Apple Music ordering). Called by the tvOS Now Playing repeat button (w53).
    /// Mirrors toggleShuffleMode minus the MPRemoteCommandCenter update — no
    /// iOS caller registers a repeat remote command yet.
    /// - Parameter completion: Optional callback with the new repeat mode —
    ///   value legend (not cycle order): 0=off, 2=all, 1=one
    public func toggleRepeatMode(completion: ((Int) -> Void)? = nil) {
        let playerID = settings.playerMACAddress

        // Query current repeat state
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:"]]
        ]

        os_log(.info, log: logger, "🔁 Repeat toggle requested...")

        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            guard let self = self else { return }

            let currentRepeat: Int
            if let result = response["result"] as? [String: Any],
               let repeatMode = result["playlist repeat"] as? Int {
                currentRepeat = repeatMode
            } else {
                currentRepeat = 0
                os_log(.info, log: self.logger, "⚠️ Could not read repeat state, defaulting to 0")
            }

            let newMode = PlaylistModeCycle.nextRepeat(currentRepeat)
            os_log(.info, log: self.logger, "🔁 Repeat: %d → %d", currentRepeat, newMode)

            let repeatCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["playlist", "repeat", newMode]]
            ]

            self.sendJSONRPCCommandDirect(repeatCommand) { [weak self] repeatResponse in
                guard let self = self else { return }
                if !repeatResponse.isEmpty {
                    os_log(.info, log: self.logger, "✅ Repeat mode set to %d", newMode)
                    completion?(newMode)
                }
            }
        }
    }

    /// Reads the player's current repeat + shuffle modes in one status query.
    /// tvOS Now Playing syncs its button state with this on appear and on track
    /// change (same query CarPlay's syncShuffleButtonWithServer fires for
    /// shuffle alone). Completion runs on the main thread.
    ///
    /// On a failed/unparseable query the completion is NOT invoked — callers
    /// keep their last known state. Fabricating (0, 0) here would paint mode
    /// buttons "off" during a network blip and make the next tap cycle from
    /// the wrong starting point.
    /// - Parameter completion: (repeatMode, shuffleMode) per LMS values
    ///   (repeat 0=off, 2=all, 1=one; shuffle 0=off, 1=songs, 2=albums).
    public func fetchPlaylistModes(completion: @escaping (Int, Int) -> Void) {
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1, "tags:"]]
        ]

        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            guard let result = response["result"] as? [String: Any] else {
                if let self {
                    os_log(.info, log: self.logger, "⚠️ Could not read playlist modes — keeping last known state")
                }
                return
            }
            let repeatMode = result["playlist repeat"] as? Int ?? 0
            let shuffleMode = result["playlist shuffle"] as? Int ?? 0
            DispatchQueue.main.async {
                completion(repeatMode, shuffleMode)
            }
        }
    }

    // MARK: - Start DSTM from current track (GH #85)
    //
    // Provider-agnostic "Don't Stop The Music" trigger. CarPlay queues whole
    // albums, so the queue never gets short enough for DSTM (MIN_TRACKS_LEFT=2)
    // to fire. This clears the upcoming tracks so the CURRENT track becomes the
    // queue tail; the player's configured DSTM provider (LastMix, Bliss,
    // RandomPlay, RatingsLight, …) then auto-appends similar tracks seeded from
    // where you are. Works for ANY provider, unlike a Bliss-specific trackinfo
    // mix (most DSTM providers expose no per-track "create mix" action).
    //
    // Flow (all JSON-RPC; completions fire on a URLSession background thread —
    // CarPlay callers must marshal UI work to main):
    //
    //   status - 1 tags:  ──▶ playlist_cur_index + playlist_tracks
    //        │
    //        ▼
    //   playlist delete <i>  for i = last … cur+1   (high→low; index-stable)
    //        │
    //        ▼
    //   DSTM provider auto-appends within ~10s
    //
    // Verified live against 192.168.1.8 on 2026-05-30: deleting the tail of a
    // 13-track album left the playing track intact (mode=play), and with a
    // provider set the short queue auto-grew 1→10 tracks in ~10s.
    //
    // DSTM_PROVIDER_PREF is "0"/"Disabled" when DSTM is off — clearing the tail
    // then would just end playback, so the button is gated on this.
    private static let dstmProviderPref = "plugin.dontstopthemusic:provider"

    /// Whether DSTM is enabled for this player (a provider other than Disabled).
    /// Gates the CarPlay "Keep Playing" button so it never strands the user with
    /// a queue that just stops.
    public func probeDSTMEnabled(completion: @escaping (Bool) -> Void) {
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress,
                       ["playerpref", Self.dstmProviderPref, "?"]]
        ]
        sendJSONRPCCommandDirect(cmd) { [weak self] response in
            let provider = (response["result"] as? [String: Any])?["_p2"]
            let value = (provider as? String) ?? (provider as? Int).map(String.init)
            let enabled = value != nil && value != "0" && value != ""
            if let self = self {
                os_log(.info, log: self.logger, "🎚️ DSTM provider: %{public}s (enabled=%{public}s)",
                       value ?? "nil", enabled ? "yes" : "no")
            }
            completion(enabled)
        }
    }

    /// Trigger DSTM from the currently-playing track by clearing every queued
    /// track after it. The player's DSTM provider then continues seeded from the
    /// current track. `completion(true)` once the tail is cleared (or there was
    /// nothing to clear); `false` if the current state couldn't be read.
    public func startDSTMFromCurrentTrack(completion: ((Bool) -> Void)? = nil) {
        let playerID = settings.playerMACAddress
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:"]]
        ]
        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            guard let self = self else { completion?(false); return }
            // both fields can arrive as Int or String depending on LMS build
            func intVal(_ any: Any?) -> Int? {
                (any as? Int) ?? (any as? String).flatMap(Int.init)
            }
            guard let result = response["result"] as? [String: Any],
                  let total = intVal(result["playlist_tracks"]),
                  let current = intVal(result["playlist_cur_index"]) else {
                os_log(.info, log: self.logger, "🎚️ DSTM: could not read queue state")
                completion?(false)
                return
            }
            let lastIndex = total - 1
            if lastIndex <= current {
                os_log(.info, log: self.logger, "🎚️ DSTM: queue already at tail (cur=%d, total=%d) — provider will continue", current, total)
                completion?(true)
                return
            }
            os_log(.info, log: self.logger, "🎚️ DSTM: clearing tail, deleting indices %d…%d (cur=%d)", current + 1, lastIndex, current)
            // Delete high→low so each index stays valid as lower ones don't shift.
            self.deletePlaylistTail(playerID: playerID, index: lastIndex, stopAt: current, completion: completion)
        }
    }

    /// Recursively delete one queue index at a time, high→low, down to `stopAt`
    /// (exclusive). Sequential because each `playlist delete` is its own request
    /// and the JSON-RPC completion lands on a background thread.
    private func deletePlaylistTail(playerID: String, index: Int, stopAt: Int,
                                    completion: ((Bool) -> Void)?) {
        guard index > stopAt else { completion?(true); return }
        let deleteCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playlist", "delete", index]]
        ]
        sendJSONRPCCommandDirect(deleteCommand) { [weak self] _ in
            guard let self = self else { completion?(true); return }
            self.deletePlaylistTail(playerID: playerID, index: index - 1,
                                    stopAt: stopAt, completion: completion)
        }
    }

    /// Sends pause command to server with confirmation and retry logic
    /// Used for critical pause operations (CarPlay disconnect) where we must ensure server received it
    /// - Parameters:
    ///   - maxRetries: Maximum number of retry attempts (default 3)
    ///   - completion: Optional callback with success/failure result
    public func sendPauseWithConfirmation(maxRetries: Int = 3, completion: ((Bool) -> Void)? = nil) {
        os_log(.default, log: logger, "⏸️ Sending pause with confirmation (max retries: %d)", maxRetries)

        // Send initial pause command
        sendLockScreenCommand("pause")

        // After 1 second, verify server is paused
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.verifyServerPaused(retriesRemaining: maxRetries, completion: completion)
        }
    }

    /// Seeks to an absolute position within the current track via LMS `playlist time` JSON-RPC.
    /// Server-side seek; works across all formats including FLAC (via MobileTranscode plugin).
    public func seek(toSeconds seconds: Double) {
        let clamped = max(0.0, seconds)
        let seekCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, ["time", String(format: "%.2f", clamped)]]
        ]
        os_log(.info, log: logger, "⏩ Seek to %.2f seconds", clamped)
        sendJSONRPCCommandDirect(seekCommand) { _ in }
    }

    /// The user's last command is a pause that LMS has not carried out, or
    /// was not told (offline). False after any newer play.
    private var pauseStillOwed: Bool {
        userPausePendingSince != nil || lifeboatPausedLocally
    }

    /// Verifies server is in paused state, retries pause command if not. On main.
    private func verifyServerPaused(retriesRemaining: Int, completion: ((Bool) -> Void)?) {
        guard pauseStillOwed else {
            completion?(true)
            return
        }
        let playerID = settings.playerMACAddress
        let intent = userPauseIntent
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:"]]
        ]

        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }

                if let result = response["result"] as? [String: Any],
                   let mode = result["mode"] as? String {

                    if mode == "pause" || mode == "stop" {
                        os_log(.info, log: self.logger, "✅ Server confirmed paused (mode: %{public}s)", mode)
                        self.userPauseConfirmed(byMode: mode, intent: intent)
                        completion?(true)
                        return
                    }

                    os_log(.info, log: self.logger, "⚠️ Server mode is '%{public}s', not paused", mode)
                } else {
                    os_log(.info, log: self.logger, "⚠️ Could not read server status")
                }

                guard self.pauseStillOwed else {
                    os_log(.default, log: self.logger, "⏸️ Playing again since the pause - no more retries")
                    completion?(true)
                    return
                }

                // Server not paused - retry if we have attempts left
                if retriesRemaining > 0 {
                    os_log(.info, log: self.logger, "🔄 Retrying pause command (%d attempts left)", retriesRemaining)

                    // Send pause command again
                    self.sendLockScreenCommand("pause")

                    // Wait and verify again with exponential backoff
                    let delay = 1.5 + Double(3 - retriesRemaining) * 0.5  // 1.5s, 2.0s, 2.5s
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        self.verifyServerPaused(retriesRemaining: retriesRemaining - 1, completion: completion)
                    }
                } else {
                    os_log(.error, log: self.logger, "❌ Failed to confirm server pause after all retries")
                    completion?(false)
                }
            }
        }
    }

    // CRITICAL: Ensure SlimProto connection for audio streaming
    private func ensureSlimProtoConnection() {
        os_log(.info, log: logger, "🔧 Ensuring SlimProto connection for audio streaming...")
        
        if !connectionManager.connectionState.isConnected {
            os_log(.info, log: logger, "🔄 SlimProto not connected - reconnecting for audio stream")
            connect()
            
            // Monitor connection establishment
            var waitTime = 0
            let epoch = currentSessionEpoch
            let connectionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
                guard self.currentSessionEpoch == epoch else { timer.invalidate(); return }
                waitTime += 1
                
                if self.connectionManager.connectionState.isConnected {
                    os_log(.info, log: self.logger, "✅ SlimProto connection established for audio stream")
                    timer.invalidate()
                    
                    // Send status to activate audio streaming
                    self.client.sendStatus("STMt")
                    
                    // Start server time sync for position tracking
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        // Server time sync will continue automatically
                    }
                    
                } else if waitTime >= 15 {
                    os_log(.error, log: self.logger, "❌ SlimProto connection failed - audio may not work")
                    timer.invalidate()
                }
            }
        } else {
            os_log(.info, log: logger, "✅ SlimProto already connected")
            
            // Send heartbeat to ensure connection is working
            client.sendStatus("STMt")
            
            // Trigger server time sync
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                // Server time sync will continue automatically
            }
        }
    }
}


// MARK: - Metadata Integration
extension SlimProtoCoordinator {
    
    private func fetchCurrentTrackMetadata() {
        let playerID = settings.playerMACAddress

        // Stamp this fetch. The response is only applied if it's still the newest
        // one we've seen succeed (see lastAppliedMetadataSeq in parseTrackMetadata).
        metadataFetchSeq += 1
        let seq = metadataFetchSeq

        // SIMPLIFIED: Use Material skin's minimal tag set for efficiency
        let jsonRPC = [
            "id": 1,
            "method": "slim.request",
            "params": [
                playerID,
                [
                    "status", "-", "1",
                    // Material skin tags: basic metadata + artwork + streaming info
                    "tags:cdegilopqrstuyAABEGIKNPSTV"
                ]
            ]
        ] as [String : Any]
        
        guard let jsonData = try? JSONSerialization.data(withJSONObject: jsonRPC) else {
            os_log(.error, log: logger, "Failed to create enhanced metadata request")
            return
        }
        
        guard let url = URL(string: settings.buildURLString(path: "/jsonrpc.js")) else {
            os_log(.error, log: logger, "Invalid server URL for the metadata request")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(settings.customUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = jsonData
        request.timeoutInterval = 5.0

        // Add HTTP Basic Authentication if configured
        if let authHeader = settings.generateAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        let started = Date()
        let task = URLSession.lms.dataTask(with: request) { data, response, error in
            self.noteCommandResult(started: started, response: response, error: error)
            if let error = error {
                os_log(.error, log: self.logger, "Enhanced metadata request failed: %{public}s", error.localizedDescription)
                return
            }
            
            guard let data = data else {
                os_log(.error, log: self.logger, "No enhanced metadata received")
                return
            }

            self.parseTrackMetadata(data: data, seq: seq)
        }
        
        task.resume()
        os_log(.debug, log: logger, "🌐 Requesting enhanced track metadata")
    }
    
    /// The flattened result of one metadata response, ready to apply. Decoupling
    /// parse (JSON → struct) from apply (struct → managers) lets the last-write-wins
    /// guard be unit-tested with crafted seq values and no network/JSON.
    struct ParsedTrackMetadata {
        let title: String
        let artist: String
        let album: String
        let duration: Double?          // nil = preserve existing
        let bitrate: String?           // nil = LMS has no bitrate for this source
        let artworkURL: String?        // nil = no artwork (clears the cover)
    }

    /// A `duration` from a status playlist_loop entry. LMS sends a number for
    /// library tracks but a string for some remote sources ("227" from Radio
    /// Paradise, "0" from a plain radio stream), so accept both.
    static func durationValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    /// Title, artist and album lines for the lock screen, Control Center, CarPlay
    /// and tvOS Now Playing, from one `status` playlist_loop entry. A missing
    /// artist or album stays empty rather than a placeholder. For internet radio
    /// with no album, LMS sends the station name as `remote_title` (tag N). It
    /// sends it only for a remote stream with no duration (Slim/Control/Queries.pm,
    /// tag N), so no remote/duration check is needed here; the request carries no
    /// `x` tag, so `remote` never arrives. The station fills the album line unless
    /// it repeats the title, matching LMS's own now-playing text. An empty album
    /// or station is treated as absent.
    static func nowPlayingText(from track: [String: Any]) -> (title: String, artist: String, album: String) {
        let title = track["title"] as? String ?? track["track"] as? String ?? "LyrPlay"
        let artist = track["artist"] as? String ?? track["albumartist"] as? String ?? ""
        var album = track["album"] as? String ?? ""

        if album.isEmpty,
           let station = track["remote_title"] as? String,
           !station.isEmpty,
           station != title {
            album = station
        }

        return (title, artist, album)
    }

    /// The cover URL for a status track. The LMS login is never added here:
    /// ArtworkRequest sends it as a header, to the LMS server only (bd 92bz.1).
    static func artworkURLString(from track: [String: Any], settings: SettingsManager) -> String? {
        if let artwork = track["artwork_url"] as? String, !artwork.isEmpty {
            return settings.absoluteServerURL(artwork)?.absoluteString
        } else if let coverid = track["coverid"] as? String, !coverid.isEmpty, coverid != "0" {
            return settings.absoluteServerURL("/music/\(coverid)/cover.jpg")?.absoluteString
        }
        return nil
    }

    private func parseTrackMetadata(data: Data, seq: Int) {
        do {
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let result = json["result"] as? [String: Any],
               let loop = result["playlist_loop"] as? [[String: Any]],
               let firstTrack = loop.first {

                // SIMPLIFIED: Use Material skin's straightforward metadata approach
                let (trackTitle, trackArtist, trackAlbum) = Self.nowPlayingText(from: firstTrack)

                // CRITICAL FIX: Only update duration if server explicitly provides it (Material skin approach)
                let serverDuration = Self.durationValue(firstTrack["duration"])

                // LMS-reported bitrate (the `r` tag — a pretty string like
                // "850kbps"). Authoritative; BASS's own bitrate is unreliable
                // for these decoder streams. nil for sources LMS has no
                // bitrate for (some remote streams).
                let trackBitrate = (firstTrack["bitrate"] as? String).flatMap { $0.isEmpty ? nil : $0 }

                let artworkURL = Self.artworkURLString(from: firstTrack, settings: settings)

                // Log final metadata result
                os_log(.info, log: logger, "[BOUNDARY-DRIFT] 🎵 Material-style: '%{public}s' by %{public}s%{public}s",
                       trackTitle, trackArtist, artworkURL != nil ? " [artwork]" : "")

                let parsed = ParsedTrackMetadata(
                    title: trackTitle,
                    artist: trackArtist,
                    album: trackAlbum,
                    duration: serverDuration,
                    bitrate: trackBitrate,
                    artworkURL: artworkURL
                )

                DispatchQueue.main.async {
                    self.applyParsedMetadata(parsed, seq: seq)
                }

            } else {
                os_log(.error, log: logger, "[BOUNDARY-DRIFT] Failed to parse metadata response")
            }
        } catch {
            os_log(.error, log: logger, "[BOUNDARY-DRIFT] JSON parsing error: %{public}s", error.localizedDescription)
        }
    }

    /// Synchronous last-write-wins apply for a parsed metadata response. Gates the
    /// ENTIRE apply (bitrate → info line, and title/artist/album/artwork) on the
    /// seq so a stale response can't push ANY out-of-date field. Returns `true` if
    /// applied, `false` if dropped as stale.
    /// Accepts only responses NEWER than the last one applied, so a failed newer
    /// fetch can't sentence an in-flight good response to "stale until next track."
    /// Must be called on the main thread.
    @discardableResult
    func applyParsedMetadata(_ parsed: ParsedTrackMetadata, seq: Int) -> Bool {
        guard metadataGate.admit(seq) else {
            os_log(.info, log: logger, "[BOUNDARY-DRIFT] Dropping stale metadata (seq %d <= applied %d)", seq, metadataGate.lastAdmitted)
            return false
        }

        // Previous and Next stay enabled at the queue's ends: LMS wraps around
        // there (repeat on or off), a one-item queue restarts or skips inside a
        // station, and nothing tells us when songs are added behind the last one.

        // Apply LMS's authoritative bitrate to the stream-info display.
        audioManager.updateStreamBitrate(text: parsed.bitrate)

        // Only update duration if server explicitly provides it (Material skin approach)
        if let duration = parsed.duration, duration > 0.0 {
            audioManager.updateTrackMetadata(
                title: parsed.title,
                artist: parsed.artist,
                album: parsed.album,
                artworkURL: parsed.artworkURL,
                duration: duration
            )
        } else {
            // Don't update duration - preserve existing duration
            audioManager.updateTrackMetadata(
                title: parsed.title,
                artist: parsed.artist,
                album: parsed.album,
                artworkURL: parsed.artworkURL
                // duration parameter omitted - keeps existing duration
            )
        }

        os_log(.info, log: logger, "[BOUNDARY-DRIFT] ✅ METADATA APPLIED TO LOCK SCREEN - new track info should appear now")
        return true
    }
    func connectionManagerShouldStorePosition() {
        os_log(.info, log: logger, "🔒 Connection lost - storing current position for recovery")
        
        // Save position to server for auto-resume functionality
        savePositionToServerPreferences()
    }

    func connectionManagerDidReconnectAfterTimeout() {
        os_log(.info, log: logger, "🔒 Reconnected after timeout - checking for position recovery")
        
        // Wait a moment for connection to stabilize
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            // Server auto-resume handles position recovery
        }
    }




    // MARK: - Volume Control
    func setPlayerVolume(_ volume: Float, fixed: Bool) {
        audioManager.setVolume(volume)
        if fixed || listenerVolume?.source != volumeSource { listenerVolume = nil }
        listenerVolume?.received(volume)
        volumeQuestion?.task?.cancel()
        volumeQuestion = nil
        if !fixed { askForListenerVolume() }
    }

    private var volumeSource: String { "\(statusPollServer) \(settings.playerMACAddress)" }

    /// The frames are also the steps of LMS's fades: once they settle, ask for the volume itself.
    private func askForListenerVolume() {
        let id = UUID()
        volumeQuestion = (id, nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.volumeQuestion?.id == id, self.connectionManager.connectionState.isConnected else { return }
            let source = self.volumeSource
            let connection = self.lastConnectedAt
            let command: [String: Any] = ["id": 1, "method": "slim.request",
                                          "params": [self.settings.playerMACAddress, ["status", "-", 1, "tags:"]]]
            self.volumeQuestion?.task = self.sendJSONRPCCommandDirect(command, timeout: 5, sameOriginOnly: true) { [weak self] response in
                DispatchQueue.main.async {
                    let result = response["result"] as? [String: Any]
                    // A frame since then made the answer old.
                    guard let self = self, self.volumeQuestion?.id == id,
                          self.volumeSource == source, self.lastConnectedAt == connection,
                          Self.statusPlayerConnected(result) == true, let volume = result?["mixer volume"],
                          let number = (volume as? NSNumber)?.doubleValue ?? (volume as? String).flatMap(Double.init) else { return }
                    self.listenerVolume = ListenerVolume(source: source, volume: number)
                }
            }
        }
    }

    /// LMS faded to 0 for its pause and isn't there to fade in again.
    private func useListenerVolume() {
        guard let volume = listenerVolume, volume.source == volumeSource else { return }
        audioManager.setVolume(volume.offlineGain)
        os_log(.default, log: logger, "📴 Offline: playing at volume %.3f", volume.offlineGain)
    }

    // MARK: - Synchronized Playback Control

    /// Start playback at a specific jiffies time (for multi-room audio synchronization)
    func startAtJiffies(_ targetJiffies: TimeInterval) {
        os_log(.info, log: logger, "🎯 Coordinator forwarding synchronized start to AudioManager")
        // STMs flush for sync-wait tracks now happens in
        // handleDecoderDidStartPlayback (fired by the decoder's sync-start timer
        // after BASS_ChannelPlay succeeds at the target jiffies).
        //
        // SyncController reset: jiffies-synchronized start re-anchors playback to the
        // server's clock. Any prior drift residual is meaningless across this point,
        // and the wait window for the target jiffies would otherwise be attributed
        // as phantom drift by tick()'s self-decay math.
        syncControllerReset(reason: "startAtJiffies")
        audioManager.startAtJiffies(targetJiffies)
    }

    /// Called by AudioManager when AudioStreamDecoder's BASS_ChannelPlay succeeds.
    /// Single source of truth for STMs timing on the push-stream path — matches
    /// squeezelite's `output.track_started` signal. Fires for autostart='1'
    /// (immediate, after startPlayback), autostart='0'/'2' jiffies=0 (after
    /// resumePlayback runs via didResumeStream), and autostart='0'/'2' jiffies>0
    /// (after sync-start timer fires BASS_ChannelPlay at the target time).
    // MARK: - Reconnect HELO (ride out a network drop)

    /// The server ("host:port", SlimProto) the client's socket was opened to; nil before the first attempt.
    private var socketSessionServer: String? {
        client.socketServer.map { "\($0.endpoint.host):\($0.slimProtoPort)" }
    }

    /// Whether a connect's HELO says "reconnect" (squeezelite sets it on every
    /// connect after the first). Only while we still hold the session: the
    /// same server, a track playing, paused or stalled locally, and no
    /// recovery that wants LMS's fresh-connect behaviour (app open and lock
    /// screen recoveries keep it, as tested in build 14).
    static func heloShouldReconnect(enabled: Bool, sameServerAsSession: Bool, trigger: RecoveryTrigger,
                                    playerState: String, stalled: Bool, outageHold: Bool) -> Bool {
        guard enabled, sameServerAsSession else { return false }
        switch trigger {
        case .networkRestored, .none: break
        default: return false
        }
        return playerState == "Playing" || playerState == "Paused" || stalled || outageHold
    }

    /// After a reconnect HELO LMS keeps our session and sends nothing. If the
    /// audio is still flowing from the buffer there is nothing to do; if it
    /// ran dry or the download was cut, jump to where we are (LMS won't
    /// restart on its own, so the jump can't collide with a server restart).
    /// A held decode end is settled by resolveHeldTrackEnd instead.
    private func continueAfterReconnectHelo(shouldPlay: Bool, attempt: Int = 0, generation: Int? = nil) {
        if lifeboatUsed && serverHeardRecently {
            clearHeldTrackEnd()
            jumpLMSToLifeboatPosition()
            return
        }
        guard !decodeEndHeld else { return }
        // Another recovery (the hold's watchdog, a user play) took over meanwhile.
        let generation = generation ?? recoveryGeneration
        guard generation == recoveryGeneration, !isRecoveryInProgress else { return }
        // Only a server that has answered on this connection has kept anything:
        // a socket can connect and drop again at once on a flaky path.
        guard serverHeardRecently else {
            guard attempt < 10, connectionManager.connectionState.isConnected else {
                os_log(.info, log: logger, "🔁 Reconnect HELO: server never answered on this connection - leaving it to the next reconnect")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.continueAfterReconnectHelo(shouldPlay: shouldPlay, attempt: attempt + 1, generation: generation)
            }
            return
        }
        if lifeboatUsed {
            clearHeldTrackEnd()
            jumpLMSToLifeboatPosition()
            return
        }
        if lifeboatActive && shouldPlay && audioManager.getPlayerState() == "Playing" {
            // Still on LMS's track, from its copy: LMS kept the session.
            confirmKeptSession()
            return
        }
        let stream = audioManager.pushStreamState()
        let intact = stream.connected || stream.completedNaturally
        let state = audioManager.getPlayerState()
        if stream.completedNaturally && !stream.connected && state != "Playing" && state != "Paused",
           let index = RecoveryStore.shared.index().value,
           let duration = lifeboat.track(at: index)?.duration, duration > 0,
           max(stream.decodedEndSeconds ?? 0, getCurrentTimeForSaving()) >= duration - 3 {
            // The track really ended (the plan's duration says so) and drained
            // while we were away: its STMd/STMu went out with the HELO, and LMS
            // decides (next track, or the end of the playlist). A jump to the end
            // of the track would leave LMS in "play" with nothing playing (rig O13).
            os_log(.info, log: logger, "🔁 Reconnected after the track ended and drained offline - leaving it to LMS")
            endOutageHold(reason: "track ended offline - LMS decides")
            confirmLMSMovedOn(fromIndex: index, id: lifeboat.track(at: index)?.id, duration: duration)
            return
        }
        if !shouldPlay {
            if intact {
                os_log(.info, log: logger, "🔁 Reconnected: LMS kept our paused session - nothing to restore")
            } else {
                os_log(.info, log: logger, "🔁 Reconnected paused, but the download was cut - recovering")
                performPlaylistRecovery(shouldPlay: false)
            }
            return
        }
        if intact && state == "Playing" {
            confirmKeptSession()
            return
        }
        // A frozen download that came back can take a moment to refill a dry buffer.
        if intact && attempt < 13 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self, self.outageHoldActive else { return }
                self.continueAfterReconnectHelo(shouldPlay: true, attempt: attempt + 1, generation: generation)
            }
            return
        }
        os_log(.info, log: logger, "🔁 Reconnected, audio not flowing (state %{public}s, download %{public}s) - jump to our position",
               state, intact ? "open" : "cut")
        unlessPausedOnServer {
            self.performPlaylistRecovery(shouldPlay: true)
        }
    }

    /// What to do when our audio played on through the outage and LMS kept the
    /// session. LMS may have moved on meanwhile (another controller paused,
    /// stopped or changed the song while our socket was gone: its strm never
    /// reached us, and the reconnect bit means it won't restart us), so check
    /// before calling it kept.
    enum KeptSessionCheck: Equatable {
        case kept
        case pauseLocally      // LMS paused us
        case stopLocally       // LMS stopped us
        case followServer      // LMS is on another track: play what it has
    }

    static func keptSessionCheck(serverMode: String?, serverIndex: Int?, localIndex: Int?) -> KeptSessionCheck {
        switch serverMode {
        case "pause": return .pauseLocally
        case "stop": return .stopLocally
        default: break
        }
        if let server = serverIndex, let local = localIndex, server != local { return .followServer }
        return .kept
    }

    /// Ask LMS for its state; keep the session, or have LMS send its state
    /// again now that we're connected (its own commands re-issue the strm).
    private func confirmKeptSession() {
        let statusCommand: [String: Any] = [
            "id": 1, "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1, "tags:V"]]
        ]
        let operation = beginRecoveryOperation()
        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, self.outageHoldActive, self.stillOnItsConnection(operation) else { return }
                let result = response["result"] as? [String: Any]
                let mode = result?["mode"] as? String
                let index = Self.playlistIndex(fromStatus: result)
                let local = RecoveryStore.shared.index().value
                let check = Self.keptSessionCheck(serverMode: mode, serverIndex: index, localIndex: local)
                os_log(.info, log: self.logger, "🔁 Reconnected, audio never stopped; LMS: %{public}s track %{public}s (ours %{public}s) → %{public}s",
                       mode ?? "?", index.map(String.init) ?? "?", local.map(String.init) ?? "?", String(describing: check))
                switch check {
                case .kept:
                    self.endOutageHold(reason: "reconnected - session kept")
                case .pauseLocally:
                    self.endOutageHold(reason: "paused on the server meanwhile")
                    self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                                   "params": [self.settings.playerMACAddress, ["pause", "1"]]]) { _ in }
                case .stopLocally:
                    self.endOutageHold(reason: "stopped on the server meanwhile")
                    self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                                   "params": [self.settings.playerMACAddress, ["stop"]]]) { _ in }
                case .followServer:
                    guard let index = index else { return }
                    let time = (result?["time"] as? Double) ?? 0
                    let jump: [String: Any] = [
                        "id": 1, "method": "slim.request",
                        "params": [self.settings.playerMACAddress, self.jumpCommand(
                            to: RecoveryTarget(index: index, position: time), isLive: Self.liveTrackID(fromStatus: result) != nil)]
                    ]
                    self.sendJSONRPCCommandDirect(jump) { _ in }   // the hold ends when that stream plays
                }
            }
        }
    }

    /// How many rows of the queue to read at a time when looking for a song by its id.
    private static let queueLookupPage = 500
    /// How long all the pages may take together.
    static var queueLookupLimit: TimeInterval = 10

    /// Look for the song `id` in LMS's queue: around `index` first, then page
    /// by page from the start. On main: LMS's last status answer (nil: a page
    /// got none, so nothing is known) and where the song is, as `queueIndex`
    /// (nil only after every page was read).
    private func lookUpQueue(track id: String?, near index: Int, page: Int? = nil,
                             until deadline: Date = Date().addingTimeInterval(queueLookupLimit),
                             completion: @escaping ([String: Any]?, Int?) -> Void) {
        let start = page ?? max(0, index - Self.queueLookupPage / 2)
        let command: [String: Any] = [
            "id": 1, "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", start, Self.queueLookupPage, "tags:"]]
        ]
        sendJSONRPCCommandDirect(command, timeout: min(5, max(0.1, deadline.timeIntervalSinceNow))) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                var result = response["result"] as? [String: Any]
                let tracks = Self.playlistTracks(fromStatus: result) ?? 0
                if tracks > 0, result?["playlist_loop"] == nil {
                    result?["playlist_loop"] = [[String: Any]]()  // the queue ends before this page
                }
                let place = Self.queueIndex(ofTrack: id, near: index, inStatus: result)
                let next = page == nil && start > 0 ? 0 : start + Self.queueLookupPage
                guard place == nil, next < tracks else { completion(result, place); return }
                guard Date() < deadline else { completion(nil, index); return }
                self.lookUpQueue(track: id, near: index, page: next, until: deadline, completion: completion)
            }
        }
    }

    /// Where the song we played is in LMS's queue now. LMS loads a forgotten
    /// player's queue again, and with shuffle on the order is new.
    /// - Returns: `index` when there is nothing to check with (no id, no
    ///   queue in the reply); the place nearest to `index` when the song is
    ///   in the queue; nil when it is not in the queue any more.
    static func queueIndex(ofTrack id: String?, near index: Int, inStatus result: [String: Any]?) -> Int? {
        guard let id = id, let loop = result?["playlist_loop"] as? [[String: Any]] else { return index }
        let found = loop.compactMap { item -> Int? in
            guard "\(item["id"] ?? "")" == id else { return nil }
            return playlistIndex(fromStatus: ["playlist_cur_index": item["playlist index"] as Any])
        }
        return found.min { abs($0 - index) < abs($1 - index) }
    }

    /// LMS still says "play" on the track that ended, and its time stands
    /// still: it never got the STMd (sent into a link that was already dead),
    /// so it has no next track and waits in BUFFERING for good.
    static func lmsStuckOnEndedTrack(endedIndex: Int, endedID: String?, first: [String: Any]?, second: [String: Any]?) -> Bool {
        for status in [first, second] {
            guard status?["mode"] as? String == "play", playlistIndex(fromStatus: status) == endedIndex else { return false }
            if let endedID = endedID, let current = (status?["playlist_loop"] as? [[String: Any]])?.first?["id"] {
                guard "\(current)" == endedID else { return false }
            }
        }
        guard let t1 = first?["time"] as? Double, let t2 = second?["time"] as? Double else { return false }
        return abs(t2 - t1) < 0.5
    }

    /// After "the track ended offline - LMS decides": check that LMS did
    /// decide. The STMd can be lost when the link dies between the end of the
    /// download and the end of the audio (device log 2026-12-06 20:13:54, bd
    /// v4bu); LMS then answers our STMu with BUFFERING and never moves.
    private func confirmLMSMovedOn(fromIndex index: Int, id: String?, duration: Double?) {
        let connection = lastConnectedAt
        let generation = recoveryGeneration
        let asked = Date()
        let status: [String: Any] = ["id": 1, "method": "slim.request",
                                     "params": [settings.playerMACAddress, ["status", "-", 1, "tags:"]]]
        // Still the same connection, nothing else recovering, no stream from LMS.
        let operation = beginRecoveryOperation()
        let stillOurs: () -> Bool = { [weak self] in
            guard let self = self, self.stillOnItsConnection(operation) else { return false }
            return self.lastConnectedAt == connection && self.recoveryGeneration == generation
                && !self.isRecoveryInProgress && (self.lastServerStreamStartAt ?? .distantPast) < asked
                && self.audioManager.getPlayerState() != "Playing" && self.audioManager.getPlayerState() != "Paused"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self, stillOurs() else { return }
            self.sendJSONRPCCommandDirect(status) { [weak self] first in
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    guard let self = self, stillOurs() else { return }
                    self.sendJSONRPCCommandDirect(status) { [weak self] second in
                        DispatchQueue.main.async {
                            guard let self = self, stillOurs() else { return }
                            let result = second["result"] as? [String: Any]
                            guard Self.lmsStuckOnEndedTrack(endedIndex: index, endedID: id,
                                                            first: first["result"] as? [String: Any], second: result) else { return }
                            // Past the end either way: the next track, the wrap, or the stop.
                            let duration = duration ?? (result?["duration"] as? Double) ?? 1
                            guard let next = Self.settledJumpTarget(
                                index: index, position: duration, duration: duration,
                                playlistTracks: Self.playlistTracks(fromStatus: result),
                                repeatMode: Self.playlistRepeat(fromStatus: result)) else {
                                os_log(.default, log: self.logger, "🔁 LMS never heard that track %d ended, and it was the last one - stopping it", index)
                                self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                                               "params": [self.settings.playerMACAddress, ["stop"]]]) { _ in }
                                return
                            }
                            os_log(.default, log: self.logger, "🔁 LMS never heard that track %d ended (still in play, time not moving) - starting track %d",
                                   index, next.index)
                            self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": [self.settings.playerMACAddress, [
                                "playlist", "jump", next.index, 1, 0, ["timeOffset": next.position]
                            ]]]) { _ in }
                        }
                    }
                }
            }
        }
    }

    /// LMS restarted a forgotten player (after 300s it ignores the reconnect
    /// bit: resumeOnPower(1) jumps to the position it saved when we dropped).
    /// The audio played on from our buffer after that, so the restart is
    /// behind where the user stopped hearing it. Once LMS's own restart is
    /// playing, a jump to our target can't collide with it (it's an ordinary
    /// jump, like a seek from Material); same track only.
    static func forgottenRestartNeedsJump(serverIndex: Int?, serverTime: Double, mode: String?,
                                          target: RecoveryTarget, anyTrack: Bool = false,
                                          tolerance: Double = 5) -> Bool {
        guard mode == "play", let serverIndex = serverIndex else { return false }
        if serverIndex != target.index { return anyTrack }
        return abs(serverTime - target.position) > tolerance
    }

    static var forgottenRestartMuteLimit: TimeInterval = 8
    /// LMS forgot us during the outage (> 300s) and restarts where it lost us
    /// (strm q, then s, right after the HELO), far behind the copies we
    /// played. Mute before the restart's stream is created; the correction
    /// jump to our place unmutes.
    private func muteForgottenRestartOverCopies() {
        guard !lifeboatRestartMuted, lifeboatUsed || lifeboatActive,
              client.lastHeloWasReconnect, reconnectTarget != nil,
              let connected = lastConnectedAt, Date().timeIntervalSince(connected) < 3 else { return }
        audioManager.enableSilentRecoveryMode()
        lifeboatRestartMuted = true
        liftLifeboatRestartMute(after: Self.forgottenRestartMuteLimit)  // ceiling, should the correction never run
        os_log(.info, log: logger, "🛟 LMS restarted a forgotten player over our downloaded copies - muted until we move it")
        // A pause offline ended the outage hold, so no recovery trigger will call it.
        if lifeboatPausedLocally {
            correctForgottenRestart()
        }
    }

    private func liftLifeboatRestartMute(after delay: TimeInterval = 0) {
        guard lifeboatRestartMuted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.lifeboatRestartMuted else { return }
            self.lifeboatRestartMuted = false
            if self.lifeboatPausedLocally {  // paused here: LMS's restart is not to be heard
                self.audioManager.pause()
                self.userPausePendingSince = Date()  // LMS never got that pause: its 'u' may still come
            }
            self.audioManager.disableSilentRecoveryMode()
        }
    }

    // MARK: - Paused offline, and LMS forgot us (bd c5ta)

    /// LMS restarts a player it forgot, on its own song and time, though we are
    /// paused elsewhere. A jump at once collided with that restart (its request
    /// took the jump's stream, and LMS skipped to the next song). So LMS is only
    /// stopped (a pause does nothing while it buffers), its restart is never
    /// opened, and the phone stays as it was: paused on its own audio. Play
    /// goes on from there and moves LMS, as after any offline playback.
    /// - Returns: whether a place is kept now.
    private func keepPausedPlace() -> Bool {
        dropRecoveryTargetsOfAnotherServer()
        guard lifeboatPausedLocally || reconnectedPausedOffline, lifeboatUsed || lifeboatActive, !lifeboatRestartMuted, !silentRecoveryOwnsMute,
              client.lastHeloWasReconnect, let target = reconnectTarget, let song = reconnectTargetTrack,
              let connected = lastConnectedAt, Date().timeIntervalSince(connected) < 3,
              lifeboatJumpConnection != connected, settings.loadSyncGroupID() == nil else { return false }
        reconnectTarget = nil
        os_log(.default, log: logger, "🔖 LMS forgot us while we were paused offline - stopping it, keeping track %d at %.1f",
               target.index, target.position)
        pausedPlace = PausedPlace(id: song.id, index: target.index)
        stopLMSForPausedPlace()
        return true
    }

    /// LMS's 'u' is then for a stream we did not open.
    var keepsPausedPlace: Bool { pausedPlace != nil }

    /// LMS's strm 's' (`open`) or 'q'/'f' (nil) while a place is kept: not
    /// carried out. True = held.
    private func holdForPausedPlace(_ open: (() -> Void)?) -> Bool {
        guard pausedPlace != nil || keepPausedPlace() else { return false }
        heldStream = open
        if pausedPlace?.lmsPlays == true {   // stopped there again, or another song: newer than that Play
            pausedPlace?.lmsPlays = false
            pausedPlace?.leaving = false
            pausedPlace?.skip = nil
            pauseOffline()
        }
        if open != nil { pausedPlace?.leaving = false }   // first: what does LMS play now
        os_log(.default, log: logger, "🔖 LMS %{public}s while our paused place is kept - held", open == nil ? "stopped" : "started a stream")
        if open == nil {
            proceedFromPausedPlace()   // what was pressed while that stream was looked into
        } else if pausedPlace?.stopConfirmed == true {
            lookIntoHeldStream()
        }
        return true
    }

    /// Once per connection, and every 2 s until LMS answers.
    private func stopLMSForPausedPlace(retry: Bool = false) {
        guard let place = pausedPlace, let connected = lastConnectedAt, retry || place.stopSentOn != connected else { return }
        guard settings.loadSyncGroupID() == nil else {  // would stop the whole group
            pausedPlace = nil
            return
        }
        pausedPlace?.stopSentOn = connected
        pausedPlace?.stopConfirmed = false
        pausedPlace?.moving = nil
        pausedPlace?.leaving = false
        pausedPlace?.lmsPlays = false
        let operation = beginRecoveryOperation()
        sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                  "params": [settings.playerMACAddress, ["stop"]]]) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, self.pausedPlace?.token == place.token, self.stillOnItsConnection(operation) else { return }
                guard response["result"] != nil else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self = self, self.pausedPlace?.token == place.token, self.stillOnItsConnection(operation) else { return }
                        self.stopLMSForPausedPlace(retry: true)
                    }
                    return
                }
                os_log(.default, log: self.logger, "🔖 LMS is stopped - the paused place waits for Play")
                self.pausedPlace?.stopConfirmed = true
                if self.lifeboatPausedLocally { self.connectionManager.persistForPlayback = false }
                if self.heldStream != nil { self.lookIntoHeldStream() }
                self.moveLMSToPausedSong()
            }
        }
    }

    /// LMS is stopped: do what was pressed on the phone meanwhile.
    private func proceedFromPausedPlace() {
        guard let place = pausedPlace, place.stopConfirmed, place.moving == nil, !place.leaving else { return }
        if let skip = place.skip {
            pausedPlace?.leaving = true
            skipFromPausedPlace(skip)
        } else if !lifeboatPausedLocally {
            os_log(.default, log: logger, "🔖 Play - moving LMS to our place")
            pausedPlace?.leaving = true
            lifeboatJumpConnection = nil
            jumpLMSToLifeboatPosition()
        }
    }

    /// `work`, if the same place is still kept on the same connection.
    private func whilePausedPlaceIsKept(_ place: PausedPlace, on operation: RecoveryOperation, after delay: TimeInterval,
                                        _ work: @escaping (SlimProtoCoordinator) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.pausedPlace?.token == place.token, self.stillOnItsConnection(operation) else { return }
            work(self)
        }
    }

    /// Next and Previous count from the paused song, wherever LMS is.
    private func skipFromPausedPlace(_ skip: String) {
        guard let place = pausedPlace else { return }
        let operation = beginRecoveryOperation()
        lookUpQueue(track: place.id, near: place.index) { [weak self] result, index in
            guard let self = self, let now = self.pausedPlace, now.token == place.token, now.leaving, now.skip == skip,
                  self.stillOnItsConnection(operation) else { return }
            guard let result = result else {
                self.whilePausedPlaceIsKept(place, on: operation, after: 2) {
                    guard $0.pausedPlace?.skip == skip, $0.pausedPlace?.leaving == true else { return }
                    $0.skipFromPausedPlace(skip)
                }
                return
            }
            os_log(.default, log: self.logger, "🔖 %{public}s - leaving the paused place", skip)
            guard let index = index, let tracks = Self.playlistTracks(fromStatus: result), tracks > 0 else {
                self.abandonLifeboat(stopLocal: true)   // no longer in the queue
                self.sendJSONRPCCommand(skip)
                return
            }
            self.dropPausedPlace(reason: "skipped")
            let target = (index + (skip == "next" ? 1 : -1) + tracks) % tracks
            self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": [
                self.settings.playerMACAddress, ["playlist", "jump", target, 1, 0]
            ]]) { _ in }
        }
    }

    /// From here on the phone plays what LMS starts.
    private func dropPausedPlace(reason: String) {
        pausedPlace = nil
        lifeboatPausedLocally = false
        endOutageHold(reason: reason)
        stopStream(freeCopyAudio: true)
    }

    /// Put the stopped LMS on the paused song, without playing: Material shows
    /// it, and Play and Next there go from it.
    private func moveLMSToPausedSong(attempt: Int = 0) {
        guard let place = pausedPlace, place.stopConfirmed else { return }
        guard lifeboatPausedLocally, place.skip == nil else { proceedFromPausedPlace(); return }  // these look the song up themselves
        let operation = beginRecoveryOperation()
        let retry = { [weak self] in
            guard attempt < 5 else { return }
            self?.whilePausedPlaceIsKept(place, on: operation, after: 2) { $0.moveLMSToPausedSong(attempt: attempt + 1) }
        }
        lookUpQueue(track: place.id, near: place.index) { [weak self] result, index in
            guard let self = self, let now = self.pausedPlace, now.token == place.token, now.stopConfirmed,
                  !now.leaving, now.moving == nil, self.stillOnItsConnection(operation) else { return }
            guard self.lifeboatPausedLocally, self.heldStream == nil else { return }  // something newer decides
            guard let result = result else { retry(); return }
            guard let index = index else {
                os_log(.default, log: self.logger, "🔖 The paused song is no longer in LMS's queue - following the server")
                self.abandonLifeboat(stopLocal: true)
                return
            }
            self.pausedPlace?.index = index
            // On a player that is not stopped the move would play.
            guard result["mode"] as? String == "stop", Self.playlistIndex(fromStatus: result) != index else { return }
            let move = UUID()
            self.pausedPlace?.moving = move
            self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request", "params": [
                self.settings.playerMACAddress, ["playlist", "jump", index, 1, 1]
            ]]) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self = self, self.pausedPlace?.moving == move else { return }
                    self.pausedPlace?.moving = nil
                    self.proceedFromPausedPlace()
                    if response["result"] == nil { retry() }
                }
            }
        }
    }

    /// LMS started a stream and has carried out our stop. Asked now, it says
    /// whether that was its restart (it is stopped) or a person's doing.
    private func lookIntoHeldStream() {
        guard let place = pausedPlace else { return }
        let status: [String: Any] = ["id": 1, "method": "slim.request",
                                     "params": [settings.playerMACAddress, ["status", "-", 1, "tags:"]]]
        let operation = beginRecoveryOperation()
        let asked = heldStreamSerial
        sendJSONRPCCommandDirect(status, timeout: 2.0) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, let now = self.pausedPlace, now.token == place.token, self.stillOnItsConnection(operation),
                      asked == self.heldStreamSerial, let open = self.heldStream else { return }
                guard let result = response["result"] as? [String: Any], let mode = result["mode"] as? String else {
                    self.whilePausedPlaceIsKept(place, on: operation, after: 1) {
                        if asked == $0.heldStreamSerial { $0.lookIntoHeldStream() }
                    }
                    return
                }
                if mode != "play" {
                    self.heldStream = nil
                    if mode == "stop" {
                        self.proceedFromPausedPlace()
                    } else {   // paused at once: its 'u' would find no stream here
                        self.stopLMSForPausedPlace(retry: true)
                    }
                    return
                }
                if Self.startsPausedSong(id: now.id, index: now.index, reported: self.getCurrentAudioTime(), status: result) {
                    // Play in Material starts the stopped song at 0:00.
                    self.heldStream = nil
                    self.pausedPlace?.lmsPlays = true
                    os_log(.default, log: self.logger, "🔖 Play on LMS")
                    if self.lifeboatPausedLocally, now.skip == nil { self.resumeOfflineFromPause() }
                    self.proceedFromPausedPlace()
                    return
                }
                os_log(.default, log: self.logger, "🔖 LMS plays something else - leaving the paused place")
                self.dropPausedPlace(reason: "LMS plays something else")
                open()
            }
        }
    }

    /// LMS's time is where its stream starts plus the time the player `reported`,
    /// and we still report our paused audio: "from 0:00" reads as either.
    static func startsPausedSong(id: String, index: Int, reported: Double, status: [String: Any]?) -> Bool {
        guard let status = status, status["sync_master"] == nil, status["sync_slaves"] == nil,
              playlistIndex(fromStatus: status) == index,
              let song = (status["playlist_loop"] as? [[String: Any]])?.first?["id"], "\(song)" == id else { return false }
        let time = (status["time"] as? NSNumber)?.doubleValue ?? 0
        return time < 3 || abs(time - reported) < 6   // LMS adds the seconds since our last report
    }

    /// How long a restart from LMS runs before `correctForgottenRestart` asks where it is.
    static var forgottenRestartWait: TimeInterval = 3
    /// (Not private, like `reconnectTarget` and `lifeboatPausedLocally`: tests.)
    func correctForgottenRestart() {
        dropRecoveryTargetsOfAnotherServer()
        guard pausedPlace == nil else { return }
        guard let saved = reconnectTarget else { liftLifeboatRestartMute(); return }
        // The target is an index into the queue of the server the app was
        // on when the HELO went out: every later step is for that server.
        let operation = beginRecoveryOperation()
        reconnectTarget = nil
        let played = reconnectTargetTrack
        let anyTrack = reconnectTargetFromLifeboat
        let pausedOffline = lifeboatPausedLocally
        let pauseBefore = userPauseIntent
        if pausedOffline { lifeboatJumpConnection = lastConnectedAt }  // the one move on this connection
        // Muted: no need to let the restart run long (it only has to be playing).
        // Paused offline: nothing to wait for, the silent recovery lands paused.
        let delay = pausedOffline ? 0 : (lifeboatRestartMuted ? 1.5 : Self.forgottenRestartWait)
        // Paused offline this goes on without an answer from the server, so an
        // ended session (Reset All Settings) has to stop it here.
        let epoch = currentSessionEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.currentSessionEpoch == epoch else { return }
            guard self.stillOnItsConnection(operation) else { self.liftLifeboatRestartMute(); return }
            self.lookUpQueue(track: played?.id, near: saved.index) { [weak self] result, place in
                guard let self = self, self.currentSessionEpoch == epoch else { return }
                guard self.stillOnItsConnection(operation) else { self.liftLifeboatRestartMute(); return }
                // A pause pressed since the correction started wins.
                let pausedOffline = pausedOffline || (self.userPauseIntent != nil && self.userPauseIntent != pauseBefore)
                if result == nil && !pausedOffline { self.liftLifeboatRestartMute(); return }
                let time = (result?["time"] as? Double) ?? 0
                let mode = result?["mode"] as? String
                let index = Self.playlistIndex(fromStatus: result)
                // The queue was loaded again: our song by its id, not by its old index
                // (without an answer that is all `place` is).
                guard result != nil, let targetIndex = place else {
                    os_log(.default, log: self.logger, "🔁 LMS forgot us and the track we played %{public}s - following the server",
                           result == nil ? "could not be looked up" : "is no longer in its queue")
                    if pausedOffline {
                        self.audioManager.pause()
                        self.userPausePendingSince = Date()
                        self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                                       "params": [self.settings.playerMACAddress, ["pause", 1]]]) { _ in }
                    }
                    self.liftLifeboatRestartMute(after: pausedOffline ? 1.0 : 0)
                    self.abandonLifeboat(stopLocal: false)
                    return
                }
                if targetIndex != saved.index {
                    os_log(.default, log: self.logger, "🔁 LMS forgot us and loaded its queue again: the track we played moved %d → %d",
                           saved.index, targetIndex)
                }
                let target = RecoveryTarget(index: targetIndex, position: saved.position)
                if pausedOffline {
                    // Paused on the phone while offline: land paused at our place (the
                    // silent recovery mutes, jumps and pauses; it owns the mute now).
                    os_log(.info, log: self.logger, "🔁 LMS forgot us while we were paused offline - restoring paused: track %d at %.1f",
                           target.index, target.position)
                    self.lifeboatRestartMuted = false
                    self.userPausePendingSince = nil  // the silent recovery needs its own 'u'
                    RecoveryStore.shared.save(index: target.index, position: target.position, at: Date())
                    // LMS's restart says "play": still land paused (review H5).
                    self.performPlaylistRecovery(shouldPlay: false, landPausedEvenIfPlaying: true)
                    return
                }
                let atStation = self.reconnectTargetIsLive && index == target.index   // plays from now: nothing to correct
                guard !atStation, Self.forgottenRestartNeedsJump(serverIndex: index, serverTime: time, mode: mode,
                                                     target: target, anyTrack: anyTrack) else {
                    self.liftLifeboatRestartMute()
                    os_log(.info, log: self.logger, "🔁 LMS restart at %.1f (track %{public}s, %{public}s) - no correction (target track %d at %.1f)",
                           time, index.map(String.init) ?? "?", mode ?? "?", target.index, target.position)
                    return
                }
                // The audio stopped at the very end of a track: the next one, or
                // the end of the playlist (a jump to the end leaves LMS in "play"
                // with nothing playing, rig O21).
                guard let settled = Self.settledJumpTarget(
                    index: target.index, position: target.position,
                    duration: played?.duration ?? self.lifeboat.track(at: saved.index)?.duration,
                    playlistTracks: Self.playlistTracks(fromStatus: result),
                    repeatMode: Self.playlistRepeat(fromStatus: result)) else {
                    os_log(.info, log: self.logger, "🔁 LMS forgot us and restarted at %.1f, but the playlist had ended - stopping it", time)
                    self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                                   "params": [self.settings.playerMACAddress, ["stop"]]]) { [weak self] _ in
                        DispatchQueue.main.async { self?.liftLifeboatRestartMute(after: 1.0) }
                    }
                    self.endOutageHold(reason: "playlist ended offline")
                    return
                }
                os_log(.info, log: self.logger, "🔁 LMS forgot us and restarted at %.1f - jumping to where the audio stopped: track %d at %.1f",
                       time, settled.index, settled.position)
                self.simpleTimeTracker.updateFromServer(time: settled.position, playing: true)
                self.clockIsThisServers()
                self.suppressServerTimePollsUntil = Date().addingTimeInterval(3.0)
                let jump: [String: Any] = [
                    "id": 1, "method": "slim.request",
                    "params": [self.settings.playerMACAddress, self.jumpCommand(to: settled, isLive: self.reconnectTargetIsLive)]
                ]
                self.sendJSONRPCCommandDirect(jump) { [weak self] _ in
                    DispatchQueue.main.async { self?.liftLifeboatRestartMute(after: 1.0) }
                }
            }
        }
    }

    /// Where to put LMS when our target is at the very end of its track (the
    /// copies or the buffer ran out there): the start of the next track, the
    /// wrap for repeat-all, the same track again for repeat-one, or nil when
    /// the playlist has ended (stop it). LMS takes a jump with `timeOffset`
    /// at or past the duration as "next track", and a stream started at the
    /// end gets an STMd but never an STMu, so LMS sits in "play" for good
    /// (rig O13/O21, 2026-10-19). The start is 0.5s: a saved position of 0
    /// means "nothing to jump to" in continuePlaylistRecovery.
    static func settledJumpTarget(index: Int, position: Double, duration: Double?,
                                  playlistTracks: Int?, repeatMode: Int?) -> RecoveryTarget? {
        guard let duration = duration, duration > 0, position >= duration - 1 else {
            return RecoveryTarget(index: index, position: position)
        }
        let start = 0.5
        if repeatMode == 1 { return RecoveryTarget(index: index, position: start) }
        if let tracks = playlistTracks, index + 1 >= tracks {
            return repeatMode == 2 ? RecoveryTarget(index: 0, position: start) : nil
        }
        return RecoveryTarget(index: index + 1, position: start)
    }

    /// playlist_tracks / "playlist repeat" from a status result (strings or numbers).
    static func playlistTracks(fromStatus result: [String: Any]?) -> Int? {
        if let n = result?["playlist_tracks"] as? Int { return n }
        return Int(result?["playlist_tracks"] as? String ?? "")
    }

    static func playlistRepeat(fromStatus result: [String: Any]?) -> Int? {
        if let n = result?["playlist repeat"] as? Int { return n }
        return Int(result?["playlist repeat"] as? String ?? "")
    }

    /// The held decode end was the real end of the track: the decoded audio
    /// reaches the track's duration (within `tolerance`). With the next track
    /// decoding, its decode started at 0, so its decoded seconds are track
    /// time; with the current one, the end is the playhead's track time plus
    /// the decoded audio still waiting to play. An unknown duration (radio)
    /// counts as an end, as before.
    static func heldDecodeEndWasTrackEnd(decodingAhead: Bool, decodedEndSeconds: Double?,
                                         trackTime: Double, bufferedSeconds: Double,
                                         currentDuration: Double, nextDuration: Double,
                                         tolerance: Double = 3.0) -> Bool {
        if decodingAhead {
            guard nextDuration > 0, let end = decodedEndSeconds else { return true }
            return end >= nextDuration - tolerance
        }
        guard currentDuration > 0 else { return true }
        // Decoded up to the duration can only be the end (a stream-relative
        // figure after a seek is smaller, never larger). The tracker can lag
        // the real drain by seconds (rig O22: 256.6 of 260 → taken for a cut).
        if let end = decodedEndSeconds, end >= currentDuration - tolerance { return true }
        return trackTime + bufferedSeconds >= currentDuration - tolerance
    }

    /// Settle a held decode end after a reconnect HELO: send the STMd (and
    /// STMu) we held, or recover from the cut download.
    private func resolveHeldTrackEnd() {
        guard decodeEndHeld, !resolvingHeldTrackEnd else { return }
        resolvingHeldTrackEnd = true
        // Give a forgotten client's restart (LMS ignores the bit then) time to arrive.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.decodeEndHeld else { return }
            if self.lifeboatUsed {
                // We played later tracks from copies: LMS has to come to us.
                self.clearHeldTrackEnd()
                self.jumpLMSToLifeboatPosition()
                return
            }
            if let held = self.decodeEndHeldAt, let started = self.lastServerStreamStartAt, started > held {
                os_log(.info, log: self.logger, "📬 LMS restarted the stream itself - dropping the held decode end")
                self.clearHeldTrackEnd()
                return
            }
            // Snapshot before asking: a gapless boundary crossed while the
            // reply is on its way would mix up which track the numbers are for.
            let stream = self.audioManager.pushStreamState()
            let trackTime = self.getCurrentInterpolatedTime().time
            let buffered = self.audioManager.bufferedPlaybackSeconds()
            let localIndex = RecoveryStore.shared.index().value
            let statusCommand: [String: Any] = [
                "id": 1, "method": "slim.request",
                "params": [self.settings.playerMACAddress, ["status", "-", 2, "tags:d"]]
            ]
            self.sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self = self, self.decodeEndHeld else { return }
                    guard let result = response["result"] as? [String: Any] else {
                        if self.linkUsable {
                            // SlimProto is fine but JSON-RPC isn't: don't stall the queue on it.
                            os_log(.info, log: self.logger, "📬 No status for the held decode end, connection live - sending STMd")
                            self.sendHeldTrackEnd()
                        } else {
                            // Unreachable after all: keep it held for the reconnect (or the next server frame).
                            os_log(.info, log: self.logger, "📬 No status for the held decode end - still holding")
                            self.resolvingHeldTrackEnd = false
                        }
                        return
                    }
                    let loop = result["playlist_loop"] as? [[String: Any]] ?? []
                    func duration(_ i: Int) -> Double {
                        guard i < loop.count else { return 0 }
                        return (loop[i]["duration"] as? Double) ?? Double("\(loop[i]["duration"] ?? "")") ?? 0
                    }
                    if let local = localIndex, let server = Self.playlistIndex(fromStatus: result), local != server {
                        // LMS isn't on the track we're playing: its durations don't apply.
                        os_log(.info, log: self.logger, "📬 Held decode end: LMS is on track %d, we're on %d - recovering", server, local)
                        self.recoverFromCutDownload()
                        return
                    }
                    let ended = Self.heldDecodeEndWasTrackEnd(
                        decodingAhead: stream.decodingAhead, decodedEndSeconds: stream.decodedEndSeconds,
                        trackTime: trackTime, bufferedSeconds: buffered,
                        currentDuration: duration(0), nextDuration: duration(1))
                    os_log(.info, log: self.logger,
                           "📬 Held decode end: %{public}s (ahead %{public}s, decoded %.1f, track time %.1f + buffered %.1f, durations %.1f / %.1f)",
                           ended ? "track ended - sending STMd" : "download was cut - recovering",
                           stream.decodingAhead ? "YES" : "NO", stream.decodedEndSeconds ?? -1,
                           trackTime, buffered, duration(0), duration(1))
                    if ended {
                        self.sendHeldTrackEnd()
                    } else {
                        self.recoverFromCutDownload()
                    }
                }
            }
        }
    }

    /// The held end was a real end: send STMd (and the STMu if it drained).
    private func sendHeldTrackEnd() {
        let drained = drainHeld
        clearHeldTrackEnd()
        // The strm LMS answers with is the next track, not a forgotten player's
        // restart: don't mute it (rig O22: muted for the 8s ceiling).
        reconnectTarget = nil
        lifeboatActive = false
        if drained {
            // The push stream drained and stalled: free it, so LMS's next strm
            // creates it afresh and startPlayback sends the STMs. Pushed into
            // the stalled one, the next track resumed silently with no STMs,
            // and LMS never moved on from the old track (rig O22).
            audioManager.stopPushStreamPlayback()
        }
        sendTrackDecodeComplete(mayHold: false)
        if drained {
            // Nothing is left to play out: LMS's next strm starts fresh (see
            // sendPlaybackComplete). The STMu itself waits: right behind the
            // STMd it reads as an underrun to LMS, which restarts the CURRENT
            // track (rig O22: track 0 from 0:00). LMS answers the STMd with the
            // next track within a moment; only if nothing comes (the end of the
            // playlist) is the STMu due, and LMS then stops.
            expectingGaplessTransition = false
            let sentAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self else { return }
                if let started = self.lastServerStreamStartAt, started > sentAt { return }
                os_log(.info, log: self.logger, "📬 No stream after the held STMd - the playlist ended: sending STMu")
                self.sendPlaybackComplete()
            }
        } else if audioManager.getPlayerState() == "Playing" {
            // The tail still plays and the next track follows gaplessly:
            // nothing will "start playback" to end the hold.
            endOutageHold(reason: "reconnected - track ended normally")
        }
    }

    private func recoverFromCutDownload(tryCopy: Bool = true) {
        cutStreamStartedAt = lastServerStreamStartAt
        if tryCopy, let index = RecoveryStore.shared.index().value {
            let stream = audioManager.pushStreamState()
            if continueFromCopy(index: stream.decodingAhead ? index + 1 : index, stream: stream) { return }
        }
        clearHeldTrackEnd()
        if outageHoldActive || audioManager.getPlayerState() == "Playing" {
            beginOutageHold(reason: "download cut")  // LMS's answer counts only under a hold
            unlessPausedOnServer {
                // Playback on a live connection saves no timestamp, and
                // without one the recovery has nowhere to jump.
                let position = self.getCurrentTimeForSaving()
                if position > 0 { RecoveryStore.shared.save(position: position, at: Date()) }
                self.lastCutJump = (Date(), self.audioManager.bufferedPlaybackSeconds())
                self.performPlaylistRecovery(shouldPlay: true)
            }
        } else {
            performPlaylistRecovery(shouldPlay: false)
        }
    }

    private func clearHeldTrackEnd() {
        decodeEndHeldAt = nil
        decodeEndHeld = false
        drainHeld = false
        resolvingHeldTrackEnd = false
    }

    // MARK: - Lifeboat (ride out network loss, phase 2)

    /// Playing from copies (or paused offline) while the server is away.
    private var lifeboatHoldsSession: Bool {
        (lifeboatActive || lifeboatUsed) && !linkUsable
    }

    /// Copies may be played (whatever the network now: they were fetched earlier).
    /// Not in a sync group: our offline position would move every member (review M6).
    private var lifeboatEnabled: Bool {
        settings.lifeboatMode != 0 && settings.loadSyncGroupID() == nil
    }

    /// The stream is lossless: an original copy is then the very same audio
    /// and must match almost perfectly. A lossy stream (mp3/aac/ogg/opus)
    /// only resembles the copy, so the normal floor applies.
    static func streamFormatIsLossless(_ format: String) -> Bool {
        ["flac", "wav", "pcm", "alac", "aiff", "aif"].contains(format.lowercased())
    }

    /// Copies may be downloaded now: always (2), or not on a metered network (1).
    private var lifeboatMayDownload: Bool {
        switch settings.lifeboatMode {
        case 2: return true
        case 1: return !connectionManager.networkIsExpensive
        default: return false
        }
    }

    /// The copies follow the queue while nothing plays (bd tcr5): the 3 s
    /// status poll runs only from a stream start to a stop, so a connected
    /// idle player asks for the queue's timestamp every 10 s instead.
    private func startQueueWatch() {
        guard lifeboatEnabled, queueWatchTimer == nil else { return }
        queueWatchTimer = Timer.scheduledTimer(withTimeInterval: QueueWatchPolicy.idleInterval, repeats: true) { [weak self] _ in
            self?.fetchQueueTimestamp()
        }
        fetchQueueTimestamp()
    }

    private func stopQueueWatch() {
        queueWatchTimer?.invalidate()
        queueWatchTimer = nil
    }

    private func fetchQueueTimestamp() {
        // The 3 s poll reports the timestamp itself while it runs.
        guard lifeboatEnabled, serverTimeTimer == nil, connectionManager.connectionState.isConnected else { return }
        let command: [String: Any] = [
            "id": 1, "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1, "tags:"]]
        ]
        sendJSONRPCCommandDirect(command) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, let result = response["result"] as? [String: Any] else { return }
                self.noteQueueTimestamp(result)
            }
        }
    }

    /// LMS's `playlist_timestamp` from a status reply (absent: empty queue).
    /// The first one of a connection and every change re-plan the copies, so
    /// a queue built while stopped downloads, and a song deleted mid-track is
    /// no longer the offline "next" (avt6). The timestamp is recorded by the
    /// plan that runs, not here: a plan that is skipped or deduplicated
    /// leaves the change for the next reply to notice.
    private func noteQueueTimestamp(_ result: [String: Any]) {
        guard lifeboatEnabled, connectionIsLive else { return }  // not live: the plan would skip
        // A queue just loaded: the stream-start plan (+3 s) covers it, after
        // the hold watch has seen the stream's first seconds (rig C4).
        if let started = lastServerStreamStartAt, Date().timeIntervalSince(started) < 3.5 { return }
        let stamp = Self.queueTimestamp(from: result)
        guard QueueWatchPolicy.replans(seen: queueTimestampSeen, last: lastQueueTimestamp, current: stamp) else { return }
        os_log(.debug, log: logger, "🛟 Queue %{public}s - updating the copies", queueTimestampSeen ? "changed" : "seen")
        scheduleLifeboatPlan(after: queueTimestampSeen ? 0.5 : 1)
    }

    static func queueTimestamp(from result: [String: Any]) -> Double? {
        (result["playlist_timestamp"] as? Double)
            ?? (result["playlist_timestamp"] as? Int).map(Double.init)
            ?? (result["playlist_timestamp"] as? String).flatMap(Double.init)
    }

    /// Settings › Offline changed (mode or Download Ahead): follow the queue
    /// now, or stop asking.
    func savedMusicSettingChanged() {
        queueTimestampSeen = false
        if lifeboatEnabled {
            startQueueWatch()
            scheduleLifeboatPlan(after: 0.5)
        } else {
            stopQueueWatch()
        }
    }

    /// Settings › Audio Format changed: FLAC copies may need another format.
    func audioFormatSettingChanged() {
        formatChangedAt = Date()
        lifeboat.audioFormatSettingChanged()
        savedMusicSettingChanged()
    }

    /// `pref prioritizeNative ?` — the server pref that decides whether a
    /// player advertising FLAC gets FLAC natively (LMS default: on). Missing
    /// or failed → assume the default. Completion on the main thread.
    private func fetchServerPrioritizeNative(completion: @escaping () -> Void) {
        let command: [String: Any] = [
            "id": 1, "method": "slim.request",
            "params": ["", ["pref", "prioritizeNative", "?"]]
        ]
        let asked = serverConnectionToken
        prioritizeNativeFetchInFlight = true
        sendJSONRPCCommandDirect(command) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.prioritizeNativeFetchInFlight = false
                guard self.serverConnectionToken == asked else { return }  // another server or connection meanwhile: not its answer
                let value = (response["result"] as? [String: Any])?["_p2"]
                if let value = value {
                    self.serverPrioritizeNative = Self.prefIsOn(value)
                } else {
                    self.prioritizeNativeOneShot = true  // LMS's default, for this plan only
                }
                os_log(.info, log: self.logger, "🛟 Server prioritizeNative %{public}s%{public}s",
                       Self.prefIsOn(value) ? "on" : "off", value == nil ? " (no answer: assumed)" : "")
                completion()
            }
        }
    }

    /// `playerpref replayGainMode ?` for the copies' offline gain (bd i1qs).
    /// No answer: "track" when LMS applied a gain to the last stream, else
    /// off, so the plan never waits on it. Completion on the main thread.
    private func fetchServerReplayGainMode(completion: @escaping () -> Void) {
        let command: [String: Any] = [
            "id": 1, "method": "slim.request",
            "params": [settings.playerMACAddress, ["playerpref", "replayGainMode", "?"]]
        ]
        let asked = serverConnectionToken
        replayGainModeFetchInFlight = true
        sendJSONRPCCommandDirect(command) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.replayGainModeFetchInFlight = false
                guard self.serverConnectionToken == asked else { return }
                // `playerpref <name> ?` answers `{"result": {"_p2": "1"}}`.
                let p2 = (response["result"] as? [String: Any])?["_p2"]
                let answered = (p2 as? Int) ?? (p2 as? String).flatMap { Int($0) }
                self.serverReplayGainMode = answered ?? (self.lastStreamReplayGain > 0 ? 1 : 0)
                os_log(.info, log: self.logger, "🛟 Player replayGainMode %d%{public}s",
                       self.serverReplayGainMode ?? 0, answered == nil ? " (no answer: assumed)" : "")
                completion()
            }
        }
    }

    /// Settings › Audio changed the player's ReplayGain mode: the copies' gain follows.
    private func replayGainModeChanged(_ note: Notification) {
        guard let mode = note.userInfo?["mode"] as? Int else { return }
        serverReplayGainMode = mode
        lifeboatPlanAt = nil
        scheduleLifeboatPlan(after: 0)
    }

    /// LMS prefs come back as "1"/"0", a number, or nothing (unset = default on).
    static func prefIsOn(_ value: Any?) -> Bool {
        switch value {
        case let s as String: return !["0", "", "false"].contains(s.trimmingCharacters(in: .whitespaces).lowercased())
        case let n as NSNumber: return n.intValue != 0
        default: return true
        }
    }

    /// Ask LMS for the queue ahead and keep the copies up to date.
    private func scheduleLifeboatPlan(after delay: TimeInterval) {
        // Not in a sync group: nothing would play the copies.
        guard lifeboatEnabled else { return }
        startLifeboatWatch()
        // Planned and downloaded only for a server verified on this
        // connection (bd 92bz.3). The token is taken now, not when the plan
        // is sent: the setting turned off, another server or another
        // connection during the delay, and nothing is asked or applied.
        // Verification schedules a plan itself (`savedCopiesIdentityResolved`).
        guard let token = lifeboat.token else {
            reprobeServerIdentityIfDue()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // The plan runs on cellular too with "On Wi-Fi": it drops songs that
            // left the queue and keeps the index map right; only the bytes wait
            // (LifeboatCache checks mayDownload before each download).
            guard let self = self, self.connectionIsLive, !self.lifeboatActive else { return }
            guard self.pausedPlace == nil else { return }  // LMS may be on another song: the paused one's copy stays
            guard self.lifeboatEnabled, self.lifeboat.token == token else { return }
            if let last = self.lifeboatPlanAt, Date().timeIntervalSince(last) < 1.5 { return }
            // No FLAC has streamed from this server yet (fresh install, feature
            // turned back on, Audio Format changed): ask the server and guess
            // as LMS would before downloading anything.
            if !self.lifeboat.flacVariantLearned,
               self.serverPrioritizeNative == nil, self.prioritizeNativeOneShot == nil {
                guard !self.prioritizeNativeFetchInFlight else { return }  // its completion re-plans
                self.fetchServerPrioritizeNative { [weak self] in
                    self?.lifeboatPlanAt = nil
                    self?.scheduleLifeboatPlan(after: 0)
                }
                return
            }
            // The player's ReplayGain mode decides the copies' offline gain (bd i1qs).
            if self.serverReplayGainMode == nil {
                guard !self.replayGainModeFetchInFlight else { return }  // its completion re-plans
                self.fetchServerReplayGainMode { [weak self] in
                    self?.lifeboatPlanAt = nil
                    self?.scheduleLifeboatPlan(after: 0)
                }
                return
            }
            let prioritizeNative = self.serverPrioritizeNative ?? self.prioritizeNativeOneShot
            self.prioritizeNativeOneShot = nil
            self.lifeboat.resolveFlacVariant(prioritizeNative: prioritizeNative)
            self.lifeboatPlanAt = Date()
            let command: [String: Any] = [
                "id": 1, "method": "slim.request",
                "params": [self.settings.playerMACAddress, ["status", "-", LifeboatCache.maxTracks + 1, "tags:acdeltxuXYo"]]
            ]
            self.lifeboatPlanIssued += 1
            let issued = self.lifeboatPlanIssued
            // A plan answered by another origin (a redirect) is another server's queue.
            self.sendJSONRPCCommandDirect(command, timeout: 5.0, sameOriginOnly: true) { [weak self] response in
                DispatchQueue.main.async {
                    guard let self = self, let result = response["result"] as? [String: Any] else { return }
                    // Another server or connection meanwhile, or the copies
                    // were removed (setting Off, reset): this reply is not
                    // for what is there now and must not bring copies, or
                    // plan.json, back. Nor may an older reply follow a newer.
                    guard self.lifeboat.token == token, self.lifeboatPlanGate.admit(issued) else {
                        os_log(.default, log: self.logger, "🛟 Plan reply %d dropped - not for this server and connection, or older than the plan applied", issued)
                        return
                    }
                    self.queueTimestampSeen = true
                    self.lastQueueTimestamp = Self.queueTimestamp(from: result)
                    self.updateDownloadHold()  // the plan may start a download: hold first if the stream is behind
                    let upcoming = Self.lifeboatTracks(fromStatus: result)
                    let elapsed = (result["time"] as? Double) ?? 0
                    // The stream (and its format) is the next track's while that one waits
                    // its turn. LMS moved on in the last seconds: can't tell which, don't learn.
                    let streamTrack = self.streamIsForNextTrack ? 1 : 0
                    let clear = !self.streamIsForNextTrack || elapsed > 4
                    // A stream from before an Audio Format change (LMS keeps it across
                    // the reconnect) says nothing about what FLAC streams as now.
                    let streamIsCurrent = (self.lastServerStreamStartAt ?? .distantPast) >= (self.formatChangedAt ?? .distantPast)
                    self.lifeboat.update(upcoming: upcoming, elapsed: elapsed, streamFormat: self.currentStreamFormat,
                                         // Only this server's own stream says what its FLAC files stream as:
                                         // after a failover while stopped, the last stream was the other server's.
                                         streamSourceType: clear && streamIsCurrent && self.streamOwner == token.server
                                             && upcoming.indices.contains(streamTrack)
                                             ? upcoming[streamTrack].sourceType : nil,
                                         replayGainApplied: self.lastStreamReplayGain > 0,
                                         replayGainMode: self.serverReplayGainMode ?? (self.lastStreamReplayGain > 0 ? 1 : 0),
                                         token: token,
                                         lookahead: TimeInterval(self.settings.lifeboatMinutes * 60),
                                         mayDownload: { [weak self] in self?.lifeboatMayDownload ?? false },
                                         allowExpensive: self.settings.lifeboatMode == 2)
                }
            }
        }
    }

    static func lifeboatTracks(fromStatus result: [String: Any]) -> [LifeboatCache.Track] {
        let loop = result["playlist_loop"] as? [[String: Any]] ?? []
        func number(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) ?? Double("\(v ?? "")") }
        return loop.compactMap { item in
            guard let index = number(item["playlist index"]).map({ Int($0) }),
                  let id = item["id"].map({ "\($0)" }) else { return nil }
            return LifeboatCache.Track(
                index: index, id: id,
                title: item["title"] as? String ?? "",
                artist: item["artist"] as? String ?? "",
                album: item["album"] as? String ?? "",
                duration: number(item["duration"]) ?? 0,
                // CUE-sheet tracks share one file (url "...#start-end"): a download is the whole album.
                remote: (number(item["remote"]) ?? 0) != 0 || ((item["url"] as? String)?.contains("#") ?? false),
                replayGainDB: number(item["replay_gain"]),
                coverID: item["coverid"].map { "\($0)" },
                sourceType: (item["type"] as? String)?.lowercased(),
                albumID: item["album_id"].map { "\($0)" },
                trackNumber: number(item["tracknum"]).map { Int($0) },
                albumReplayGainDB: number(item["album_replay_gain"]))
        }
    }

    /// Once a second: the copy downloads yield the link to a stream that is
    /// behind; and a network stream that stopped delivering while we can't
    /// reach the server (dead spot, connection still open) is given up before
    /// the buffer runs dry, so the downloaded copy takes over in time.
    private func startLifeboatWatch() {
        guard lifeboatWatchTimer == nil else { return }
        lifeboatWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.lifeboatEnabled else { return }
            self.updateDownloadHold()
            // Back on Wi-Fi with "On Wi-Fi": the downloads stopped where they
            // were and nothing else restarts them (bd tcr5 review).
            let mayDownload = self.lifeboatMayDownload
            if mayDownload && !self.lifeboatCouldDownload { self.scheduleLifeboatPlan(after: 0.5) }
            self.lifeboatCouldDownload = mayDownload
            guard !self.lifeboatActive, !self.linkUsable,
                  self.audioManager.getPlayerState() == "Playing" || self.audioManager.isPushStreamStalled() else { return }
            let stream = self.audioManager.pushStreamState()
            guard stream.connected, !stream.completedNaturally,
                  self.streamIsFromCopiesServer,  // or the copy would not take over (continueFromCopy)
                  self.audioManager.bufferedPlaybackSeconds() < Self.lifeboatSwitchMargin,
                  let index = RecoveryStore.shared.index().value,
                  self.lifeboat.fileURL(forIndex: stream.decodingAhead ? index + 1 : index) != nil else { return }
            self.audioManager.abandonNetworkStream()
        }
    }

    /// The copies download over the stream's link at the stream's bitrate: on
    /// a thin link (cellular, device log 2026-10-24) the first song competes
    /// with its own copy. While the stream is behind the downloads wait (bd xrvg).
    private func updateDownloadHold() {
        let stream = audioManager.pushStreamState()
        let buffered = audioManager.bufferedPlaybackSeconds()
        let hold = DownloadHoldPolicy.holds(
            holding: lifeboat.downloadsHeld, playerState: audioManager.getPlayerState(),
            downloadOpen: stream.connected, decodeComplete: stream.completedNaturally,
            playingCopy: playingCopy != nil || lifeboatActive,
            rebuffering: rebufferPausedByServer, bufferedSeconds: buffered,
            capacitySeconds: audioManager.outputBufferCapacitySeconds())
        guard hold != lifeboat.downloadsHeld else { return }
        if hold {
            os_log(.default, log: logger, "🛟 Holding copy downloads - %.0fs of audio queued, the stream needs the link", buffered)
        } else {
            os_log(.default, log: logger, "🛟 Copy downloads go on - %.0fs of audio queued", buffered)
        }
        lifeboat.holdDownloads(hold)
    }

    /// Buffered audio left when a stalled stream is given up for its copy:
    /// room to open the file and find the switch point.
    static let lifeboatSwitchMargin: TimeInterval = 8

    /// Seconds missing before a download end on a live connection counts as a
    /// cut (a Wi-Fi → cellular cut loses minutes; a wrong duration a few seconds).
    static let onlineCutTolerance: Double = 15

    /// The decode ended because its download closed: the end of the track,
    /// or a cut (dead spot, Wi-Fi → cellular). The connection can't tell us
    /// which (it can still look live for 10s after the network died), so the
    /// track's duration does: from the downloaded-copies plan when we have
    /// it, else from LMS. True = handled here, don't send STMd now.
    private func handleDownloadEnd() -> Bool {
        let live = linkUsable
        let stream = audioManager.pushStreamState()
        if let copy = decodingCopy, !lifeboatActive {
            // A saved copy played in place of the stream ended: the end of the
            // song (a file isn't cut). Offline, the next copies carry on.
            if live { return false }
            if startLifeboatTrack(index: copy.index + 1) { return true }
            return holdDownloadEnd(askNow: false)
        }
        guard let index = RecoveryStore.shared.index().value else {
            return live ? false : holdDownloadEnd(askNow: false)
        }
        let decodingIndex = stream.decodingAhead ? index + 1 : index

        if lifeboatUsed && lifeboatActive {
            // A copy ended; LMS doesn't know where we are: keep going with the copies.
            // (LMS's own stream played on after an offline Play is cut or ended below.)
            if startLifeboatTrack(index: decodingIndex + 1) { return true }
            return holdDownloadEnd(askNow: false)  // the reconnect moves LMS to us
        }
        if lifeboatActive {
            // The copy of LMS's own track ended: a real end of the track.
            if live {
                lifeboatActive = false
                return false  // STMd: LMS carries on as usual
            }
            if startLifeboatTrack(index: decodingIndex + 1) { return true }
            return holdDownloadEnd(askNow: false)
        }

        // A silent recovery flushing the old stream to replace it isn't a cut.
        if lifeboatEnabled, !audioManager.isSilentRecoveryMuted,
           let duration = lifeboat.track(at: decodingIndex)?.duration, duration > 0 {
            // Online, LMS's duration can be a few seconds off the audio (VBR MP3
            // without a header, truncated files): only a real gap is a cut.
            let ended = Self.heldDecodeEndWasTrackEnd(
                decodingAhead: stream.decodingAhead, decodedEndSeconds: stream.decodedEndSeconds,
                trackTime: getCurrentInterpolatedTime().time, bufferedSeconds: audioManager.bufferedPlaybackSeconds(),
                currentDuration: duration, nextDuration: duration,
                tolerance: live ? Self.onlineCutTolerance : 3.0)
            if ended {
                if live { return false }  // normal end of track: STMd now
                if streamIsFromCopiesServer, startLifeboatTrack(index: decodingIndex + 1) { return true }
            } else {
                if continueFromCopy(index: decodingIndex, stream: stream) { return true }
                if live {
                    // Cut while still connected (Wi-Fi → cellular) and no copy: jump to where we are.
                    // The stream that jump brought held only what was still buffered: there is no more of this song.
                    if let last = lastCutJump, let started = lastServerStreamStartAt,
                       (0..<10).contains(started.timeIntervalSince(last.at)),
                       abs((stream.decodedEndSeconds ?? 0) - last.buffered) < 1.5 { return false }
                    os_log(.info, log: logger, "📬 Download cut while connected - recovering at our position")
                    if meantToBePlaying { beginOutageHold(reason: "download cut") }
                    decodeEndHeld = true
                    recoverFromCutDownload(tryCopy: false)
                    return true
                }
            }
        }
        // Online with nothing to compare against: a normal end, as before.
        return live ? false : holdDownloadEnd(askNow: false)
    }

    /// Hold the STMd; with `askNow`, have LMS's durations settle it now.
    private func holdDownloadEnd(askNow: Bool) -> Bool {
        decodeEndHeld = true
        decodeEndHeldAt = Date()
        os_log(.info, log: logger, "📬 Download ended - holding STMd until we know the track ended (%{public}s)",
               askNow ? "asking LMS" : "server unreachable")
        if askNow { resolveHeldTrackEnd() }
        return true
    }

    /// Continue the cut track at playlist `index` from its downloaded copy.
    private func continueFromCopy(index: Int, stream: AudioStreamDecoder.StreamState) -> Bool {
        // The stream being continued must be the copies' server's own: one
        // that arrived on a connection that was never verified is not.
        guard lifeboatEnabled, streamIsFromCopiesServer, let file = lifeboat.fileURL(forIndex: index),
              !lifeboat.copyIsUnusable(forIndex: index), let claim = claimCopy() else { return false }
        let epoch = currentSessionEpoch
        let estimate = stream.decodingAhead
            ? (stream.decodedEndSeconds ?? 0)
            : getCurrentInterpolatedTime().time + audioManager.bufferedPlaybackSeconds()
        // Right after a seek (LMS restarts the stream) the tracker may not have
        // the new position yet (3s poll): search wide. Identical audio (an
        // original copy of a lossless stream) must match almost perfectly.
        let recentlyRestarted = lastServerStreamStartAt.map { Date().timeIntervalSince($0) < 8 } ?? false
        let searchSeconds: Double = recentlyRestarted ? 60 : 8
        let identicalAudio = !lifeboat.copyIsTranscode(forIndex: index) && Self.streamFormatIsLossless(currentStreamFormat)
        let minimumConfidence: Float = identicalAudio ? 0.97 : AudioStreamDecoder.minimumMatchConfidence
        os_log(.info, log: logger, "🛟 Download cut in track %d near %.1fs - continuing from the downloaded copy (%.0fs window)",
               index, estimate, searchSeconds)
        clearHeldTrackEnd()
        lifeboatActive = true
        decodingCopy = nil  // spliced mid-song: positions stay the stream's
        audioManager.continueFromLocalFile(path: file.path, estimatedSeconds: estimate, searchSeconds: searchSeconds,
                                           minimumConfidence: minimumConfidence) { [weak self] outcome in
            guard let self = self else { return }
            // Still this copy, of this server, in this session: stopping the
            // decoder for a change of server or a reset ends the splice with
            // a failure, and what follows here would start a copy from
            // whatever folder is exposed now, or set the next session's time.
            guard self.copyOwnership.holds(claim), self.currentSessionEpoch == epoch else {
                os_log(.default, log: self.logger, "🛟 Splice into the copy of track %d ended after its server or session was left - ignored", index)
                return
            }
            switch outcome {
            case .success(let result):
                if !stream.decodingAhead {
                    // The match says exactly where the playhead is in the track.
                    let playhead = result.fileSeconds - self.audioManager.bufferedPlaybackSeconds()
                    self.simpleTimeTracker.updateFromServer(time: playhead, playing: true)
                }
            case .failure(let failure):
                if case .format = failure {
                    self.lifeboat.markCopyUnusable(forIndex: index)  // never usable; a no-match may be next time
                }
                self.lifeboatActive = false
                if self.audioManager.pushStreamState().decodingAhead {
                    // The song before still plays, and the clock is its.
                    self.copyDecodeEndHeld = true
                    self.copyToRestart = self.lifeboat.track(at: index).map { CopySource(index: index, id: $0.id) }
                    return
                }
                // A fresh start flushes what is buffered, so it begins at the
                // playhead, not at the estimate (= playhead + buffered): O26 landed 12 s ahead.
                let playhead = self.getCurrentInterpolatedTime().time
                if self.restartCopy(index: index, at: playhead) {
                    // No sample-exact splice, but the copy still plays: restart it near
                    // where the audio stopped (a small jump) rather than lose the rest
                    // of the song (tester 2026-10-21: "it just skipped a track"). The
                    // connection can look live for 10 s after a real cut, so this does
                    // not depend on liveness: online, LMS's elapsed follows the copy
                    // as after a successful splice. A rate mismatch only blocks the
                    // splice; a fresh start is fine.
                    // .default: persisted, so the rig can count it (O26); .info is memory-only.
                    os_log(.default, log: self.logger, "🛟 Restarting the copy of track %d at %.1fs (no splice: %{public}s)",
                           index, playhead, String(describing: failure))
                } else if self.linkUsable {
                    self.decodeEndHeld = true
                    self.recoverFromCutDownload(tryCopy: false)
                } else if self.startLifeboatTrack(index: index + 1) {
                    // The rest of this track is lost, but the copies that follow still play.
                    os_log(.info, log: self.logger, "🛟 Skipping the rest of track %d - the next copy follows", index)
                } else {
                    _ = self.holdDownloadEnd(askNow: false)
                }
            }
        }
        return true
    }

    /// Queue the downloaded copy of the track at `index` behind what's playing.
    /// With a song queued already, once that one plays: the decoder can mark
    /// one song start ahead.
    private func startLifeboatTrack(index: Int) -> Bool {
        guard let file = lifeboat.fileURL(forIndex: index) else {
            os_log(.info, log: logger, "🛟 No downloaded copy of track %d - waiting for the server", index)
            return false
        }
        if audioManager.pushStreamState().decodingAhead {
            copyDecodeEndHeld = true
            return true
        }
        guard claimCopy() != nil else { return false }
        let gain = lifeboatGain(index: index)
        os_log(.info, log: logger, "🛟 Offline: queuing the downloaded copy of track %d (gain %.3f)", index, gain)
        decodingCopy = lifeboat.track(at: index).map { CopySource(index: index, id: $0.id) }
        lifeboatActive = true
        lifeboatUsed = true
        connectionManager.persistForPlayback = true
        audioManager.startPushStreamPlayback(url: file.absoluteString, format: currentStreamFormat,
                                             replayGain: gain, isGapless: true, startTime: 0, waitForUnpause: false)
        return true
    }

    /// The splice into the copy failed but the copy is playable: start it fresh at
    /// `position` (a small jump). Same flags as `startLifeboatTrack`; not a user
    /// action, so a pause made elsewhere still wins at the reconnect.
    private func restartCopy(index: Int, at position: Double) -> Bool {
        guard let file = lifeboat.fileURL(forIndex: index), let track = lifeboat.track(at: index),
              claimCopy() != nil else { return false }
        copyDecodeEndHeld = false  // the song it was for is flushed
        decodingCopy = CopySource(index: index, id: track.id)
        playingCopy = decodingCopy
        lifeboatActive = true
        lifeboatUsed = true
        connectionManager.persistForPlayback = true
        audioManager.startPushStreamPlayback(url: file.absoluteString, format: currentStreamFormat,
                                             replayGain: lifeboatGain(index: index), isGapless: false,
                                             startTime: position, waitForUnpause: false)
        simpleTimeTracker.updateFromServer(time: position, duration: track.duration, playing: true)
        clockIsThisServers()   // a saved copy of this server's
        return true
    }

    /// The output drained with the server unreachable (bd sqat): play the copy
    /// of `index` from the start, with the bookkeeping a chosen song gets in
    /// `playLifeboatTrackNow` (recovery index and position, lock-screen
    /// metadata) so the next copy follows once and the reconnect moves LMS to
    /// this song (review 2026-11-03, H1). Not "newer than LMS": a drain is no
    /// user action, so a pause made elsewhere still wins at the reconnect.
    private func startCopyAfterDrain(index: Int) -> Bool {
        // After a copy, or after a stream of the copies' own server.
        guard lifeboat.server != nil, !connectionManager.isUserInitiatedDisconnect,
              decodingCopy != nil || playingCopy != nil || streamIsFromCopiesServer,
              let file = lifeboat.fileURL(forIndex: index), let track = lifeboat.track(at: index),
              claimCopy() != nil else { return false }
        os_log(.default, log: logger, "🛟 Drained with the server unreachable - starting the next song's copy (track %d)", index)
        // Drained and stalled: the copy needs a fresh push stream (as sendHeldTrackEnd).
        audioManager.stopPushStreamPlayback()
        copyDecodeEndHeld = false
        // A strm 's' arriving late starts fresh, not queued behind this copy (review M2).
        expectingGaplessTransition = false
        decodingCopy = CopySource(index: index, id: track.id)
        playingCopy = decodingCopy
        lifeboatActive = true
        lifeboatUsed = true
        connectionManager.persistForPlayback = true
        RecoveryStore.shared.save(index: index, position: 0.0, at: Date())
        audioManager.startPushStreamPlayback(url: file.absoluteString, format: currentStreamFormat,
                                             replayGain: lifeboatGain(index: index), isGapless: false,
                                             startTime: 0, waitForUnpause: false)
        simpleTimeTracker.updateFromServer(time: 0, duration: track.duration, playing: true)
        clockIsThisServers()   // a saved copy of this server's
        audioManager.updateTrackMetadata(title: track.title, artist: track.artist, album: track.album,
                                         artworkURL: lifeboat.artworkURL(forIndex: index)?.absoluteString,
                                         duration: track.duration)
        return true
    }

    /// Linear gain for the copy at `index`: LMS sends each track's gain in its
    /// strm; offline, what LMS would send from the plan's tags and the player's
    /// ReplayGain mode, capped at 0 dB (`LifeboatCache.ReplayGain`, bd i1qs).
    private func lifeboatGain(index: Int) -> Float {
        guard let track = lifeboat.track(at: index) else { return 0 }
        return LifeboatCache.ReplayGain.linear(mode: lifeboat.replayGainMode, track: track,
                                               before: lifeboat.track(at: index - 1), after: lifeboat.track(at: index + 1))
    }

    /// What the settings screen shows while we play downloaded copies offline.
    struct OfflinePlaybackStatus: Equatable {
        let title: String
        let artist: String
        let isPaused: Bool
        /// Saved music left from the playhead, counting only the copies that follow on unbroken.
        let minutesLeft: Int
    }

    /// How the copies stand against the queue, for Settings › Offline (bd
    /// tcr5). nil with Keep Playing Offline off.
    var offlineDownloadStatus: OfflineDownloadStatus? {
        guard settings.lifeboatMode != 0 else { return nil }
        let summary = lifeboat.downloadSummary
        let idle: OfflineDownloadStatus.Idle?
        if settings.loadSyncGroupID() != nil {
            idle = .syncGroup
        } else if !connectionManager.connectionState.isConnected {
            idle = .notConnected
        } else if summary.pendingCount == 0 {
            idle = .upToDate
        } else if !lifeboatMayDownload {
            idle = .waitingForWiFi
        } else if lifeboat.downloadsHeld {
            idle = .streamFirst
        } else if summary.storageFull {
            idle = .storageFull
        } else {
            idle = nil
        }
        return OfflineDownloadStatus(savedSeconds: summary.savedSeconds, plannedSeconds: summary.plannedSeconds,
                                     savedCount: summary.savedCount, plannedCount: summary.plannedCount,
                                     pendingCount: summary.pendingCount, idle: idle)
    }

    /// Non-nil while the server can't be reached and a downloaded copy is
    /// playing (or paused on the phone). Polled by the settings screen.
    var offlinePlaybackStatus: OfflinePlaybackStatus? {
        // From the moment iOS reports no network, not only once a copy takes over.
        guard lifeboatEnabled, lifeboat.server != nil, !linkUsable,
              lifeboatActive || lifeboatPausedLocally
                || ((networkUnavailable || outageHoldActive) && audioManager.getPlayerState() == "Playing"),
              let index = RecoveryStore.shared.index().value,
              let track = lifeboat.track(at: index) else { return nil }
        var seconds = Self.offlineSecondsLeft(from: index, elapsed: getCurrentInterpolatedTime().time,
                                              duration: { self.lifeboat.track(at: $0)?.duration },
                                              hasCopy: { self.lifeboat.fileURL(forIndex: $0) != nil })
        if !lifeboatActive && lifeboat.fileURL(forIndex: index) == nil {
            // LMS's stream with no copy to take over: only the buffer is left (review L9).
            seconds = audioManager.bufferedPlaybackSeconds()
        }
        return OfflinePlaybackStatus(title: track.title, artist: track.artist,
                                     isPaused: lifeboatPausedLocally || audioManager.getPlayerState() == "Paused",
                                     minutesLeft: Int((seconds / 60).rounded(.down)))
    }

    /// What the offline player (over Material) shows: Material is a page from
    /// LMS and freezes on its last state while LMS can't be reached.
    struct OfflinePlayerState: Equatable {
        struct Item: Equatable, Identifiable {
            let index: Int
            let title: String
            let artist: String
            let duration: Double
            var id: Int { index }
        }
        let current: Item
        let album: String
        let artworkPath: String?
        let elapsed: Double
        let isPlaying: Bool
        let minutesLeft: Int
        /// The saved songs after this one, in queue order, while they follow on unbroken.
        let upNext: [Item]
    }

    var offlinePlayerState: OfflinePlayerState? {
        let playing = offlinePlaybackStatus
        let offer = playing == nil ? savedMusicOffer : nil
        guard playing != nil || offer != nil,
              let index = playing != nil ? RecoveryStore.shared.index().value : offer?.index,
              let track = lifeboat.track(at: index) else { return nil }
        func item(_ t: LifeboatCache.Track) -> OfflinePlayerState.Item {
            OfflinePlayerState.Item(index: t.index, title: t.title, artist: t.artist, duration: t.duration)
        }
        var upNext: [OfflinePlayerState.Item] = []
        var next = index + 1
        while let t = lifeboat.track(at: next), lifeboat.fileURL(forIndex: next) != nil {
            upNext.append(item(t))
            next += 1
        }
        return OfflinePlayerState(
            current: item(track), album: track.album,
            artworkPath: lifeboat.artworkURL(forIndex: index)?.path,
            elapsed: playing != nil ? getCurrentInterpolatedTime().time : (offer?.position ?? 0),
            isPlaying: playing.map { !$0.isPaused } ?? false,
            minutesLeft: playing?.minutesLeft ?? offer?.minutesLeft ?? 0,
            upNext: upNext)
    }

    /// The offline player's buttons: the same handling as the lock screen's.
    func offlinePlayerCommand(_ command: String) {
        if offlinePlaybackStatus == nil, let offer = savedMusicOffer {
            // Nothing playing yet (launched offline): start the saved music.
            switch command {
            case "play": playSavedMusicOffline()
            case "next": playSavedTrackOffline(index: offer.index + 1)
            case "previous": playSavedTrackOffline(index: offer.index)
            default: break
            }
            return
        }
        _ = handleOfflineCommand(command)
    }

    /// Settings → Keep Playing Offline → Off: drop the copies (and the live plan).
    func clearSavedMusic() {
        lifeboat.removeAll()
    }

    /// Tap on a saved song in the offline player: play it from the start.
    func playSavedTrackOffline(index: Int) {
        guard !linkUsable, lifeboat.fileURL(forIndex: index) != nil else { return }
        os_log(.info, log: logger, "📴 Offline: playing the downloaded copy of track %d (chosen in the app)", index)
        prepareToPlaySavedMusic()
        if !playLifeboatTrackNow(index: index) {
            os_log(.default, log: logger, "📴 Offline: the downloaded copy of track %d could not be started", index)
        }
    }

    /// Rest of track `index`, plus each following track while its copy is downloaded.
    static func offlineSecondsLeft(from index: Int, elapsed: Double,
                                   duration: (Int) -> Double?, hasCopy: (Int) -> Bool) -> Double {
        var total = max(0, (duration(index) ?? 0) - elapsed)
        var next = index + 1
        while hasCopy(next), let length = duration(next) {
            total += length
            next += 1
        }
        return total
    }

    /// Lock screen / CarPlay / AirPods buttons while we can't reach the
    /// server: act on the phone (LMS would never get them), and have the
    /// reconnect move LMS to what we ended up doing. True = handled.
    private func handleOfflineCommand(_ command: String) -> Bool {
        // Only during an outage. A suspended app's connection is dead too, and
        // there the normal path reconnects and tells LMS (device log 2026-10-19:
        // Play after a long background played the old buffer, LMS stayed paused).
        // Playing means not suspended: a silent connection then is an outage.
        // No network at all (airplane mode) is one too, paused or not.
        // Not lifeboatUsed alone: after the copies ran out a suspended app with the
        // network fine must reconnect and tell LMS (review H6).
        guard buttonsActOnThePhone || networkUnavailable || (!linkUsable &&
              (outageHoldActive || lifeboatPausedLocally || audioManager.getPlayerState() == "Playing")) else { return false }
        let state = audioManager.getPlayerState()
        let hasLocalAudio = state == "Playing" || state == "Paused" || audioManager.isPushStreamStalled() || lifeboatActive
        guard hasLocalAudio || pausedPlace != nil, let index = RecoveryStore.shared.index().value else {
            return false
        }
        if pausedPlace != nil {
            if !connectionIsLive {
                if command != "pause" && command != "stop" { pausedPlace = nil }  // plain offline playback from here
            } else if command == "next" || command == "previous" {
                pausedPlace?.skip = command
                pausedPlace?.leaving = false   // newer than a Play on its way
                proceedFromPausedPlace()
                return true
            } else if command == "play" {
                if pausedPlace?.skip != nil {   // not carried out yet: LMS may not answer
                    pausedPlace?.skip = nil
                    pausedPlace?.leaving = false
                }
                if !lifeboatPausedLocally {   // plays already
                    proceedFromPausedPlace()
                    return true
                }
            }
        }
        switch command {
        case "pause", "stop":
            pausedPlace?.leaving = false
            pausedPlace?.skip = nil
            if heldStream != nil || pausedPlace?.lmsPlays == true {   // LMS plays: this pause is newer
                heldStream = nil
                stopLMSForPausedPlace(retry: true)
            }
            pauseOffline()
            return true
        case "play":
            guard state == "Paused" || lifeboatPausedLocally else {
                // Nothing paused here (the copies ran out): the normal path
                // reconnects and asks LMS; make sure the attempts haven't given up.
                connectionManager.resumeReconnecting(reason: "play pressed offline")
                return false
            }
            resumeOfflineFromPause()
            proceedFromPausedPlace()
            return true
        case "next":
            if playLifeboatTrackNow(index: index + 1) {
                os_log(.info, log: logger, "📴 Offline: skipped to the downloaded copy of track %d", index + 1)
            } else {
                os_log(.info, log: logger, "📴 Offline: no downloaded copy of track %d - staying", index + 1)
            }
            return true
        case "previous":
            // Back to the start of this song (earlier copies are already deleted).
            if !playLifeboatTrackNow(index: index) {
                os_log(.info, log: logger, "📴 Offline: no downloaded copy of track %d to restart", index)
            }
            return true
        default:
            return false
        }
    }

    private func pauseOffline() {
        audioManager.pause()
        lifeboatPausedLocally = true
        lifeboatUsed = true
        connectionManager.persistForPlayback = true
        let position = getCurrentTimeForSaving()
        simpleTimeTracker.updateFromServer(time: position, playing: false)
        RecoveryStore.shared.save(position: position, at: Date())
        endOutageHold(reason: "paused offline")
        os_log(.info, log: logger, "📴 Offline: paused on the phone at %.1fs", position)
    }

    /// Play on the phone from the paused buffer, then the copies: LMS isn't
    /// asked (it can't be reached). `offer`: where the caller found the saved music goes on.
    private func resumeOfflineFromPause(_ offer: SavedMusicOffer? = nil) {
        if audioManager.songAudioDropped, lifeboatEnabled, let index = offer?.index ?? RecoveryStore.shared.index().value,
           playLifeboatTrackNow(index: index, from: offer?.position ?? getCurrentTimeForSaving()) {
            os_log(.default, log: logger, "📴 Offline: the paused audio was dropped - playing the copy of track %d", index)
            return
        }
        userPausePendingSince = nil
        userPauseIntent = nil
        lifeboatPausedLocally = false
        // LMS never hears this Play: the reconnect moves it to us, over its older pause.
        lifeboatUsed = true
        savedMusicStartedOffline = true
        connectionManager.persistForPlayback = true
        beginOutageHold(reason: "playing offline")
        // Earlier attempts may have given up while nothing played (launched offline).
        connectionManager.resumeReconnecting(reason: "playing offline")
        useListenerVolume()
        audioManager.play()
        simpleTimeTracker.updateFromServer(time: getCurrentTimeForSaving(), playing: true)
        os_log(.info, log: logger, "📴 Offline: resumed on the phone")
    }

    /// How long a remote play waits for the server before the copies may play.
    /// A healthy reconnect is heard within a second or two (rig O11).
    static let copyFallbackDelay: TimeInterval = 6
    /// With no sign of a weak link yet (no connect that stayed silent), wait
    /// this long: a lost SYN on a waking cellular radio costs ~7 s (review).
    static let copyFallbackNoEvidenceDelay: TimeInterval = 12
    /// Heard once after the press, then nothing played: the link stalled.
    static let copyFallbackStalledDelay: TimeInterval = 25
    /// Stop checking after this long (the hold's own limit is longer).
    static let copyFallbackGiveUp: TimeInterval = 120

    /// A play pressed while paused with no live connection asks the server
    /// first: a suspended app with the network fine must reach LMS (rig O11).
    /// On a weak link (Wi-Fi gone, a cellular edge) the socket may connect but
    /// the server is never heard, and iOS still reports a network, so the
    /// offline buttons never took over (bd kpu0, forum 2026-10-29). The copies
    /// play when there is evidence the server can't be reached: a connect
    /// since the press that stayed silent 3 s, or 12 s of silence, or 25 s
    /// with no audio although the server was heard once (the link stalled).
    struct SilentPlayFacts: Equatable {
        var stillWaiting = true          // the outage hold of this play is on
        var localState = "Paused"
        var recoveryInProgress = false   // a jump is in flight: its completion owns the lock
        var connectionLive = false
        var copiesCoverLastPosition = true
        var sincePress: TimeInterval = 6
        var serverHeardSincePress = false
        var silentConnectFor: TimeInterval?  // a connect since the press, silent this long
        // SlimProto live but the web side dead (weak link, car 2026-11-17):
        var commandsDown = false             // JSON-RPC timing out since the press (CommandChannelLog)
        var streamSincePress = false         // LMS sent strm s/u since the press: our command got there
    }

    static func playFromCopiesAfterSilentPlay(_ f: SilentPlayFacts) -> Bool {
        guard f.stillWaiting, !f.recoveryInProgress, f.copiesCoverLastPosition,
              ["Paused", "Stopped", "No Stream"].contains(f.localState),
              f.sincePress >= copyFallbackDelay else { return false }
        if f.connectionLive {
            // SlimProto is fine, so any command that reached LMS would have
            // brought a strm within moments: none, and the web requests time
            // out, means LMS can't be told to play.
            return f.commandsDown && !f.streamSincePress
        }
        if f.serverHeardSincePress { return f.sincePress >= copyFallbackStalledDelay }
        return (f.silentConnectFor ?? 0) >= 3 || f.sincePress >= copyFallbackNoEvidenceDelay
    }

    private func scheduleCopyFallbackForPlay() {
        let state = audioManager.getPlayerState()
        lastCopyFallbackPicture = nil
        guard lifeboatEnabled, ["Paused", "Stopped", "No Stream"].contains(state) else { return }
        let check = UUID()
        copyFallbackForPlay = check
        checkCopyFallbackForPlay(check: check, pressedAt: Date(), after: Self.copyFallbackDelay)
    }

    private func checkCopyFallbackForPlay(check: UUID, pressedAt: Date, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.copyFallbackForPlay == check else { return }
            let now = Date()
            let sincePress = now.timeIntervalSince(pressedAt)
            let state = self.audioManager.getPlayerState()
            let heard = self.lastServerMessageAt.map { $0 >= pressedAt } ?? false
            var silentConnectFor: TimeInterval?
            if let connected = self.lastConnectedAt, connected >= pressedAt,
               self.connectionManager.connectionState.isConnected, !heard {
                silentConnectFor = now.timeIntervalSince(connected)
            }
            let facts = SilentPlayFacts(
                stillWaiting: self.outageHoldActive, localState: state,
                recoveryInProgress: self.isRecoveryInProgress, connectionLive: self.connectionIsLive,
                copiesCoverLastPosition: self.savedMusicFromLastPosition() != nil,
                sincePress: sincePress, serverHeardSincePress: heard, silentConnectFor: silentConnectFor,
                commandsDown: self.commandChannel.isDown(since: pressedAt),
                streamSincePress: [self.lastServerStreamStartAt, self.lastServerResumeAt].contains { ($0 ?? .distantPast) >= pressedAt })
            guard Self.playFromCopiesAfterSilentPlay(facts) else {
                // Logged when the picture changes, at .default so the in-app export keeps it.
                let picture = String(format: "hold %@, local %@, recovery %@, live %@, commands %@, strm %@, copies %@, heard %@",
                                     facts.stillWaiting ? "on" : "off", state, facts.recoveryInProgress ? "running" : "idle",
                                     facts.connectionLive ? "yes" : "no", facts.commandsDown ? "down" : "ok",
                                     facts.streamSincePress ? "yes" : "no", facts.copiesCoverLastPosition ? "yes" : "no", heard ? "yes" : "no")
                if picture != self.lastCopyFallbackPicture {
                    self.lastCopyFallbackPicture = picture
                    os_log(.default, log: self.logger, "📴 Play fallback: waiting %.0fs after the press (%{public}s)", sincePress, picture)
                }
                // Not yet: keep checking while this play still waits for audio.
                if self.outageHoldActive, ["Paused", "Stopped", "No Stream"].contains(state),
                   sincePress < Self.copyFallbackGiveUp {
                    self.checkCopyFallbackForPlay(check: check, pressedAt: pressedAt, after: 1)
                } else {
                    self.copyFallbackForPlay = nil
                }
                return
            }
            os_log(.default, log: self.logger, "📴 Play: server not reachable %.0fs after the press (heard %{public}s, live %{public}s, commands %{public}s) - playing the saved copies",
                   sincePress, heard ? "once" : "never", facts.connectionLive ? "yes" : "no", facts.commandsDown ? "down" : "ok")
            self.playCopiesForUserPlay(overLiveLink: facts.connectionLive)
        }
    }

    /// The user asked for audio and the server can't give it: the copies play,
    /// from the paused buffer or (nothing local) from the saved position.
    private func playCopiesForUserPlay(overLiveLink: Bool = false) {
        // The press's target: a late landing of its jump or play must hand
        // back to the copy, not restart LMS's stream over it.
        let pressed = audibleRecoveryTarget
        if audioManager.getPlayerState() == "Paused" && !overLiveLink {
            let offer = savedMusicFromLastPosition()
            cancelServerRecoveryForCopies()
            resumeOfflineFromPause(offer)
            return
        }
        // Over a live SlimProto link the paused buffer belongs to a stream
        // that may be stalled, not reset: its end never comes and nothing
        // would follow it. Play the copy from the paused position instead.
        guard let offer = savedMusicFromLastPosition() else { return }
        // A socket is up: whose it is must be known, as for a copy LMS's own
        // strm starts. The address recorded for the copies' server may serve
        // another LMS now, and with the web side dead nothing has said so.
        if overLiveLink && lifeboat.token == nil {
            os_log(.default, log: logger, "📴 Play: not playing the saved copies over a live connection - its server is not verified")
            return
        }
        cancelServerRecoveryForCopies()
        if overLiveLink {
            beginCopiesOverDeadCommands()
            sendJSONRPCPlayGeneration += 1  // pending plain-play retries stop
        }
        os_log(.default, log: logger, "📴 Offline: playing saved music from track %d at %.1fs", offer.index, offer.position)
        prepareToPlaySavedMusic()
        guard playLifeboatTrackNow(index: offer.index, from: offer.position) else {
            os_log(.default, log: logger, "📴 Offline: the saved copy of track %d could not be started", offer.index)
            return
        }
        if overLiveLink, let id = lifeboat.track(at: offer.index)?.id {
            let offset = pressed.map { $0.index == offer.index ? $0.position : 0 } ?? 0
            expectHandback(CopyPlaybackDecision.ExpectedHandback(index: offer.index, id: id, offset: offset), for: Self.lateJumpWindow)
        }
    }

    /// A reconnect's recovery waiting for the server would jump LMS to the old
    /// pause over the copies; the lifeboat jump moves LMS to us instead.
    /// Not recoveryGeneration: only a jump's completion or timeout clears
    /// the recovery lock, and both check it (review: the lock stayed stuck).
    private func cancelServerRecoveryForCopies() {
        copyFallbackForPlay = nil
        pendingRecoveryTrigger = .none
        audibleRecoveryTarget = nil
        holdTimeUntilRecoveryJump = false
    }

    /// Copies played or buttons handled offline: LMS doesn't know where we are.
    var offlinePlaybackOwnsRecovery: Bool { lifeboatUsed || lifeboatPausedLocally }

    /// No network at all (airplane mode, no signal), as iOS reports it.
    private var networkUnavailable: Bool { connectionManager.networkStatus == .unavailable }
    private var serverUnreachable: Bool {
        networkUnavailable || (serverUnreachableSince.map { Date().timeIntervalSince($0) > 8 } ?? false)
    }

    /// Saved music the app can play with no server (e.g. launched in a dead spot).
    struct SavedMusicOffer: Equatable {
        let index: Int
        let position: Double
        let title: String
        let minutesLeft: Int
    }

    /// Non-nil when the server can't be reached, nothing is playing, and the
    /// track we were last on has a downloaded copy. Paused counts too: a
    /// weak link (connects, never heard) is unreachable while iOS still
    /// reports a network (bd kpu0).
    var savedMusicOffer: SavedMusicOffer? {
        let state = audioManager.getPlayerState()
        guard !linkUsable, serverUnreachable || copiesOverDeadCommands,
              state == "No Stream" || state == "Stopped" || state == "Paused" else { return nil }
        return savedMusicFromLastPosition()
    }

    /// The copies from where we left off (paused: the paused position), with
    /// at least 30 s of saved music, whatever the server's state.
    private func savedMusicFromLastPosition() -> SavedMusicOffer? {
        let state = audioManager.getPlayerState()
        guard lifeboatEnabled, !lifeboatActive, !lifeboatPausedLocally,
              var index = Self.savedMusicIndex(saved: RecoveryStore.shared.index().value,
                                               planCurrent: lifeboat.currentIndex),
              lifeboat.server != nil,  // copies from the session's server (review H7; the cache exposes no other's)
              let saved = lifeboat.track(at: index) else { return nil }
        var position = state == "Paused" ? getCurrentTimeForSaving()
            : max(0, RecoveryStore.shared.position().value)
        if position > saved.duration - 2 {
            // Saved at the very end: the next track is where playback goes on.
            index += 1
            position = 0
        }
        guard let track = lifeboat.track(at: index), lifeboat.fileURL(forIndex: index) != nil else { return nil }
        let seconds = Self.offlineSecondsLeft(from: index, elapsed: position,
                                              duration: { self.lifeboat.track(at: $0)?.duration },
                                              hasCopy: { self.lifeboat.fileURL(forIndex: $0) != nil })
        guard seconds >= 30 else { return nil }
        return SavedMusicOffer(index: index, position: position, title: track.title,
                               minutesLeft: Int((seconds / 60).rounded(.down)))
    }

    /// Where saved music starts: the recovery index, or (none saved: a phone
    /// that lost it, car 2026-11-17) LMS's current track when the download
    /// plan was last made.
    static func savedMusicIndex(saved: Int?, planCurrent: Int?) -> Int? {
        saved ?? planCurrent
    }

    /// Play the saved copies from where we left off; the reconnect then moves LMS here.
    func playSavedMusicOffline() {
        guard let offer = savedMusicOffer else { return }
        if audioManager.getPlayerState() == "Paused" {
            // Paused when the server went: play on from the buffer (then the copy).
            // Not handleOfflineCommand: on a weak link iOS reports a network and
            // no outage hold is on yet (bd kpu0).
            cancelServerRecoveryForCopies()
            resumeOfflineFromPause(offer)
            return
        }
        os_log(.info, log: logger, "📴 Offline: playing saved music from track %d at %.1fs", offer.index, offer.position)
        prepareToPlaySavedMusic()
        if !playLifeboatTrackNow(index: offer.index, from: offer.position) {
            os_log(.default, log: logger, "📴 Offline: the saved copy of track %d could not be started", offer.index)
        }
    }

    /// Before starting a copy the user chose with no server.
    private func prepareToPlaySavedMusic() {
        offlinePlayerRequested = true
        // This IS the recovery: the app-open jump would start LMS's stream over it.
        pendingRecoveryTrigger = .none
        audioManager.cancelPreMute(reason: "playing saved music")
        // A fresh launch hasn't had a stream from LMS: use what the copies were made for.
        if currentStreamFormat.isEmpty { currentStreamFormat = lifeboat.streamFormat }
        // The copies continue the last session on this server: reconnect to it
        // (with the HELO reconnect bit) so LMS doesn't restart its own stream
        // over ours, and the reconnect moves LMS here.
        // (With no connection yet: the server Settings named before an
        // automatic failover that reached nothing, as for the copies.)
        if sessionServer == nil {
            sessionServer = copiesSettingsTarget.map { "\($0.endpoint.host):\($0.slimProtoPort)" }
        }
        if copiesSession == nil {
            // The copies exposed with no connection yet are this server's: the
            // one Settings named before an automatic failover that reached nothing.
            copiesSession = copiesSettingsTarget
        }
        savedMusicStartedOffline = true
        if lastStreamReplayGain == 0 && lifeboat.replayGainApplied {
            lastStreamReplayGain = 1  // only "LMS applies gain" matters to lifeboatGain
        }
    }

    /// Start the copy of track `index` now, from `position` (a skip starts at 0).
    private func playLifeboatTrackNow(index: Int, from position: Double = 0) -> Bool {
        guard let file = lifeboat.fileURL(forIndex: index), let track = lifeboat.track(at: index),
              claimCopy() != nil else { return false }
        userPausePendingSince = nil
        userPauseIntent = nil
        clearHeldTrackEnd()
        copyDecodeEndHeld = false  // the song it was for is flushed
        streamRerequest.void()  // our own copy plays now: LMS's stream is not wanted
        decodingCopy = CopySource(index: index, id: track.id)
        playingCopy = decodingCopy
        lifeboatActive = true
        lifeboatUsed = true
        savedMusicStartedOffline = true  // a skip or a chosen song: newer than LMS's state (review M3)
        connectionManager.persistForPlayback = true
        lifeboatPausedLocally = false
        RecoveryStore.shared.save(index: index, position: position, at: Date())
        beginOutageHold(reason: "playing offline")
        // Earlier attempts may have given up while nothing played (launched offline).
        connectionManager.resumeReconnecting(reason: "playing offline")
        useListenerVolume()
        audioManager.startPushStreamPlayback(url: file.absoluteString, format: currentStreamFormat,
                                             replayGain: lifeboatGain(index: index), isGapless: false,
                                             startTime: position, waitForUnpause: false)
        simpleTimeTracker.updateFromServer(time: position, duration: track.duration, playing: true)
        clockIsThisServers()   // a saved copy of this server's
        audioManager.updateTrackMetadata(title: track.title, artist: track.artist, album: track.album,
                                         artworkURL: lifeboat.artworkURL(forIndex: index)?.absoluteString,
                                         duration: track.duration)
        return true
    }

    /// Back online after playing copies: put LMS where we are (one jump per
    /// connection). Play or pause comes from what the phone is doing now, not
    /// from what a caller saw at the disconnect (review 2026-10-19, H1).
    private func jumpLMSToLifeboatPosition() {
        if let place = pausedPlace, !place.leaving {
            stopLMSForPausedPlace()
            return
        }
        guard let connected = lastConnectedAt, lifeboatJumpConnection != connected else { return }
        // The copies came from one server: on another (backup failover, a server
        // switch) their ids and indexes mean nothing there.
        guard lifeboat.server != nil else {
            os_log(.default, log: logger, "🛟 Connected to another server than the downloaded copies came from - following it")
            abandonLifeboat(stopLocal: true)
            return
        }
        lifeboatJumpConnection = connected
        // The strm q/s our jump causes is not LMS restarting a forgotten player:
        // without this it was muted for the 8s ceiling (device log 2026-10-19 05:13:47).
        reconnectTarget = nil
        let shouldPlay = !lifeboatPausedLocally && audioManager.getPlayerState() != "Paused"
        let userActedOffline = savedMusicStartedOffline
        let pauseBefore = userPauseIntent
        let position = getCurrentTimeForSaving()
        let index = RecoveryStore.shared.index().value
        let played = index.flatMap { lifeboat.track(at: $0) }
        let playedID = played?.id
        // The answer is for the server whose copies were played, on this
        // connection: another server's queue has other songs under these ids.
        let owner = lifeboat.server
        let askedOn = streamConnectionEpoch
        let operation = beginRecoveryOperation()
        let claim = copyOwnership.current
        // The queue may have changed while we were away: find the track we
        // played by its id, near the index we think it has.
        lookUpQueue(track: playedID, near: index ?? 0) { [weak self] result, place in
            guard let self = self, self.lifeboatUsed || self.lifeboatPausedLocally else { return }
            // Paused again (LMS is stopped already), or skipped.
            if let place = self.pausedPlace, !place.leaving || place.skip != nil { return }
            // A pause pressed since the lookup started wins.
            let shouldPlay = shouldPlay && (self.userPauseIntent == nil || self.userPauseIntent == pauseBefore)
            guard self.streamConnectionEpoch == askedOn, self.lifeboat.server == owner, self.isCurrent(operation) else {
                os_log(.default, log: self.logger, "🛟 The answer for the move to the saved copies is for another server or connection than now - ignored")
                return
            }
            if let now = self.copyOwnership.current, now != claim {
                // Another copy started since: the song and position asked
                // about are not what plays. Ask again for that one.
                os_log(.default, log: self.logger, "🛟 Another saved copy started while asking LMS where to move - asking again")
                self.lifeboatJumpConnection = nil
                self.jumpLMSToLifeboatPosition()
                return
            }
            if result == nil, self.connectionIsLive, self.lifeboatActive || self.lifeboatPausedLocally {
                // SlimProto up, web side dead again (a flap): carrying on would
                // jump with no answer and burn the retries. Wait for LMS again.
                os_log(.default, log: self.logger, "🛟 No answer from LMS for the move to the saved copies - waiting for it again")
                self.lifeboatJumpConnection = nil
                self.beginCopiesOverDeadCommands()
                return
            }
            var target = index
            if index != nil {
                guard let place = place else {
                    // Not in LMS's queue any more (replaced or edited elsewhere):
                    // an index into the new queue would be an unrelated song.
                    os_log(.info, log: self.logger, "🛟 The track we played is no longer in LMS's queue - following the server")
                    self.abandonLifeboat(stopLocal: true)
                    return
                }
                target = place
            }
            if let target = target, target != index {
                os_log(.info, log: self.logger, "🛟 The track we played moved in the queue: %d → %d", index ?? -1, target)
                RecoveryStore.shared.setIndex(target)
            }
            var position = position
            var stillOnPlayedTrack = false
            if let index = target {
                // The copies ran out at the end of a track: the next one, or the
                // end of the playlist (a jump to the end leaves LMS in "play" for good).
                guard let settled = Self.settledJumpTarget(
                    index: index, position: position, duration: played?.duration,
                    playlistTracks: Self.playlistTracks(fromStatus: result),
                    repeatMode: Self.playlistRepeat(fromStatus: result)) else {
                    os_log(.info, log: self.logger, "🛟 Back online after the last copy ended at the end of the playlist - stopping LMS")
                    self.sendJSONRPCCommandDirect(["id": 1, "method": "slim.request",
                                                   "params": [self.settings.playerMACAddress, ["stop"]]]) { _ in }
                    self.abandonLifeboat(stopLocal: false)
                    return
                }
                if settled.index != index {
                    os_log(.info, log: self.logger, "🛟 Track %d ended offline - moving LMS to the start of track %d", index, settled.index)
                    RecoveryStore.shared.setIndex(settled.index)
                }
                stillOnPlayedTrack = settled.index == index
                position = settled.position
                target = settled.index
            }
            os_log(.info, log: self.logger, "🛟 Back online after playing downloaded copies - moving LMS to track %{public}s at %.1fs (%{public}s)",
                   target.map(String.init) ?? "?", position, shouldPlay ? "playing" : "paused")
            RecoveryStore.shared.save(position: position, at: Date())
            self.audibleRecoveryTarget = nil
            // savedMusicStartedOffline is cleared when the jump's stream arrives
            // (didStartDirectStream): a flap before that must not lose the offline Play.
            if !shouldPlay {
                // LMS never got the offline pause (it still says "play"): land paused anyway.
                self.performPlaylistRecovery(shouldPlay: false, landPausedEvenIfPlaying: true)
            } else if !userActedOffline, result?["mode"] as? String == "pause" {
                // Nobody touched the phone offline, and LMS is paused: someone
                // paused it elsewhere during the outage. That wins.
                os_log(.info, log: self.logger, "🛟 Paused on the server during the outage - pausing here too")
                self.audioManager.pause()
                self.abandonLifeboat(stopLocal: false)
            } else {
                // A play pressed offline is newer than LMS's pause.
                if stillOnPlayedTrack, let index = target, let playedID = playedID,
                   self.playingCopy?.id == playedID, self.audioManager.getPlayerState() == "Playing" {
                    // A copy of this song plays now: the jump's strm hands back (bd 5syr).
                    self.handbackCandidate = (index, playedID, Date())
                }
                self.performPlaylistRecovery(shouldPlay: true)
            }
        }
    }

    /// Give up on the copies and follow the server as it is.
    private func abandonLifeboat(stopLocal: Bool) {
        if stopLocal && (lifeboatActive || lifeboatUsed) {
            audioManager.stop()
            decodingCopy = nil
            playingCopy = nil
            copyOwnership.ended()
            freeBufferedCopyAudio()  // given up, not paused: nothing of the copy is left to resume
        }
        clearHeldTrackEnd()
        pausedPlace = nil
        endCopiesOverDeadCommands(reason: "following the server")
        lifeboatActive = false
        lifeboatUsed = false
        lifeboatPausedLocally = false
        savedMusicStartedOffline = false
        reconnectTarget = nil
        endOutageHold(reason: "following the server")
        connectionManager.persistForPlayback = false
    }

    // MARK: - Outage Hold (bd 6lvg, 8tjj)

    /// Start the outage hold. No-op if already on: the time limit counts from
    /// the start of the outage, so repeated drops can't extend it. Main thread only.
    private func beginOutageHold(reason: String) {
        guard !outageHoldActive else { return }
        outageHoldGeneration += 1
        let generation = outageHoldGeneration
        outageHoldActive = true
        audibleRecoveryRetries = 0
        audioManager.setOutputKeepAlive(true)
        connectionManager.persistForPlayback = true
        os_log(.default, log: logger, "🔋 Outage hold ON (%{public}s)", reason)
        scheduleOutageHoldLimit(generation: generation)
        scheduleOutageHoldWatchdog(generation: generation)
        scheduleOutageHoldClock(generation: generation)
    }

    /// The hold ends after `outageHoldLimit`, unless a downloaded copy is
    /// playing: then the outage can last as long as the copies do, and we
    /// keep reconnecting.
    private func scheduleOutageHoldLimit(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.outageHoldLimit) { [weak self] in
            guard let self = self, self.outageHoldGeneration == generation else { return }
            if self.lifeboatActive && self.audioManager.getPlayerState() == "Playing" {
                os_log(.info, log: self.logger, "🛟 Outage hold limit reached while playing downloaded copies - keeping it")
                self.scheduleOutageHoldLimit(generation: generation)
                return
            }
            self.endOutageHold(reason: "time limit")
        }
    }

    /// Every 1s while the hold is on: once local audio stops flowing (buffer
    /// ran dry, stream stopped or failed), stop the time tracker. Otherwise it
    /// keeps interpolating as "playing" and NowPlayingManager keeps saving that
    /// advancing time as the recovery position, so recovery would land minutes
    /// ahead of what the user last heard.
    private func scheduleOutageHoldClock(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.outageHoldActive, self.outageHoldGeneration == generation else { return }
            let (time, playing) = self.simpleTimeTracker.getCurrentTime()
            let state = self.audioManager.getPlayerState()
            if playing && state != "Playing" {
                self.simpleTimeTracker.updateFromServer(time: time, playing: false)
                os_log(.info, log: self.logger, "🔋 Outage hold: audio not flowing - holding position at %.2f", time)
            } else if !playing && state == "Playing" && (self.lifeboatActive || self.lifeboatUsed) {
                // A saved copy plays and no server time will come: run the clock
                // from the copy. Without this, a tick that caught the copy before
                // its first samples froze the clock for the whole outage, and LMS
                // was moved back to where the copy started (rig O36, 2026-11-17).
                let position = self.audioManager.getAudioPlayerTimeForFallback()
                if position > 0 {
                    self.simpleTimeTracker.updateFromServer(time: position, playing: true)
                    os_log(.default, log: self.logger, "🔋 Outage hold: saved copy playing - clock runs again at %.2f", position)
                }
            }
            self.scheduleOutageHoldClock(generation: generation)
        }
    }

    /// Every 30s while the hold is on: connected but still no audio → retry.
    /// (Disconnected drops are handled by the reconnect → .networkRestored path.)
    private func scheduleOutageHoldWatchdog(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0) { [weak self] in
            guard let self = self, self.outageHoldActive, self.outageHoldGeneration == generation else { return }
            if self.audioManager.getPlayerState() == "Playing" && self.serverHeardRecently && !self.lifeboatUsed {
                // Audio is flowing on a live connection: nothing left to recover.
                // (Not while copies play that LMS has yet to be moved to: ending
                // the hold here dropped the pending retry of a lost jump, rig O27.)
                self.endOutageHold(reason: "playing on a live connection")
                return
            }
            if self.connectionManager.connectionState.isConnected,
               !self.isRecoveryInProgress,
               !self.serverRestartedStreamRecently {
                self.retryAudibleRecovery(reason: "still no playback")
            }
            self.scheduleOutageHoldWatchdog(generation: generation)
        }
    }

    static var recentStreamWindow: TimeInterval = 15
    /// A server stream start in the last 15s means a restart may still be
    /// opening; a recovery jump now would collide with it.
    private var serverStartedStreamRecently: Bool {
        guard let started = lastServerStreamStartAt else { return false }
        return Date().timeIntervalSince(started) < Self.recentStreamWindow
    }

    /// The same, minus a stream whose download was cut (a recovery replaces
    /// it), and minus the stream of our own silent recovery's jump: that one
    /// is paused (or being paused), not opening, so an audible recovery must
    /// jump. Device log 2026-10-25: a CarPlay Resume 3s after the app-open
    /// jump was skipped as "server started a stream", and nothing played.
    private var serverRestartedStreamRecently: Bool {
        guard serverStartedStreamRecently, let started = lastServerStreamStartAt, started != cutStreamStartedAt else { return false }
        return !Self.streamStartIsOurSilentJump(started: started, silentJumpSentAt: silentRecoveryJumpSentAt)
    }

    /// A stream start within 5s after our silent jump went out is that jump's.
    static func streamStartIsOurSilentJump(started: Date, silentJumpSentAt: Date?) -> Bool {
        guard let sent = silentJumpSentAt else { return false }
        let gap = started.timeIntervalSince(sent)
        return gap >= 0 && gap < 5
    }

    /// End the outage hold. Main thread only; no-op when not active.
    private func endOutageHold(reason: String) {
        guard outageHoldActive else { return }
        outageHoldActive = false
        outageHoldGeneration += 1  // cancels the pending time limit
        audibleRecoveryTarget = nil
        holdTimeUntilRecoveryJump = false
        audioManager.setOutputKeepAlive(false)
        // Out of step with LMS (copies or offline buttons): keep reconnecting
        // until we can move it to where we are.
        connectionManager.persistForPlayback = lifeboatUsed
        // Nothing left to resume: a later reconnect must not start playback
        // on its own (wasPlaying is recomputed at the next disconnect).
        wasPlayingBeforeDisconnect = false
        if case .networkRestored = pendingRecoveryTrigger {
            pendingRecoveryTrigger = .none
        }
        userPlayUndeliveredSince = nil
        os_log(.default, log: logger, "🔋 Outage hold OFF (%{public}s)", reason)
    }

    /// Automatic recoveries (reconnect, retries) must not override a pause
    /// made elsewhere (Material, another controller) while we were away. Runs
    /// `action` unless LMS says the player is paused; then ends the hold.
    /// Proceeds if the status query fails (the jump would fail too, and retry).
    private func unlessPausedOnServer(_ action: @escaping () -> Void) {
        unlessPausedOnServer(withStatus: { _ in action() })
    }

    /// Same, passing LMS's status result (nil if the query failed) to `action`.
    private func unlessPausedOnServer(withStatus action: @escaping ([String: Any]?) -> Void) {
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1]]
        ]
        // The answer is about the server it was asked: on another one by the
        // time it arrives, neither its pause nor the retry it allows applies.
        let operation = beginRecoveryOperation()
        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self, self.outageHoldActive, self.stillOnItsConnection(operation) else { return }
                let result = response["result"] as? [String: Any]
                let mode = result?["mode"] as? String
                if mode == "pause" {
                    let undelivered = self.userPlayUndeliveredSince.map { Date().timeIntervalSince($0) }
                    guard Self.pauseOnServerEndsRetries(userPlayUndeliveredFor: undelivered) else {
                        os_log(.default, log: self.logger, "🔁 LMS paused, but the user's Play (%.0fs ago) never reached it - retrying it",
                               undelivered ?? 0)
                        action(result)
                        return
                    }
                    self.endOutageHold(reason: "paused on server")
                    return
                }
                action(result)
            }
        }
    }

    /// PlaybackSessionController: an audio interruption began (bd 6lvg). A
    /// call or another app taking the audio ends any attempt to resume (we'd
    /// otherwise jump-and-play into it); a quick Siri request doesn't.
    func outageHoldInterruptionBegan(isSiri: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.playOverUnconfirmedPause = nil
            guard let self = self, !isSiri else { return }
            self.resumeInPlaceCheck = nil
            self.endOutageHold(reason: "audio interruption")
        }
    }

    /// An audible recovery didn't get playback going. Retry while the hold is
    /// on: now if we're connected, otherwise on the next reconnect.
    private func retryAudibleRecovery(reason: String) {
        guard outageHoldActive else { return }
        let copiesHere = lifeboatActive || lifeboatPausedLocally
        if copiesOverDeadCommands && !copiesHere {
            // The copies ran out (or were left): retry normally again.
            endCopiesOverDeadCommands(reason: "no saved copy playing")
        }
        if !copiesOverDeadCommands, copiesHere, offlinePlaybackOwnsRecovery, connectionIsLive,
           commandChannel.isDown(since: Date().addingTimeInterval(-30)) {
            // The move to the copies failed on a dead web side (SlimProto up):
            // wait for LMS to answer instead of using up the retries.
            lifeboatJumpConnection = nil
            beginCopiesOverDeadCommands()
        }
        guard !copiesOverDeadCommands else {
            // The copies play and LMS can't be told: the probe moves LMS once it can.
            os_log(.info, log: logger, "🔁 Audible recovery %{public}s - not retrying, the saved copies play until LMS answers", reason)
            return
        }
        guard connectionManager.connectionState.isConnected else {
            pendingRecoveryTrigger = .networkRestored
            os_log(.info, log: logger, "🔁 Audible recovery %{public}s - will retry on reconnect", reason)
            return
        }
        // The user's Play hasn't reached LMS because web requests time out (weak
        // link): that isn't a failed recovery, so it doesn't use up the retries.
        // Retry until the Play is delivered, up to its limit (car 2026-11-17).
        let undeliveredPlayAge = userPlayUndeliveredSince.map { Date().timeIntervalSince($0) }
        let waitingOnLink = Self.retryWaitsForCommandLink(
            userPlayUndeliveredFor: undeliveredPlayAge,
            commandsDown: userPlayUndeliveredSince.map { commandChannel.isDown(since: $0) } ?? false)
        guard audibleRecoveryRetries < Self.maxAudibleRecoveryRetries || waitingOnLink else {
            // Connected and nothing left to try: don't keep the app awake
            // playing silence for the rest of the time limit.
            os_log(.error, log: logger, "🔁 Audible recovery %{public}s - out of retries", reason)
            endOutageHold(reason: "out of retries")
            return
        }
        if waitingOnLink {
            os_log(.default, log: logger, "🔁 Audible recovery %{public}s - LMS unreachable for web requests, retrying the Play (%.0fs since it was pressed)",
                   reason, undeliveredPlayAge ?? 0)
        } else {
            audibleRecoveryRetries += 1
        }
        os_log(.info, log: logger, "🔁 Audible recovery %{public}s - retry %d/%d in 5s",
               reason, audibleRecoveryRetries, Self.maxAudibleRecoveryRetries)
        dropRecoveryTargetsOfAnotherServer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self = self, self.outageHoldActive, !self.copiesOverDeadCommands else { return }
            self.dropRecoveryTargetsOfAnotherServer()
            // A timed-out jump may still have reached the server and started a
            // stream; don't jump on top of it (the watchdog re-checks later).
            guard !self.serverRestartedStreamRecently else {
                os_log(.info, log: self.logger, "🔁 Skipping retry - server started a stream recently")
                return
            }
            self.unlessPausedOnServer {
                self.retargetRetryToPlayingCopy()
                self.performPlaylistRecovery(shouldPlay: true)
            }
        }
    }

    // MARK: - Media Services Reset (bd 27ye)

    private func currentMediaServicesSnapshot() -> MediaServicesSnapshot {
        let state = audioManager.getPlayerState()
        return MediaServicesSnapshot(
            audioPlaying: state == "Playing" || state == "Buffering" || audioManager.isPushStreamStalled(),
            outageHoldActive: outageHoldActive,
            audibleRecoveryInProgress: isRecoveryInProgress && !currentRecoveryIsSilent,
            silentRecoveryInProgress: audioManager.isSilentRecoveryMuted,
            startDroppedWhileSuspended: audioManager.startDroppedWhileSuspended)
    }

    /// AVAudioSession media services were lost: the app has no audio session
    /// until iOS posts the reset. Note what we were doing and stop using BASS
    /// output until then.
    func mediaServicesWereLost() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.mediaServicesLostSinceReinit = true
            let (time, playing) = self.simpleTimeTracker.getCurrentTime()
            if self.mediaServicesLossSnapshot == nil {
                self.mediaServicesLossSnapshot = self.currentMediaServicesSnapshot()
                self.mediaServicesLossPosition = time
            }
            os_log(.error, log: self.logger, "🔄 Media services lost (wants playback: %{public}s, at %.2f seconds)",
                   self.mediaServicesLossSnapshot?.wantsPlayback == true ? "YES" : "NO",
                   self.mediaServicesLossPosition ?? time)
            // No audio flows until the reset; stop the clock so the saved
            // recovery position doesn't run ahead of what the user heard.
            if playing {
                self.simpleTimeTracker.updateFromServer(time: time, playing: false)
            }
            self.audioManager.suspendOutputForMediaServicesLoss()

            // iOS should follow with a reset. If it doesn't, try anyway rather
            // than leave the output suspended for good.
            self.mediaServicesGeneration += 1
            let generation = self.mediaServicesGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
                guard let self = self, self.mediaServicesGeneration == generation else { return }
                os_log(.error, log: self.logger, "🔄 No media services reset 10s after loss - re-initializing anyway")
                self.recoverFromMediaServicesReset(trigger: .lossFallback)
            }
        }
    }

    /// AVAudioSession media services were reset. The new session has iOS's
    /// default category, which audiomxd refuses for background playback
    /// (error -16980, captured 2026-10-12). Re-init BASS so it sets the
    /// session up again, then resume if we were playing.
    func mediaServicesWereReset() {
        DispatchQueue.main.async { [weak self] in
            self?.recoverFromMediaServicesReset(trigger: .resetNotification)
        }
    }

    /// AudioManager: BASS re-init failed earlier and a start, play or
    /// foreground arrived; try again (lazily, not on a timer).
    func retryFailedOutputReinit() {
        DispatchQueue.main.async { [weak self] in
            self?.recoverFromMediaServicesReset(trigger: .lazyRetry)
        }
    }

    private enum MediaServicesReinitTrigger {
        case resetNotification, lossFallback, lazyRetry
    }

    private func recoverFromMediaServicesReset(trigger: MediaServicesReinitTrigger) {
        if trigger == .resetNotification,
           Self.isDuplicateReset(secondsSinceResetReinit: lastResetReinitAt.map { Date().timeIntervalSince($0) },
                                 lostSinceReinit: mediaServicesLostSinceReinit) {
            os_log(.info, log: logger, "🔄 Media services reset - duplicate of the one just handled, ignoring")
            return
        }
        mediaServicesGeneration += 1  // cancels the loss fallback
        guard !mediaServicesReinitInFlight else {
            os_log(.info, log: logger, "🔄 Media services reset - re-init already in progress")
            return
        }
        mediaServicesReinitInFlight = true
        let atLoss = mediaServicesLossSnapshot
        mediaServicesLossSnapshot = nil
        // Read before re-init frees the streams (covers a reset with no loss).
        let audioPlayingAtReset = currentMediaServicesSnapshot().audioPlaying
        let (time, playing) = simpleTimeTracker.getCurrentTime()
        if playing {
            simpleTimeTracker.updateFromServer(time: time, playing: false)
        }
        let resumePosition = mediaServicesLossPosition ?? time

        audioManager.reinitializeOutputAfterMediaServicesReset { [weak self] success in
            guard let self = self else { return }
            self.mediaServicesReinitInFlight = false
            guard success else {
                // No output device: nothing can play, so don't hold on to the
                // keep-alive and retries. AudioManager stays suspended and
                // retries on the next start, play or foreground.
                self.endOutageHold(reason: "audio re-init failed")
                return
            }
            self.mediaServicesLostSinceReinit = false
            self.mediaServicesLossPosition = nil
            self.lastResetReinitAt = trigger == .resetNotification ? Date() : nil
            var atReset = self.currentMediaServicesSnapshot()
            atReset.audioPlaying = audioPlayingAtReset
            let action = Self.mediaServicesResetAction(atLoss: atLoss, atReset: atReset)
            os_log(.error, log: self.logger, "🔄 Media services reset handled: BASS re-initialized, %{public}s",
                   action == .reinitializeAndResume ? "resuming via playlist jump" : "not resuming (paused or idle)")
            guard action == .reinitializeAndResume else { return }

            // The re-init freed any stream the server started for us, so the
            // "server started a stream recently" guard must not skip our jump.
            self.lastServerStreamStartAt = nil
            self.beginOutageHold(reason: "media services reset")
            self.unlessPausedOnServer(withStatus: { status in
                // Jump to the track LMS is on now. The saved index may be
                // gone or stale (never saved, or the 3s poll that keeps it
                // current is held off after a jump).
                // Without an index the recovery sends a plain play instead.
                if let index = Self.playlistIndex(fromStatus: status) {
                    self.setRecoveryIndexFromServer(index)
                }
                // Not the tracker: polls since the loss carry LMS's time
                // from our 0-elapsed STATs (device test 2026-10-12: 0.69s
                // instead of 2:09).
                let position = resumePosition
                if position > 0 {
                    // Seed the tracker too, so NowPlayingManager's periodic
                    // save doesn't write the poisoned time back.
                    self.simpleTimeTracker.updateFromServer(time: position, playing: false)
                    RecoveryStore.shared.save(position: position, at: Date())
                    os_log(.info, log: self.logger, "💾 Saved recovery state on media services reset: track %{public}s at %.2f seconds",
                           (RecoveryStore.shared.index().value).map(String.init) ?? "unknown", position)
                }
                self.performPlaylistRecovery(shouldPlay: true)
            })
        }
    }

    func handleDecoderDidStartPlayback() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.streamPlaybackStarted = true
            // Audio from a downloaded copy while the server is away isn't the
            // server's playback coming back: keep the hold (and the reconnects).
            if self.lifeboatHoldsSession { return }
            self.endOutageHold(reason: "playback started")
            if let generation = self.silentRecoveryPauseGeneration {
                self.sendSilentRecoveryPause(generation: generation, reason: "silent stream playing")
            }
        }
        if pendingUnpauseSTMs {
            os_log(.info, log: logger, "🎵 Flushing deferred STMs (BASS playback started)")
            client.sendStatus("STMs")
            pendingUnpauseSTMs = false
            DispatchQueue.main.async { [weak self] in self?.releaseHeldCopyDecodeEnd() }  // a handback's
        }
        // Paused while the song was opening: LMS dropped that, and takes it from the STMs on.
        if holdUnpauseForPendingUserPause() { audioManager.pause() }
    }

    // MARK: - Sync Drift Corrections

    /// Play silence for a duration (timed pause for sync drift correction).
    /// Sub-100ms corrections route through SyncController's rate-match path
    /// (inaudible); larger corrections fall through to the existing pause/resume.
    func playSilence(duration: TimeInterval) {
        let ms = duration * 1000.0
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.settings.experimentalRateMatching {
                if self.syncController.ingestPlaySilence(durationMs: ms) {
                    return  // absorbed by rate-match path
                }
            }
            os_log(.info, log: self.logger, "⏸️🔇 Coordinator forwarding play silence (%.1fms) to AudioManager", ms)
            self.audioManager.playSilence(duration: duration)
        }
    }

    /// Skip ahead by consuming buffer (sync drift correction).
    /// Sub-100ms corrections route through SyncController's rate-match path;
    /// larger corrections fall through to the existing byte-discard mechanism.
    func skipAhead(duration: TimeInterval) {
        let ms = duration * 1000.0
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.settings.experimentalRateMatching {
                if self.syncController.ingestSkipAhead(durationMs: ms) {
                    return  // absorbed by rate-match path
                }
            }
            os_log(.info, log: self.logger, "⏩ Coordinator forwarding skip ahead (%.1fms) to AudioManager", ms)
            self.audioManager.skipAhead(duration: duration)
        }
    }

    // MARK: - SyncController wiring

    private func setupSyncController() {
        syncController.positionBytesProvider = { [weak self] in
            self?.audioManager.pushStreamPositionBytes() ?? 0
        }
        syncController.nominalBytesPerSecondProvider = { [weak self] in
            self?.audioManager.nominalBytesPerSecond ?? 352800
        }
    }

    /// Called from the 1Hz playbackHeartbeatTimer block.
    fileprivate func tickSyncController() {
        guard settings.experimentalRateMatching else { return }
        syncController.tick()
    }

    /// Public reset hook for SyncController — called from lifecycle sites.
    func syncControllerReset(reason: String) {
        DispatchQueue.main.async { [weak self] in
            self?.syncController.reset(reason: reason)
        }
    }

}

// MARK: - JSON-RPC runner seam (98q.13)

/// Single-method seam over the stateless JSON-RPC direct-command path.
/// Views and models that only fire a query and parse the response depend on
/// this instead of the full coordinator, so unit tests can inject a mock
/// runner (delayed / out-of-order completions) — see SearchResultsModelTests.
protocol SlimProtoJSONRPCRunner: AnyObject {
    func sendJSONRPCCommandDirect(_ jsonRPC: [String: Any], completion: @escaping ([String: Any]) -> Void)
}

extension SlimProtoCoordinator: SlimProtoJSONRPCRunner {}

// MARK: - Playlist mode cycles (w53)

/// LMS playlist-mode toggle orderings, pure so unit tests can pin them:
/// - shuffle: 0 off → 1 songs → 2 albums → 0 (pre-existing toggleShuffleMode order)
/// - repeat:  0 off → 2 all → 1 one → 0 (Apple Music ordering)
enum PlaylistModeCycle {
    static func nextShuffle(_ current: Int) -> Int {
        switch current {
        case 1: return 2   // songs → albums
        case 2: return 0   // albums → off
        default: return 1  // off (or unknown) → songs
        }
    }

    static func nextRepeat(_ current: Int) -> Int {
        switch current {
        case 2: return 1   // all → one
        case 1: return 0   // one → off
        default: return 2  // off (or unknown) → all
        }
    }
}

// MARK: - Slow link: user pause first, STMo on starvation (bd jbbf, tes3)
extension SlimProtoCoordinator {

    /// A new stream or a stop from LMS: the underrun bookkeeping starts over.
    /// A user pause still awaiting LMS stays pending: LMS restarts a song by
    /// itself (its rebuffer gives up after 30s and jumps to the same place),
    /// and that restart's 'u' must not undo a pause the user just pressed.
    func resetSlowLinkStateForNewStream() {
        userPauseHolds = 0
        userPausePollResends = 0
        outputUnderrunReportedAt = nil
        outputUnderrunReportsThisStream = 0
        rebufferPausedByServer = false
        streamPlaybackStarted = false
        lastRebufferTelemetryLog = nil
    }

    /// The user pressed pause (lock screen, CarPlay, tvOS remote): stop the
    /// sound now and remember that LMS has yet to agree. The JSON-RPC pause
    /// follows in sendLockScreenCommand; its reply used to be the only thing
    /// that paused us, and on a slow link it comes late or not at all
    /// (device log 2026-10-24: 12s of buffering, pause pressed, LMS dropped it).
    private func pauseLocallyForUser() {
        // Pending whatever the engine holds: a song LMS is still buffering has
        // no playing stream here yet, and that is exactly the pause LMS drops.
        userPausePendingSince = Date()
        userPauseHolds = 0
        userPausePollResends = 0
        rebufferPausedByServer = false
        let state = audioManager.getPlayerState()
        guard UserPausePolicy.pausesLocally(playerState: state) else {
            audioManager.cancelPendingResumeAll()   // a drift correction would start it again
            os_log(.default, log: logger, "⏸️ User pause: engine already %{public}s - telling LMS", state)
            return
        }
        audioManager.pause()
        let time = simpleTimeTracker.getCurrentTimeDouble()
        simpleTimeTracker.updateFromServer(time: time, playing: false)
        os_log(.default, log: logger, "⏸️ User pause: paused on the phone at %.1fs (was %{public}s) - telling LMS", time, state)
    }

    /// LMS took the pause request. It answers with a 'p' only if it was playing;
    /// already paused, it stays silent, and a pause left pending would undo the
    /// next Play from Material. "play" means it dropped the pause (buffering):
    /// still pending.
    private func settlePauseLMSNeedNotAnswer(intent: UUID?) {
        guard intent != nil, userPausePendingSince != nil, userPauseIntent == intent else { return }
        // At once: LMS says "pause" before the fade that its 'p' waits for, and a
        // Play during that fade must count.
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [settings.playerMACAddress, ["status", "-", 1, "tags:"]]
        ]
        sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let mode = (response["result"] as? [String: Any])?["mode"] as? String,
                      mode == "pause" || mode == "stop" else { return }
                self?.userPauseConfirmed(byMode: mode, intent: intent)
            }
        }
    }

    /// LMS's status, asked under the pause `intent`, says it is not playing.
    private func userPauseConfirmed(byMode mode: String, intent: UUID?) {
        // A recovery's jump may still start playback under this pause.
        guard !isRecoveryInProgress, userPausePendingSince != nil, userPauseIntent == intent else { return }
        os_log(.default, log: logger, "⏸️ LMS confirmed the user's pause (mode %{public}s)", mode)
        userPausePendingSince = nil
        outputUnderrunReportedAt = nil
    }

    /// strm 'u', or a song that starts by itself, while the user's pause awaits LMS: keep the engine paused and
    /// send the pause again (LMS is PLAYING now, so this one lands). Returns
    /// true when the unpause was held.
    func holdUnpauseForPendingUserPause() -> Bool {
        guard UserPausePolicy.holdsUnpause(pendingSince: userPausePendingSince, now: Date(),
                                           window: Self.userPausePendingWindow,
                                           resends: userPauseHolds, maxResends: Self.maxUserPauseResends) else {
            if userPausePendingSince != nil {
                os_log(.error, log: logger, "⏸️ User pause: LMS keeps resuming us - giving up on the pause, following LMS")
                userPausePendingSince = nil
            }
            return false
        }
        userPauseHolds += 1
        os_log(.default, log: logger, "⏸️ User pause: LMS resumed before confirming it (a pause while buffering is dropped) - staying paused, sending it again (%d/%d)",
               userPauseHolds, Self.maxUserPauseResends)
        sendJSONRPCCommand("pause")
        return true
    }

    /// The output buffer ran dry while the song is still being decoded
    /// (AudioStreamDecoder STALL). If the server's download is still open this
    /// is squeezelite's STMo: LMS pauses us, waits for our STAT buffer fullness
    /// to reach its threshold (Player.pm rebuffer/_buffering) and resumes with
    /// 'u'. Without it BASS plays each fragment as it arrives: chopping.
    func reportMidTrackUnderrun() {
        let stream = audioManager.pushStreamState()
        guard streamPlaybackStarted,
              OutputUnderrunPolicy.reports(playerState: audioManager.getPlayerState(),
                                           downloadOpen: stream.connected, decodeComplete: stream.completedNaturally,
                                           playingCopy: playingCopy != nil || decodingCopy != nil,
                                           deciding: copyDecisionPending,
                                           serverConnected: connectionManager.connectionState.isConnected,
                                           awaitingServer: outputUnderrunReportedAt != nil,
                                           reportsSoFar: outputUnderrunReportsThisStream) else { return }
        outputUnderrunReportedAt = Date()
        outputUnderrunReportsThisStream += 1
        os_log(.default, log: logger, "📉 Output ran dry mid-track with the download still open - sending STMo so LMS rebuffers (%d/%d on this song)",
               outputUnderrunReportsThisStream, OutputUnderrunPolicy.maxReportsPerStream)
        client.sendStatus("STMo")
    }
}
