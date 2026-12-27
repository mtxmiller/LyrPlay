// File: AudioManager.swift (Refactored)
// Coordinator that manages all audio components while preserving the exact same public interface
import Foundation
import AVFoundation
import Combine
import UIKit
import os.log

class AudioManager: NSObject, ObservableObject {

    static let shared = AudioManager()  // ← ADD THIS LINE

    // MARK: - Components
    let audioPlayer: AudioPlayer  // Made public for SettingsView access
    #if os(iOS)
    private let audioSessionManager: AudioSessionManager
    #endif
    private let nowPlayingManager: NowPlayingManager
    private let streamDecoder: AudioStreamDecoder  // NEW: For gapless playback

    // MARK: - Time Update Throttling (ADD THIS LINE)
    private var lastTimeUpdateReport: Date = Date()
    private let minimumTimeUpdateInterval: TimeInterval = 2.0  // Max update every 2 seconds

    weak var commandHandler: SlimProtoCommandHandler?


    // NEW: Expose NowPlayingManager for coordinator access
    func getNowPlayingManager() -> NowPlayingManager {
        return nowPlayingManager
    }

    /// Returns the currently-active BASS stream handle for FFT sampling, or 0 if none.
    /// Push stream (gapless playback path) is preferred since it's the active source on tvOS;
    /// falls back to the URL-stream handle for legacy direct-stream playback.
    func currentFFTStream() -> HSTREAM {
        let pushHandle = streamDecoder.activePushStream
        if pushHandle != 0 { return pushHandle }
        return audioPlayer.activeBASSStream
    }

    // MARK: - Rate Matching (forwarders for SyncController)
    func setRateOffsetPct(_ offsetPct: Double) {
        streamDecoder.setRateOffsetPct(offsetPct)
    }

    func setRateOffsetPctImmediate(_ offsetPct: Double) {
        streamDecoder.setRateOffsetPctImmediate(offsetPct)
    }

    func pushStreamPositionBytes() -> UInt64 {
        streamDecoder.pushStreamPositionBytes()
    }

    var nominalBytesPerSecond: Int { streamDecoder.nominalBytesPerSecond }

    // MARK: - Stream Info

    /// Applies an LMS-reported bitrate string to the stream-info display.
    /// Called from the JSON-RPC metadata path. Used as initial display +
    /// fallback for when the wire measurement isn't available (e.g. some
    /// remote streams). Measured bitrate (from `sampleAndApplyMeasuredBitrate`)
    /// takes precedence when available — LMS reports the *source* file's
    /// bitrate which is wrong for transcoded streams.
    func updateStreamBitrate(text: String?) {
        audioPlayer.applyServerBitrate(text)
    }

    /// Samples the actual wire bitrate from AudioStreamDecoder and applies it
    /// to the AudioPlayer's stream-info display. Called by SlimProtoCoordinator's
    /// 1Hz heartbeat. Codec-agnostic — works for any format LMS may transcode
    /// to. Returns the value applied (nil if measurement isn't yet stable).
    @discardableResult
    func sampleAndApplyMeasuredBitrate() -> String? {
        let measured = streamDecoder.sampleMeasuredBitrate()
        audioPlayer.applyMeasuredBitrate(measured)
        return measured
    }

    // MARK: - Configuration
    private let logger = OSLog(subsystem: "com.lmsstream", category: "AudioManager")
    
    // MARK: - Public Interface (Preserved from Original)
    var onTrackEnded: (() -> Void)?
    var slimClient: SlimProtoCoordinator?  // Changed from weak to strong reference
    
    // MARK: - Initialization
    private override init() {
        self.audioPlayer = AudioPlayer()
        #if os(iOS)
        self.audioSessionManager = AudioSessionManager()
        #endif
        self.nowPlayingManager = NowPlayingManager()
        self.streamDecoder = AudioStreamDecoder()  // NEW: Initialize decoder

        super.init()

        setupDelegation()

        // CRITICAL: Ensure NowPlayingManager gets AudioManager reference for fallback timing
        nowPlayingManager.setAudioManager(self)

        #if os(iOS)
        PlaybackSessionController.shared.configure(audioManager: self) { [weak self] in
            self?.slimClient
        }
        #else
        // tvOS: BASS_CONFIG_IOS_SESSION is iOS-only per BASS docs, so BASS does NOT
        // auto-manage AVAudioSession on tvOS. Activate after BASS_Init has run (in
        // AudioPlayer init above) so BASS sees a known-good init state, then mark
        // the app as a Now Playing candidate (gates HW remote events + lets
        // UIBackgroundModes audio keep playback alive on home screen).
        // Lazy callers in sendLockScreenCommand re-call this for transient-failure retry.
        activateAudioSession()
        observeMediaServicesTVOS()
        #endif

        // Retry a failed media-services re-init when the user comes back (bd 27ye).
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.retryFailedOutputReinitIfNeeded(reason: "foreground")
        }

        #if DEBUG
        os_log(.info, log: logger, "✅ AudioManager initialized with lock screen controls ready")
        #endif
    }
    
    // MARK: - Component Integration
    private func setupDelegation() {
        // Connect AudioPlayer to AudioManager
        audioPlayer.delegate = self
        audioPlayer.audioManager = self  // Set back-reference for media control refresh

        #if os(iOS)
        // Connect AudioSessionManager to AudioManager - ENHANCED
        audioSessionManager.delegate = self
        #endif

        // Connect AudioStreamDecoder to AudioManager - NEW
        streamDecoder.delegate = self
        streamDecoder.audioPlayer = audioPlayer  // Set reference for stream info updates

        #if DEBUG
        os_log(.info, log: logger, "✅ Component delegation configured with interruption handling and gapless decoder")
        #endif
    }
    
    func setCommandHandler(_ handler: SlimProtoCommandHandler) {
        commandHandler = handler
        audioPlayer.commandHandler = handler
    }
    

    
    
    // MARK: - Public Interface (Exact same as original AudioManager)
    
    // Stream playback methods
    func playStreamWithFormat(urlString: String, format: String, replayGain: Float = 0.0) {
        guard let epoch = beginURLStreamOpen() else { dropWhileOutputSuspended("URL stream start"); return }
        // Configure audio session based on format
        configureAudioSessionForFormat(format)

        // Start playback
        activateAudioSession()
        audioPlayer.playStreamWithFormat(urlString: urlString, format: format, replayGain: replayGain,
                                         afterOpen: { [weak self] in self?.openedURLStreamAction(epoch: epoch) ?? .keep })
    }

    func playStreamAtPositionWithFormat(urlString: String, startTime: Double, format: String, replayGain: Float = 0.0) {
        guard let epoch = beginURLStreamOpen() else { dropWhileOutputSuspended("URL stream start"); return }
        // Configure audio session based on format
        configureAudioSessionForFormat(format)

        // Start playback
        activateAudioSession()
        audioPlayer.playStreamAtPositionWithFormat(urlString: urlString, startTime: startTime, format: format, replayGain: replayGain,
                                                   afterOpen: { [weak self] in self?.openedURLStreamAction(epoch: epoch) ?? .keep })
    }

    // NEW: Push stream playback for gapless (matches squeezelite architecture)
    func startPushStreamPlayback(url: String, format: String, replayGain: Float = 0.0, isGapless: Bool = false, startTime: Double = 0.0, waitForUnpause: Bool = false) {
        guard !isOutputSuspended else { dropWhileOutputSuspended("push stream start"); return }
        os_log(.info, log: logger, "📊 Starting push stream playback: %{public}s (gapless: %d, waitForSync: %{public}s)", format, isGapless, waitForUnpause ? "YES" : "NO")
        os_log(.debug, log: logger, "📊 Decoder URL: %{public}s", url.maskingURLCredentials)

        // Configure audio session
        configureAudioSessionForFormat(format)
        activateAudioSession()

        // A fresh start replaces the playing track, so its duration is stale; a
        // gapless successor keeps it until the boundary (bd ftqv).
        if !isGapless {
            audioPlayer.clearMetadataDuration()
        }

        // Check if we need to initialize push stream (first time or after cleanup)
        // A stream stopped before it ever played is not valid but still holds that
        // song's audio: like a skip, a new song has to flush and start it.
        let hasValidStream = streamDecoder.hasValidStream() || (!isGapless && streamDecoder.hasStream)

        if !hasValidStream {
            // First track (or post-cleanup): DON'T create the push stream here.
            // The decoder creates it at the stream's ACTUAL rate/channels once
            // BASS reports them (performStartDecoding) — the old flow created a
            // hardcoded 44.1k/2ch stream and immediately freed + recreated it
            // on mismatch, with an extra AVAudioSession preferred-rate change,
            // at the most latency-sensitive moment. ReplayGain is stored by the
            // decoder (setReplayGain guards on stream existence) and applied at
            // creation; startPlayback honors the sync-wait flag set below.
            // bd LMS_StreamTest-433.5.3
            os_log(.info, log: logger, "📊 First track - push stream will be created at decoder-reported format")

            if waitForUnpause {
                streamDecoder.markUnpausePending()
            }
        } else if !isGapless {
            // Manual skip: Stop old decoder, flush buffer
            // But first ensure BASS output device is resumed after any route change
            os_log(.info, log: logger, "📊 Manual skip - stopping old decoder and flushing buffer")
            streamDecoder.stopDecoding()

            // CRITICAL: After route change, BASS device may be paused (BASS_ACTIVE_PAUSED_DEVICE)
            // Per BASS docs: "playback will be resumed by BASS_Start"
            // Ensure output device is active before flushing buffer
            BASS_Start()
            os_log(.info, log: logger, "🔊 Ensured BASS output device active before buffer flush")

            // Sync-wait must be set AFTER stopDecoding() because stopDecoding clears
            // isWaitingForUnpause (it treats waiting state as cancellable on manual
            // stop). For track-change-during-sync we need the flag intact so flushBuffer
            // and any subsequent startPlayback honor it.
            if waitForUnpause {
                streamDecoder.markUnpausePending()
            }

            // Now safe to flush buffer - device is active and ready for new audio
            streamDecoder.flushBuffer()
        } else {
            // Gapless transition: DON'T flush buffer, let old audio finish playing
            // The decoder already stopped naturally (triggered this call via delegate)
            os_log(.info, log: logger, "🎵 Gapless transition - preserving buffer (old audio will finish)")
            // NO stopDecoding() - decoder already stopped naturally
            // NO flushBuffer() - we want old audio to keep playing!
        }

        // Start new decoder for this track
        // isNewTrack: true for gapless (mark boundary), false for manual skip (fresh start)
        // replayGain: Linear gain multiplier from server (applied via BASS_ATTRIB_VOLDSP)
        streamDecoder.startDecodingFromURL(url, format: format, isNewTrack: isGapless, startTime: startTime, replayGain: replayGain)

        os_log(.info, log: logger, "✅ Push stream decoder started (gapless: %d, startTime: %.2f, replayGain: %.4f)", isGapless, startTime, replayGain)
    }

    func stopPushStreamPlayback() {
        os_log(.info, log: logger, "🛑 Stopping push stream playback")
        streamDecoder.cleanup()
    }

    // Playback control
    func play() {
        guard !isOutputSuspended else { dropWhileOutputSuspended("play"); return }
        activateAudioSession()

        // Cancel any in-flight sync-correction resume — user/server play overrides it.
        cancelPendingResumeAll()

        // Control push stream or audio player depending on active mode
        if streamDecoder.hasValidStream() {
            streamDecoder.resumePlayback()
            os_log(.info, log: logger, "▶️ Resuming push stream playback")
        } else {
            audioPlayer.play()
        }
    }

    func pause() {
        // Cancel any in-flight sync-correction resume — explicit pause overrides it.
        cancelPendingResumeAll()

        // Control push stream or audio player depending on active mode
        if streamDecoder.hasValidStream() {
            streamDecoder.pausePlayback()
            os_log(.info, log: logger, "⏸️ Pausing push stream playback")
        } else {
            audioPlayer.pause()
        }
    }

    func stop() {
        // Cancel any in-flight sync-correction resume — stream is going away.
        cancelPendingResumeAll()

        // Stop traditional URL stream player
        audioPlayer.stop()

        // CRITICAL: Stop push stream decoder AND pause playback
        // When server sends stop 'q' command (manual skip or pause for radio streams):
        // 1. stopDecoding() sets manualStop = true, preventing gapless transition callback
        // 2. pausePlayback() immediately pauses BASS stream, stopping buffered audio
        // Without pausePlayback(), ~10 seconds of buffered audio continues playing
        streamDecoder.stopDecoding()
        streamDecoder.pausePlayback()

        os_log(.info, log: logger, "⏹️ Stopped decoder and paused stream playback")
    }

    // MARK: - PHASE 3: Synchronized Start for Multi-Room Audio

    /// Start playback at a specific jiffies time (for player synchronization)
    /// Buffers audio but delays playback until target jiffies time is reached
    func startAtJiffies(_ targetJiffies: TimeInterval) {
        guard !isOutputSuspended else { dropWhileOutputSuspended("synchronized start"); return }
        os_log(.info, log: logger, "🎯 AudioManager routing synchronized start")

        // Cancel any in-flight sync-correction resume — synchronized start overrides it.
        cancelPendingResumeAll()

        // Activate audio session for playback
        activateAudioSession()

        // Route to appropriate player based on stream type
        if streamDecoder.hasValidStream() {
            // PHASE 7.2: Push streams now support synchronized start!
            os_log(.info, log: logger, "🎯 Routing to streamDecoder.startAtJiffies()")
            streamDecoder.startAtJiffies(targetJiffies)
        } else {
            // URL streams (legacy)
            audioPlayer.startAt(jiffies: targetJiffies)
        }
    }

    // MARK: - PHASE 4: Sync Drift Corrections

    /// Play silence for a duration (timed pause for sync drift correction)
    func playSilence(duration: TimeInterval) {
        os_log(.info, log: logger, "⏸️🔇 AudioManager routing play silence")

        // Route to appropriate player based on stream type
        if streamDecoder.hasValidStream() {
            // PHASE 7.3: Push streams now support silence injection!
            os_log(.info, log: logger, "🔇 Routing to streamDecoder.playSilence()")
            streamDecoder.playSilence(duration: duration)
        } else {
            // URL streams (legacy)
            audioPlayer.playSilence(duration: duration)
        }
    }

    /// Inside a `playSilence` pause: playback resumes by itself.
    var isPausedForDriftCorrection: Bool {
        streamDecoder.hasPendingResume || audioPlayer.hasPendingResume
    }

    /// Skip ahead by consuming buffer (sync drift correction)
    func skipAhead(duration: TimeInterval) {
        os_log(.info, log: logger, "⏩ AudioManager routing skip ahead")

        // Defensive: if a pauseForInterval is in flight, cancel its pending resume
        // before the skipAhead lands. Server is unlikely to send 'a' during 'p' window
        // but cancellation is cheap and prevents a stale resume after the new state.
        cancelPendingResumeAll()

        // Route to appropriate player based on stream type
        if streamDecoder.hasValidStream() {
            // PHASE 7.4: Push streams now support buffer skip ahead!
            os_log(.info, log: logger, "⏩ Routing to streamDecoder.skipAhead()")
            streamDecoder.skipAhead(duration: duration)
        } else {
            // URL streams (legacy)
            audioPlayer.skipAhead(duration: duration)
        }
    }

    /// Cancel any pending sync-correction resume on both AudioPlayer (URL stream)
    /// and AudioStreamDecoder (push stream). Called by stop/flush/skipAhead/unpause
    /// paths so a stale BASS_ChannelStart doesn't fire after the stream has changed
    /// state. See Fix 2 in sync drift plan.
    func cancelPendingResumeAll() {
        audioPlayer.cancelPendingResume()
        streamDecoder.cancelPendingResume()
    }

    // State queries
    // DEPRECATED: Do not use AudioPlayer time for server operations
    // Use slimClient.getCurrentInterpolatedTime().time instead
    // func getCurrentTime() -> Double {
    //     return audioPlayer.getCurrentTime()
    // }

    /// INTERNAL FALLBACK ONLY: Get AudioPlayer time when server time unavailable
    /// This should only be used by NowPlayingManager as last resort fallback
    /// UPDATED: For push streams, report decoded position (like squeezelite reports frames_played)
    /// Uses hasValidStream() (PLAYING or PAUSED) so position is reported correctly during
    /// sync-correction pauses (Fix 2 BASS_ChannelPause window) — isPlaying() alone returned
    /// false for BASS_ACTIVE_PAUSED and fell through to audioPlayer.getCurrentTime() = 0,
    /// corrupting STAT elapsed_ms during the pause.
    internal func getAudioPlayerTimeForFallback() -> Double {
        if streamDecoder.hasValidStream() {
            return streamDecoder.getCurrentPosition()
        }
        return audioPlayer.getCurrentTime()
    }

    /// Real STAT buffer/byte telemetry from whichever stream path is active.
    func statTelemetry() -> SlimProtoStatTelemetry {
        if streamDecoder.hasValidStream() {
            return streamDecoder.statTelemetry()
        }
        return audioPlayer.statTelemetry()
    }
    
    func getDuration() -> Double {
        return audioPlayer.getDuration()
    }
    
    func getPosition() -> Float {
        // Use decoder position for push streams, audio player position for URL streams.
        // hasValidStream() (not isPlaying()) so a PAUSED push stream reports its real
        // position instead of falling through to the idle URL player's 0 — same fix
        // getAudioPlayerTimeForFallback already has.
        if streamDecoder.hasValidStream() {
            return Float(streamDecoder.getCurrentPosition())
        }
        return audioPlayer.getPosition()
    }

    func getPlayerState() -> String {
        // Check push stream first (for gapless/direct streams). hasValidStream()
        // (not isPlaying()) so a PAUSED push stream reports "Paused" instead of
        // falling through to the idle URL player's "Stopped".
        if streamDecoder.hasValidStream() {
            return streamDecoder.getPlayerState()
        }
        // Fall back to URL stream player state
        return audioPlayer.getPlayerState()
    }

    func hasPushStream() -> Bool {
        return streamDecoder.hasValidStream()  // Check for valid stream (playing OR paused)
    }

    /// The push stream's download as the control plane may see it.
    func pushStreamState() -> AudioStreamDecoder.StreamState {
        return streamDecoder.streamState()
    }

    /// See AudioStreamDecoder.forgetSupersededOpen (bd 92bz.30).
    func forgetSupersededStreamOpen() {
        streamDecoder.forgetSupersededOpen()
    }

    /// Continue the cut track from a downloaded copy (see AudioStreamDecoder).
    func continueFromLocalFile(path: String, estimatedSeconds: Double, searchSeconds: Double, minimumConfidence: Float,
                               completion: @escaping (Result<AudioStreamDecoder.ContinuationResult,
                                                             AudioStreamDecoder.ContinuationFailure>) -> Void) {
        streamDecoder.continueFromLocalFile(path: path, estimatedSeconds: estimatedSeconds, searchSeconds: searchSeconds,
                                            minimumConfidence: minimumConfidence, completion: completion)
    }

    /// Let the decoder end a stalled network stream (see AudioStreamDecoder).
    func abandonNetworkStream() {
        streamDecoder.abandonNetworkStream()
    }

    /// Seconds of decoded audio queued but not yet played (push stream).
    func bufferedPlaybackSeconds() -> Double {
        let bytesPerSecond = streamDecoder.nominalBytesPerSecond
        guard bytesPerSecond > 0 else { return 0 }
        return Double(streamDecoder.statTelemetry().outputBufferedBytes) / Double(bytesPerSecond)
    }

    /// Seconds of decoded audio the push stream's queue holds when full, at
    /// the current stream's format (0 with no stream).
    func outputBufferCapacitySeconds() -> Double {
        let bytesPerSecond = streamDecoder.nominalBytesPerSecond
        guard bytesPerSecond > 0 else { return 0 }
        return Double(streamDecoder.statTelemetry().outputBufferCapacity) / Double(bytesPerSecond)
    }
    
    // MARK: - Volume Control
    func setVolume(_ volume: Float) {
        audioPlayer.setVolume(volume)
        streamDecoder.setVolume(volume)  // Also apply to push streams
    }

    func getVolume() -> Float {
        // Return push stream volume if active, otherwise URL stream
        if streamDecoder.hasValidStream() {
            return streamDecoder.getVolume()
        }
        return audioPlayer.getVolume()
    }

    // MARK: - Silent Recovery Support

    /// Terminal backstop against stuck mute — armed by preMuteForPossibleRecovery()
    /// AND enableSilentRecoveryMode(). Recovery collisions (superseding generation,
    /// isRecoveryInProgress rejection) can strand silent-recovery mode with no
    /// settle path left to call disableSilentRecoveryMode(); this guarantees the
    /// engine is never silent for more than ~20s no matter which path died.
    private var muteSafetyCeilingWorkItem: DispatchWorkItem?

    private func armMuteSafetyCeiling(escalated: Bool) {
        muteSafetyCeilingWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.muteSafetyCeilingWorkItem = nil
            if self.isSilentRecoveryMuted {
                if escalated {
                    // 20s with silent recovery still engaged: every legitimate
                    // settle path (STMp confirm, 3.5s fallback, 10s recovery
                    // timeout) has long expired — the recovery was orphaned.
                    os_log(.error, log: self.logger, "🔊 MUTE CEILING: silent recovery never settled - forcing full unmute")
                    self.disableSilentRecoveryMode()
                } else {
                    // Recovery may still be legitimately in flight (slow server);
                    // its own 10s timeout should settle it. Extend once.
                    os_log(.info, log: self.logger, "⏳ MUTE CEILING: silent recovery still engaged - extending 10s")
                    self.armMuteSafetyCeiling(escalated: true)
                }
            } else {
                os_log(.info, log: self.logger, "🔊 MUTE CEILING: recovery never engaged - restoring output volume")
                self.cancelPreMute(reason: "self-restore ceiling")
            }
        }
        muteSafetyCeilingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: work)
    }

    /// Instantly silence any in-flight audio at app foreground, BEFORE the
    /// delayed recovery check runs (bd 34l). A stream that stalled during
    /// suspension auto-resumes at full volume the moment the thawed socket
    /// delivers data; VOLDSP muting can't silence samples already in the
    /// playback buffer, so this uses output-stage VOL (instant) and pauses
    /// stalled streams. Deliberately does NOT set muteNextStream: if recovery
    /// never engages, later streams must come up audible on their own.
    func preMuteForPossibleRecovery() {
        audioPlayer.applyInstantMute()
        streamDecoder.applyInstantMute()
        audioPlayer.pauseIfStalled()
        streamDecoder.pauseIfStalled()
        os_log(.info, log: logger, "🔇 PRE-MUTE: in-flight audio silenced pending recovery decision")
        armMuteSafetyCeiling(escalated: false)
    }

    /// Lift the pre-mute when recovery is skipped or runs audibly (shouldPlay).
    /// If silent recovery took over, it owns the unmute — leave it engaged and
    /// KEEP the safety ceiling armed (it's the last line of defense if the
    /// recovery is later orphaned by a collision).
    func cancelPreMute(reason: String) {
        guard !isSilentRecoveryMuted else {
            os_log(.info, log: logger, "🔇 PRE-MUTE: not restoring (%{public}s) - silent recovery owns the unmute", reason)
            return
        }
        muteSafetyCeilingWorkItem?.cancel()
        muteSafetyCeilingWorkItem = nil
        audioPlayer.restoreOutputVolume()
        streamDecoder.restoreOutputVolume()
        os_log(.info, log: logger, "🔊 PRE-MUTE: output volume restored (%{public}s)", reason)
    }

    /// See `AudioPlayer.setOutputKeepAlive` (bd 6lvg).
    func setOutputKeepAlive(_ enabled: Bool) {
        // While suspended, only record the setting: BASS_Init starts the
        // device again at the reset, and the setting carries over.
        audioPlayer.setOutputKeepAlive(enabled, startDevice: !isOutputSuspended)
    }

    // MARK: - Media Services Reset (bd 27ye)

    #if os(tvOS)
    /// iOS gets these via PlaybackSessionController (iOS-only). Apple TV can
    /// lose its media services too; route them to the same coordinator path.
    private func observeMediaServicesTVOS() {
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if let coordinator = self.slimClient {
                coordinator.mediaServicesWereLost()
            } else {
                self.suspendOutputForMediaServicesLoss()
            }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if let coordinator = self.slimClient {
                coordinator.mediaServicesWereReset()
            } else {
                self.reinitializeOutputAfterMediaServicesReset { _ in }
            }
        }
    }
    #endif

    /// True from media services loss until BASS is re-initialized. While set,
    /// nothing starts BASS output: there is no usable audio session, and any
    /// stream made now dies with BASS_Free at the reset. Written on main, read
    /// from the socket queue too, so it lives behind outputLock (only ever
    /// held briefly). The push path re-checks it on decodeQueue right before
    /// creating the stream (AudioStreamDecoder.setOutputSuspended); URL
    /// starts use the epoch check below.
    var isOutputSuspended: Bool {
        outputLock.lock(); defer { outputLock.unlock() }
        return outputSuspendedLocked
    }
    private let outputLock = NSLock()
    private var outputSuspendedLocked = false
    /// Bumped right before each BASS_Free. A URL stream opened across a bump
    /// was freed by that BASS_Free, and its handle value may now belong to a
    /// new stream.
    private var outputEpoch = 0

    /// Socket queue: nil if suspended, else the epoch to re-check after the
    /// open. The open itself runs with no lock held (it can block for 5s+).
    private func beginURLStreamOpen() -> Int? {
        outputLock.lock(); defer { outputLock.unlock() }
        return outputSuspendedLocked ? nil : outputEpoch
    }

    private func openedURLStreamAction(epoch: Int) -> AudioPlayer.OpenedStreamAction {
        outputLock.lock()
        let action = AudioPlayer.openedStreamAction(epochAtStart: epoch, epochNow: outputEpoch,
                                                    suspendedNow: outputSuspendedLocked)
        outputLock.unlock()
        // Before it plays: pause, play and volume act on the push stream while there is one.
        if action == .keep { streamDecoder.cleanup() }
        return action
    }

    private func setOutputSuspended(_ suspended: Bool) {
        outputLock.lock()
        outputSuspendedLocked = suspended
        outputLock.unlock()
        streamDecoder.setOutputSuspended(suspended)
    }

    /// A start or play arrived while suspended and was dropped. The
    /// coordinator reads this at the reset to decide whether to resume.
    private(set) var startDroppedWhileSuspended = false

    /// Every re-init try failed: BASS is not initialized. Output stays
    /// suspended so no start reaches BASS (it would fail with BASS_ERROR_INIT
    /// → STMn → LMS skips to the next track, over and over). The next start,
    /// play or foreground tries the re-init again.
    private(set) var outputReinitFailed = false

    /// Called from the socket queue as well as main.
    private func dropWhileOutputSuspended(_ what: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.startDroppedWhileSuspended = true
            if self.outputReinitFailed {
                os_log(.error, log: self.logger, "🔄 BASS not initialized (media services re-init failed) - ignoring %{public}s, retrying re-init", what)
                self.retryFailedOutputReinitIfNeeded(reason: what)
            } else {
                os_log(.error, log: self.logger, "🔄 Media services down - ignoring %{public}s", what)
            }
        }
    }

    /// Main thread. Clears the flag first so overlapping triggers start one try.
    private func retryFailedOutputReinitIfNeeded(reason: String) {
        guard outputReinitFailed else { return }
        outputReinitFailed = false
        os_log(.error, log: logger, "🔄 Retrying failed BASS re-init (%{public}s)", reason)
        if let coordinator = slimClient {
            coordinator.retryFailedOutputReinit()
        } else {
            reinitializeOutputAfterMediaServicesReset { _ in }
        }
    }

    /// Media services lost: free our streams and hold off output until the
    /// reset. Main thread.
    func suspendOutputForMediaServicesLoss() {
        if !isOutputSuspended {
            setOutputSuspended(true)
            startDroppedWhileSuspended = false
        }
        cancelPendingResumeAll()
        streamDecoder.cleanup()
        os_log(.error, log: logger, "🔄 Media services lost - output suspended until reset")
    }

    /// Media services reset: free and re-init BASS so it sets up the audio
    /// session again, as at launch (the reset left iOS's default category,
    /// which may not play in the background). Push and URL streams are freed;
    /// the next server STRM rebuilds them. Retries BASS_Init a few times.
    /// `completion(success)` runs on main. Main thread.
    func reinitializeOutputAfterMediaServicesReset(attempt: Int = 1, completion: @escaping (Bool) -> Void) {
        if !isOutputSuspended {
            setOutputSuspended(true)
            startDroppedWhileSuspended = false
        }
        cancelPendingResumeAll()
        streamDecoder.cleanup()
        streamDecoder.afterQueuedDecodeWork { [weak self] in
            guard let self = self else { return }
            self.outputLock.lock()
            self.outputEpoch += 1
            self.outputLock.unlock()
            let reinitialized = self.audioPlayer.reinitializeOutputDevice()
            guard reinitialized else {
                if attempt < 3 {
                    os_log(.error, log: self.logger, "🔄 BASS re-init attempt %d failed - retrying in 1s", attempt)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        self.reinitializeOutputAfterMediaServicesReset(attempt: attempt + 1, completion: completion)
                    }
                } else {
                    // Stay suspended: with BASS uninitialized every start
                    // would fail and skip a track. Only a start, play or
                    // foreground after this point counts as a request to play.
                    os_log(.error, log: self.logger, "🔄 BASS re-init failed %d times - output stays suspended, will retry on next start, play or foreground", attempt)
                    self.outputReinitFailed = true
                    self.startDroppedWhileSuspended = false
                    completion(false)
                }
                return
            }
            #if os(tvOS)
            // tvOS: BASS doesn't manage the session; same order as init().
            self.activateAudioSession()
            #else
            // BASS_Init applies its default session config, which includes
            // MixWithOthers, and a mixable session can't be the Now Playing
            // app (no Dynamic Island, lock screen or CarPlay Now Playing;
            // device log 2026-10-13). At launch PlaybackSessionController's
            // configureRemoteCommands sets non-mixable playback after
            // BASS_Init; re-apply the same here.
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true, options: [])
                os_log(.error, log: self.logger, "🔄 Audio session set to non-mixable playback after BASS re-init")
            } catch {
                os_log(.error, log: self.logger, "❌ Audio session setup after BASS re-init failed: %{public}s", error.localizedDescription)
            }
            #endif
            self.outputReinitFailed = false
            self.setOutputSuspended(false)
            completion(true)
        }
    }

    /// True when the push stream exists but is stalled waiting for data.
    /// `getPlayerState()` can't say this: `hasValidStream()` excludes STALLED,
    /// so a stalled push stream falls through to the URL player's "No Stream".
    func isPushStreamStalled() -> Bool {
        return streamDecoder.getPlayerState() == "Buffering"
    }

    /// Enable silent mode for the next stream (for app foreground recovery)
    func enableSilentRecoveryMode() {
        audioPlayer.muteNextStream = true
        streamDecoder.muteNextStream = true  // Also apply to push streams for gapless

        // Instant output-stage silence for in-flight streams (bd 34l): VOLDSP
        // below can't mute samples already processed into the playback buffer.
        // Restored by disableSilentRecoveryMode() on every settle path.
        audioPlayer.applyInstantMute()
        streamDecoder.applyInstantMute()

        // Terminal backstop: if this recovery gets orphaned by a collision
        // (superseding generation / isRecoveryInProgress rejection), no settle
        // path will ever disable silent mode — the ceiling force-unmutes.
        armMuteSafetyCeiling(escalated: false)

        // CRITICAL FIX: If there's an existing push stream, flush and mute it IMMEDIATELY
        // This clears old buffered audio and ensures silence during recovery
        if streamDecoder.hasValidStream() {
            os_log(.error, log: logger, "[APP-RECOVERY] 🧹 FLUSHING EXISTING PUSH STREAM BUFFER")
            streamDecoder.flushBuffer()
            os_log(.error, log: logger, "[APP-RECOVERY] 🔇 MUTING FLUSHED STREAM")
            streamDecoder.applyMuting()
        }

        // Also mute any existing legacy URL stream (FLAC/seek path) immediately. Setting
        // muteNextStream only covers the NEXT stream, so a currently-playing legacy stream
        // would otherwise stay audible during the recovery window.
        audioPlayer.applyMuting()

        os_log(.error, log: logger, "[APP-RECOVERY] 🔇 SILENT RECOVERY MODE ENABLED")
        os_log(.error, log: logger, "[APP-RECOVERY] 📊 audioPlayer.muteNextStream = %{public}s", audioPlayer.muteNextStream ? "TRUE" : "FALSE")
        os_log(.error, log: logger, "[APP-RECOVERY] 📊 streamDecoder.muteNextStream = %{public}s", streamDecoder.muteNextStream ? "TRUE" : "FALSE")
        os_log(.error, log: logger, "[APP-RECOVERY] 📊 streamDecoder.hasValidStream() = %{public}s", streamDecoder.hasValidStream() ? "TRUE" : "FALSE")
    }

    /// True while silent-recovery muting is engaged on either engine.
    /// Lets the coordinator's fallback/timeout paths distinguish "muted stream
    /// may still be flowing" from a normal (audible) recovery before restoring gain.
    var isSilentRecoveryMuted: Bool {
        audioPlayer.muteNextStream || streamDecoder.muteNextStream
    }

    /// Disable silent mode and restore normal DSP gain
    func disableSilentRecoveryMode() {
        muteSafetyCeilingWorkItem?.cancel()
        muteSafetyCeilingWorkItem = nil
        audioPlayer.muteNextStream = false
        streamDecoder.muteNextStream = false
        audioPlayer.restoreDSPGain()
        streamDecoder.restoreDSPGain()
        // Also lift the output-stage instant mute (no-op if not engaged)
        audioPlayer.restoreOutputVolume()
        streamDecoder.restoreOutputVolume()
        os_log(.info, log: logger, "🔊 Silent recovery mode disabled - DSP gain restored")
    }

    #if os(iOS)
    func activateAudioSession(context: PlaybackSessionController.ActivationContext = .userInitiatedPlay) {
        // BASS automatically manages iOS audio session - no manual activation needed
        os_log(.info, log: logger, "🔒 Audio session activation (BASS auto-managed - no action needed)")
    }
    #else
    func activateAudioSession() {
        // Idempotent: setCategory/setActive on already-active session is a no-op.
        // Eager activation runs in init(); this exists for lazy callers
        // (sendLockScreenCommand etc.) that act as retry on transient failure.
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true, options: [])
        } catch {
            os_log(.error, log: logger, "❌ tvOS AVAudioSession (re)activation failed: %{public}s", error.localizedDescription)
        }
    }
    #endif

    // Metadata management
    func updateTrackMetadata(title: String, artist: String, album: String, artworkURL: String? = nil, duration: TimeInterval? = nil) {
        // Only update duration if explicitly provided (Material skin approach)
        if let duration = duration {
            audioPlayer.setMetadataDuration(duration)
            os_log(.info, log: logger, "🎵 Updated track metadata: %{public}s - %{public}s (%.0f sec)", title, artist, duration)
        } else {
            os_log(.info, log: logger, "🎵 Updated track metadata: %{public}s - %{public}s", title, artist)
        }

        // Update now playing manager
        nowPlayingManager.updateTrackMetadata(
            title: title,
            artist: artist,
            album: album,
            artworkURL: artworkURL,
            duration: duration  // Pass through optional duration
        )
    }

    /// LMS says the playing item is a live stream: drop the duration kept from
    /// the previous song, in the player and on the lock screen (GH #96).
    func clearTrackDuration() {
        audioPlayer.clearMetadataDuration()
        nowPlayingManager.clearMetadataDuration()
    }

    // Update playlist position for CarPlay button states
    func updatePlaylistPosition(currentIndex: Int, totalTracks: Int) {
        nowPlayingManager.updatePlaylistPosition(currentIndex: currentIndex, totalTracks: totalTracks)
    }

    // MARK: - Private Audio Session Configuration
    private func configureAudioSessionForFormat(_ format: String) {
        // DISABLED: Format-specific audio session configuration
        // BASS now handles AVAudioSession exclusively via BASS_CONFIG_IOS_SESSION
        // This prevents conflicts and error -50

        os_log(.info, log: logger, "🎵 Format: %{public}s - BASS handles audio session automatically", format)

        #if os(iOS)
        /*
        switch format.uppercased() {
        case "ALAC", "FLAC":
            audioSessionManager.setupForLosslessAudio()
        case "AAC", "MP3":
            audioSessionManager.setupForCompressedAudio()
        default:
            audioSessionManager.setupForCompressedAudio()
        }
        */
        #endif
    }

    // MARK: - Lock Screen Integration (Preserved Interface)
    func setSlimClient(_ slimClient: SlimProtoCoordinator) {
        os_log(.info, log: logger, "🔗 AudioManager.setSlimClient called")
        self.slimClient = slimClient
        nowPlayingManager.setSlimClient(slimClient)
        os_log(.info, log: logger, "✅ SlimClient reference set for AudioManager and NowPlayingManager")
    }

    // MARK: - Route Change Handling (Required by AudioPlaybackControlling protocol)
    /// BASS automatically handles iOS audio route changes - no action needed
    func handleAudioRouteChange() {
        os_log(.info, log: logger, "🔀 Route change - BASS manages automatically")
    }

    // MARK: - Cleanup
    deinit {
        #if DEBUG
        os_log(.info, log: logger, "Refactored AudioManager deinitialized")
        #endif
    }
}

// MARK: - AudioPlayerDelegate
extension AudioManager: AudioPlayerDelegate {
    
    func audioPlayerDidStartPlaying() {
        os_log(.info, log: logger, "▶️ Audio player started playing")
        
        // FORWARD TO COORDINATOR: This is the missing piece!
        // When AudioPlayer actually starts playing, tell the coordinator to send STMs
        slimClient?.handleAudioPlayerDidStartPlaying()
        
        // SIMPLIFIED: Just log the event, let the existing timer/update mechanisms handle position updates
        os_log(.debug, log: logger, "📍 Audio start event logged")
    }
    
    func audioPlayerDidPause() {
        os_log(.info, log: logger, "⏸️ Audio player paused")

        // DON'T use audio player time - it can be wrong/stale
        // Let the server time synchronizer handle position tracking
        let audioTime = audioPlayer.getCurrentTime()
        os_log(.info, log: logger, "🔒 Audio player reports pause time: %.2f (NOT using - server is master)", audioTime)

        // Update playing state only, let server time synchronizer provide the position
        nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: 0.0)
    }

    func audioPlayerDidStop() {
        os_log(.debug, log: logger, "⏹️ Audio player stopped")

        // Update now playing info
        nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: 0.0)
    }

    func audioPlayerDidReachEnd() {
        os_log(.info, log: logger, "🎵 Track ended - notifying coordinator")

        // Call the original callback
        onTrackEnded?()
    }

    func audioPlayerTimeDidUpdate(_ time: Double) {
        // REMOVED: All time update reporting and throttling
        // The server is the master - don't spam it with position updates

        // Only update now playing info locally, don't send to server
        let isPlaying = audioPlayer.getPlayerState() == "Playing"
        nowPlayingManager.updatePlaybackState(isPlaying: isPlaying, currentTime: time)

        // REMOVED: All the complicated throttling and server communication
        os_log(.debug, log: logger, "📍 Local time update only: %.2f", time)
    }

    
    func audioPlayerDidStall() {
        os_log(.error, log: logger, "⚠️ Audio player stalled")

        // Could add retry logic here in the future
    }

    func audioPlayerRequestsSeek(_ timeOffset: Double) {
        os_log(.info, log: logger, "🔧 Audio player requested seek to %{public}.2f seconds (transcoding fallback disabled)", timeOffset)
        // Intentionally no-op: rely on larger BASS verification window instead of server seek
    }
}

#if os(iOS)
// MARK: - Interruption State Management
extension AudioManager {

    // MARK: - Public Interruption Status
    func getInterruptionStatus() -> String {
        return audioSessionManager.getInterruptionStatus()
    }
}

// MARK: - AudioSessionManagerDelegate
extension AudioManager: AudioSessionManagerDelegate {

    func audioSessionDidEnterBackground() {
        os_log(.info, log: logger, "📱 Audio session entered background")
        // Existing background logic...
    }

    func audioSessionDidEnterForeground() {
        os_log(.info, log: logger, "📱 Audio session entered foreground")

        // Existing foreground logic...
        // FIXED: Use server time for lock screen consistency
        let currentTime: Double
        if let coordinator = slimClient {
            let interpolatedTime = coordinator.getCurrentInterpolatedTime()
            currentTime = interpolatedTime.time
        } else {
            currentTime = audioPlayer.getCurrentTime()  // Fallback
        }
        let isPlaying = audioPlayer.getPlayerState() == "Playing"
        nowPlayingManager.updatePlaybackState(isPlaying: isPlaying, currentTime: currentTime)
    }

    // AudioSessionManagerDelegate methods - PlaybackSessionController handles actual interruption logic
    func audioSessionWasInterrupted(shouldPause: Bool) {
        guard shouldPause else { return }
        os_log(.info, log: logger, "🚫 Audio interrupted (PlaybackSessionController handles server commands)")
    }

    func audioSessionInterruptionEnded(shouldResume: Bool) {
        os_log(.info, log: logger, "✅ Interruption ended (PlaybackSessionController handles server commands)")
    }

    func audioSessionRouteChanged(shouldPause: Bool) {
        let routeChangeDescription = audioSessionManager.interruptionManager?.lastRouteChange?.description ?? "Unknown"
        os_log(.info, log: logger, "🔀 Route change: %{public}s (PlaybackSessionController handles server commands)", routeChangeDescription)
    }
}

// MARK: - Debug and Utility Methods
extension AudioManager {

    func getCurrentAudioRoute() -> String {
        return audioSessionManager.getCurrentAudioRoute()
    }

    func isOtherAudioPlaying() -> Bool {
        return audioSessionManager.isOtherAudioPlaying()
    }
}
#endif

// MARK: - Server Time Integration (cross-platform)
extension AudioManager {
    /// Gets time source information for debugging
    func getTimeSourceInfo() -> String {
        return nowPlayingManager.getTimeSourceInfo()
    }
}

// MARK: - AudioStreamDecoder Delegate (NEW - Gapless Playback)
extension AudioManager: AudioStreamDecoderDelegate {
    func audioStreamDecoderNeedsMoreData(_ decoder: AudioStreamDecoder) {
        os_log(.debug, log: logger, "📊 Stream decoder needs more data - buffer low")
        // TODO: Request more data from SlimProto socket
        // This will be implemented when we hook up the socket reading
    }

    func audioStreamDecoderDidReachTrackBoundary(_ decoder: AudioStreamDecoder) {
        os_log(.info, log: logger, "🎯 Track boundary reached - gapless transition!")
        // Like squeezelite output.c:155 - output.track_started = true → send STMs
        // This updates Material UI to show the new track that's NOW PLAYING
        slimClient?.sendTrackStarted()
    }

    func audioStreamDecoderDidCompleteTrack(_ decoder: AudioStreamDecoder) {
        os_log(.info, log: logger, "✅ Track decode complete (natural end) - sending STMd to server")
        // Like squeezelite: DECODE_COMPLETE → wake_controller() → send STMd
        slimClient?.sendTrackDecodeComplete()
    }

    func audioStreamDecoderDidDrainAfterTrackComplete(_ decoder: AudioStreamDecoder) {
        os_log(.info, log: logger, "🏁 Output drained after decode complete - sending STMu to server")
        // Like squeezelite: output empty + DECODE_STOPPED + stream disconnected → STMu.
        // At end-of-playlist the server answers with a clean stop (strm 'q');
        // mid-playlist (slow next track) it plays the queued song when ready.
        slimClient?.sendPlaybackComplete()
    }

    func audioStreamDecoderDidUnderrunMidTrack(_ decoder: AudioStreamDecoder) {
        // Like squeezelite: output empty while still streaming → STMo, and LMS
        // rebuffers (pause, refill, resume) instead of us playing fragments.
        slimClient?.reportMidTrackUnderrun()
    }

    func audioStreamDecoderDidEncounterError(_ decoder: AudioStreamDecoder, error: Int) {
        os_log(.error, log: logger, "❌ Decoder error: %d - sending STMn to server", error)
        // Like squeezelite: DECODE_ERROR → send STMn
        slimClient?.sendTrackDecodeError()
    }

    func audioStreamDecoderDidFailToOpenStream(_ decoder: AudioStreamDecoder, error: Int, wasGaplessStart: Bool,
                                               lostStreamToSupersededOpen: Bool) {
        if lostStreamToSupersededOpen, let slimClient = slimClient {
            os_log(.error, log: logger, "❌ Stream open failed: %d right after a superseded open - its request took this stream, asking LMS for it again", error)
            slimClient.rerequestStreamLostToSupersededOpen()
            return
        }
        os_log(.error, log: logger, "❌ Stream open failed: %d (gapless start: %{public}s) - sending STMn to server",
               error, wasGaplessStart ? "YES" : "NO")
        slimClient?.sendTrackDecodeError(keepGaplessQueue: wasGaplessStart)
    }

    func audioStreamDecoderDidStartDeferredTrack(_ decoder: AudioStreamDecoder) {
        os_log(.info, log: logger, "🎯 Deferred track started (format mismatch) - sending STMs!")
        // When deferred track starts after format mismatch, notify server
        // This updates Material UI to show the new track that's NOW PLAYING
        slimClient?.sendTrackStarted()
    }

    func audioStreamDecoderBufferReady(_ decoder: AudioStreamDecoder) {
        os_log(.info, log: logger, "📊 Buffer ready threshold reached - sending STMl!")
        // Notify server that buffer is loaded and ready for synchronized start
        // This allows server to transition from WAITING_TO_SYNC to PLAYING
        slimClient?.sendBufferLoaded()
    }

    func audioStreamDecoderDidRecreatePushStream(_ decoder: AudioStreamDecoder) {
        slimClient?.syncControllerReset(reason: "pushStreamRecreated")
    }

    func audioStreamDecoderDidStartPlayback(_ decoder: AudioStreamDecoder) {
        // Forward to coordinator so STMs can be flushed at the precise moment
        // audio production starts. Mirrors squeezelite's output.track_started.
        slimClient?.handleDecoderDidStartPlayback()
    }
}
