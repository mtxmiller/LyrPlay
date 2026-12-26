// File: AudioStreamDecoder.swift
// Buffer-level gapless playback implementation using BASS push streams
// Based on squeezelite's proven architecture
import Foundation
import AVFoundation
import os.log

// MARK: - STAT Telemetry

/// Real buffer/byte numbers for SlimProto STAT packets (bd LMS_StreamTest-433.4.3).
/// Maps LyrPlay's BASS architecture onto squeezelite's STAT fields:
/// - streamBufferedBytes → rcv buffer fullness (downloaded, not yet decoded)
/// - outputBufferedBytes → output buffer fullness (decoded PCM awaiting playback:
///   push-stream queue + BASS playback buffer)
/// - bytesReceived → bytes downloaded since the current stream started
struct SlimProtoStatTelemetry {
    var streamBufferedBytes: UInt64 = 0
    var outputBufferedBytes: UInt64 = 0
    var outputBufferCapacity: UInt64 = 0
    var bytesReceived: UInt64 = 0
}

// MARK: - Global BASS Callbacks

/// Global callback for track boundary sync
private func bassTrackBoundaryCallback(handle: HSYNC, channel: DWORD, data: DWORD, user: UnsafeMutableRawPointer?) {
    guard let user = user else { return }
    let decoder = Unmanaged<AudioStreamDecoder>.fromOpaque(user).takeUnretainedValue()

    // The stream and the sync this fired for go along: by the time main
    // runs, the push stream may have been freed or replaced.
    DispatchQueue.main.async {
        decoder.handleTrackBoundary(channel: channel, sync: handle)
    }
}

/// Global callback for buffer end/stall (when all audio has been played)
/// For push streams, BASS_SYNC_STALL with data=0 indicates buffer empty
private func bassBufferEndCallback(handle: HSYNC, channel: DWORD, data: DWORD, user: UnsafeMutableRawPointer?) {
    guard let user = user else { return }
    let decoder = Unmanaged<AudioStreamDecoder>.fromOpaque(user).takeUnretainedValue()

    // data=0 means stalled (buffer empty), data=1 means resumed
    if data == 0 {
        os_log(.error, "⚠️ BUFFER STALLED - playback interrupted!")
        DispatchQueue.main.async {
            decoder.handleBufferEnd(channel: channel, sync: handle)
        }
    } else {
        os_log(.info, "✅ Buffer resumed after stall")
    }
}

/// Manages BASS push stream for gapless playback
/// Decodes audio chunks from SlimProto and feeds them to a single continuous BASS buffer
class AudioStreamDecoder {

    // MARK: - Properties

    private let logger = OSLog(subsystem: "com.lmsstream", category: "AudioStreamDecoder")

    /// BASS push stream handle (single instance for gapless)
    private var pushStream: HSTREAM = 0

    /// Read-only handle for FFT sampling (visualizer). Returns 0 when no push
    /// stream is active.
    var activePushStream: HSTREAM { pushStream }

    /// Current push stream playback position in bytes (for SyncController self-decay).
    /// Returns 0 if no active stream.
    func pushStreamPositionBytes() -> UInt64 {
        guard pushStream != 0 else { return 0 }
        return BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))
    }

    /// Nominal bytes per second (sampleRate × channels × 4 for float32). For SyncController.
    var nominalBytesPerSecond: Int { sampleRate * channels * 4 }

    /// Real buffer/byte numbers for SlimProto STAT packets (replaces the old
    /// fabricated constants; bd LMS_StreamTest-433.4.3).
    /// Output side is queried live from the push stream (stable handle, same
    /// pattern as pushStreamPositionBytes); input side comes from the snapshot
    /// the decode loop stashes each iteration, because the loop owns
    /// decoderStream and control-plane threads must not touch it.
    func statTelemetry() -> SlimProtoStatTelemetry {
        guard pushStream != 0 else { return SlimProtoStatTelemetry() }
        let rawQ = BASS_StreamPutData(pushStream, nil, 0)
        let rawPB = BASS_ChannelGetData(pushStream, nil, DWORD(BASS_DATA_AVAILABLE))
        let queued = (rawQ == DWORD.max) ? 0 : UInt64(rawQ)
        let playback = (rawPB == DWORD.max) ? 0 : UInt64(rawPB)
        stateLock.lock()
        let input = statStreamBufferedBytes
        let received = statStreamBytesReceived
        stateLock.unlock()
        return SlimProtoStatTelemetry(
            streamBufferedBytes: input,
            outputBufferedBytes: queued + playback,
            outputBufferCapacity: UInt64(maxBufferSize),
            bytesReceived: received
        )
    }

    /// BASS decoder stream handle (decodes HTTP URL without playing)
    private var decoderStream: HSTREAM = 0

    /// Current audio format being decoded
    private var currentFormat: String?

    /// Sample rate of current stream
    private var sampleRate: Int = 44100

    /// Number of channels (1=mono, 2=stereo)
    private var channels: Int = 2

    /// Decoding queue for async processing
    private let decodeQueue: DispatchQueue

    /// Flag indicating if decoder is actively processing
    /// Guarded by stateLock — written by the control plane, read by the loop.
    private var isDecoding: Bool = false

    /// Flag to track if decoder was manually stopped (vs natural completion)
    /// Guarded by stateLock.
    private var manualStop: Bool = false

    /// Guards decoder state shared between the control plane and the decode
    /// loop: decodeGeneration, isDecoding, manualStop, skipAheadBytesRemaining,
    /// and the write-position math (totalBytesPushed + the boundary fields
    /// flushBuffer resets). bd LMS_StreamTest-433.2.2.
    private let stateLock = NSLock()

    /// Bumped by every startDecodingFromURL/stopDecoding. A queued start or a
    /// running decode loop whose captured generation no longer matches has
    /// been superseded and must exit without touching current-generation
    /// state. Guarded by stateLock.
    private var decodeGeneration: Int = 0

    /// The network open blocking decodeQueue right now: its generation and the
    /// token BASS_StreamCancel knows it by (BASS_StreamCreateURL's `user`,
    /// which names the request even with no download callback). Guarded by
    /// stateLock. bd 92bz.30
    private var openInFlight: (generation: Int, token: UnsafeMutableRawPointer)?
    /// Source of open tokens: never null, never reused, never dereferenced.
    /// Guarded by stateLock.
    private var lastOpenToken: UInt = 0

    /// Track total bytes decoded and pushed (for debugging)
    private var totalBytesPushed: UInt64 = 0

    /// STAT telemetry snapshot, stashed by the decode loop each iteration
    /// (the loop owns decoderStream — see statTelemetry()). Guarded by stateLock.
    /// streamBuffered = downloaded but not yet decoded; bytesReceived =
    /// downloaded since the current decoder stream started.
    private var statStreamBufferedBytes: UInt64 = 0
    private var statStreamBytesReceived: UInt64 = 0
    /// The decoder stream's HTTP connection is open (snapshot, as above).
    private var statStreamConnected = false
    /// Where the last natural decode end left the decoding track, in track
    /// seconds. A cut connection ends exactly like the real end of a track
    /// (the socket closes), so the coordinator compares this with the track's
    /// duration when the end came while it couldn't reach the server.
    /// Guarded by stateLock.
    private var lastDecodeEndSeconds: Double?

    /// Set by abandonNetworkStream(): the decode loop treats a starved network
    /// stream as ended, so the coordinator can continue from a downloaded copy
    /// (a frozen download in a dead spot never closes on its own). Guarded by stateLock.
    private var abandonNetworkRequested = false

    /// The decoder stream is a downloaded copy (file), whose position is track
    /// time exactly. Decode queue only.
    private var decoderIsLocalFile = false

    /// The last ~2s of PCM pushed to the push stream (interleaved float), so
    /// a continuation from a downloaded copy can find exactly where the
    /// stream left off. Decode queue only.
    private var recentPCM = RecentPCM()

    /// The current decoder stream as the control plane may see it.
    struct StreamState: Equatable {
        /// The current start got its stream (false while its request is still out, and after a stop).
        var opened: Bool
        /// The HTTP download is still open.
        var connected: Bool
        /// The decode ended at the end of its data (STMd was due).
        var completedNaturally: Bool
        /// Track seconds reached when it ended (nil while decoding).
        var decodedEndSeconds: Double?
        /// The decoding track is the next one: the current one's tail is still playing.
        var decodingAhead: Bool
    }

    func streamState() -> StreamState {
        stateLock.lock()
        defer { stateLock.unlock() }
        // decodeCompletedNaturally is consumed by the drain (handleBufferEnd);
        // lastDecodeEndSeconds survives it, so a drained natural end still reads
        // as one here and isn't taken for a cut (rig O13: a jump to the end).
        return StreamState(opened: isDecoding || lastDecodeEndSeconds != nil,
                           connected: statStreamConnected,
                           completedNaturally: decodeCompletedNaturally || lastDecodeEndSeconds != nil,
                           decodedEndSeconds: lastDecodeEndSeconds,
                           decodingAhead: trackBoundaryPosition != nil)
    }

    /// Armed by the decode loop's natural-completion exits; consumed by
    /// handleBufferEnd so a buffer STALL only reports end-of-playback (STMu)
    /// when the track's data really finished decoding — never at track start
    /// (empty buffer before first push) or on a mid-track network stall.
    /// Cleared whenever a new decode starts or the stream is stopped/flushed.
    /// Guarded by stateLock. bd LMS_StreamTest-nzj
    private var decodeCompletedNaturally = false

    /// Seconds of audio content discarded by skipAhead drift corrections since
    /// the current track started playing. Skipped bytes never enter the push
    /// stream, so BASS's playback position under-represents song content by
    /// this amount — getCurrentPosition adds it back. Kept OUT of
    /// totalBytesPushed: that is the write position ("writep") boundary marks
    /// are measured against, and counting discarded bytes there pushed every
    /// later boundary past the true track start (late STMs).
    /// Guarded by stateLock. bd LMS_StreamTest-433.5.1
    private var skippedSecondsThisTrack: Double = 0

    /// Track bytes at last buffer diagnostic log (for throttling)
    private var lastBufferDiagnosticBytes: UInt64 = 0

    /// Track boundary position in buffer (for gapless transitions)
    private var trackBoundaryPosition: UInt64?

    /// Flag to mark boundary on next decoded chunk (like squeezelite's decode.new_stream)
    /// Set when new STRM arrives, cleared when first chunk of new track is written
    /// This ensures boundary is marked AFTER old decoder finishes pushing buffered audio
    private var pendingTrackBoundary: Bool = false

    /// Track start time offset (seconds into track where this stream starts)
    /// Used for server-side seeks where stream starts at non-zero track position
    private var trackStartTimeOffset: Double = 0.0
    /// The playing track's start offset while the next one is queued behind
    /// it: a gapless start overwrites trackStartTimeOffset at once, but the
    /// old track's position is reported until the boundary is crossed.
    private var previousTrackStartTimeOffset: Double = 0.0

    /// Metadata for next track (applied at boundary)
    private var nextTrackMetadata: TrackMetadata?

    /// Last time we logged "buffer empty" message (for rate limiting)
    private var lastBufferEmptyLogTime: Date = .distantPast

    /// Last time we logged "before boundary" position (for rate limiting to prevent duplicate logs)
    private var lastBeforeBoundaryLogTime: Date = .distantPast

    /// Current track start position (for accurate position tracking)
    private var trackStartPosition: UInt64 = 0

    /// Previous track start position (for reporting position before boundary crossed)
    /// When queueing gapless track, trackStartPosition gets updated to boundary
    /// But we need to keep reporting old track's position until boundary is reached
    private var previousTrackStartPosition: UInt64 = 0

    /// Pending track info for deferred start (when format mismatch during gapless transition)
    /// When next track has different sample rate/channels, we defer starting it until current track finishes
    private var pendingTrack: PendingTrackInfo? = nil
    /// For tests: a track is waiting for the buffer to empty.
    var hasDeferredTrack: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingTrack != nil
    }

    /// Information about a track that's waiting to start (due to format mismatch)
    /// Stores decoder handle to keep HTTP connection alive and preserve position 0:00
    private struct PendingTrackInfo {
        let url: String
        let format: String
        let decoderStream: HSTREAM  // Keep HTTP connection alive!
        let sampleRate: Int
        let channels: Int
    }

    /// Maximum total buffer (playback + queue) before throttling decoder.
    /// Squeezelite uses ~10s but runs on LAN. We need cellular dead spot resilience.
    /// 30 seconds at 48kHz stereo float32 = 48000 * 2 * 4 * 30 = 11,520,000 bytes (~11MB).
    /// Tradeoff: STMd fires ~30s before track end (vs 260s before with old unbounded queue).
    private let maxBufferSize: Int = 11_520_000

    // MARK: - Silent Recovery Support
    /// Flag to mute the next stream creation (for silent app foreground recovery)
    /// When true, DSP gain is set to 0.001 immediately upon push stream playback start
    var muteNextStream: Bool = false

    /// Output-stage (BASS_ATTRIB_VOL) instant mute engaged (bd 34l pre-mute).
    /// While true, setVolume stores but doesn't write, so a server volume
    /// command can't unmute early. Cleared by restoreOutputVolume().
    private var outputMuted: Bool = false

    // MARK: - Volume and ReplayGain Support
    /// Current volume level (0.0 to 1.0) - applied via BASS_ATTRIB_VOL
    private var currentVolume: Float = 1.0

    /// Current replay gain (linear multiplier) - applied via BASS_ATTRIB_VOLDSP
    /// Server sends as 16.16 fixed point, converted to float (e.g., 0.501 for -6dB)
    private var currentReplayGain: Float = 1.0

    /// Pending replay gain for next track (like squeezelite's output.next_replay_gain)
    /// Stored when gapless preload arrives, applied when playback reaches the track boundary
    private var pendingReplayGain: Float?

    /// Registered sync handles (for cleanup)
    private var trackBoundarySyncs: [HSYNC] = []

    /// CRITICAL: Separate storage for STALL sync (buffer end detection)
    /// This sync must persist across track boundaries to detect when buffer empties
    /// for deferred track starts (format mismatch scenarios)
    private var stallSync: HSYNC = 0

    /// Throttle log counter to avoid spam (throttle can happen 10x/sec)
    private var throttleLogCounter: Int = 0

    // MARK: - Synchronized Start for Multi-Room Audio

    /// Target jiffies time for synchronized start (nil = start immediately)
    private var syncStartJiffies: TimeInterval?

    /// Monitoring timer for delayed start
    private var syncStartMonitorTimer: Timer?

    /// Flag to track if we're buffering for synchronized start
    private var isWaitingForUnpause: Bool = false

    // MARK: - Measured Bitrate (BASS_FILEPOS_DOWNLOAD-based)

    /// Sample of HTTP-download progress on `decoderStream`. Used to compute
    /// the actual on-the-wire bitrate over a moving window — codec-agnostic,
    /// unlike `BASS_ATTRIB_BITRATE` which BASSFLAC and BASSOPUS don't report
    /// usefully. The LMS `r` tag is also wrong for transcoded streams (it's
    /// the source file's bitrate; e.g. "2830kbps" for a FLAC transcoded down
    /// to Opus). See `Architecture/Stream Start Coordination.md`.
    private struct BitrateSample {
        let bytes: UInt64
        let timestamp: TimeInterval
    }
    private var bitrateSamples: [BitrateSample] = []
    private var bitrateMeasurementStart: TimeInterval?
    /// Window over which we compute the average download rate. Long enough to
    /// smooth VBR frame-to-frame variance; short enough to feel responsive on
    /// bitrate changes (e.g., when the user re-selects audio format mid-stream).
    private let bitrateMeasurementWindow: TimeInterval = 10.0
    /// BASS pre-fills its HTTP buffer at network speed, so the first few
    /// seconds of download rate is much higher than the encoded bitrate.
    /// After the buffer is full, BASS throttles to match decoder consumption,
    /// which equals the encoded bitrate.
    private let bitrateInitialIgnore: TimeInterval = 3.0

    /// Called by SlimProtoCoordinator's 1Hz heartbeat. Returns a measured
    /// bitrate string formatted like LMS's `r` tag (e.g. "192kbps" or
    /// "192kbps VBR"), or nil if a stable measurement isn't yet available.
    /// Coordinator passes the result to AudioPlayer.applyMeasuredBitrate;
    /// nil clears the measured override and the LMS server value (if any)
    /// shows through as the fallback.
    func sampleMeasuredBitrate() -> String? {
        guard decoderStream != 0 else { return nil }

        if decoderIsLocalFile {
            // A saved copy: its average bitrate (LMS's is the source file's).
            let size = BASS_StreamGetFilePosition(decoderStream, DWORD(BASS_FILEPOS_END))
            let seconds = BASS_ChannelBytes2Seconds(decoderStream, BASS_ChannelGetLength(decoderStream, DWORD(BASS_POS_BYTE)))
            guard size != UInt64.max, seconds > 0 else { return nil }
            return "\(Int(Double(size) * 8 / seconds / 1000))kbps"
        }

        let now = ProcessInfo.processInfo.systemUptime
        let bytes = BASS_StreamGetFilePosition(decoderStream, DWORD(BASS_FILEPOS_DOWNLOAD))

        // BASS returns -1 (= UInt64.max) when the file-position interface isn't
        // implemented for this stream — e.g., some remote-stream protocols.
        // Return nil so the LMS-reported value can show through.
        guard bytes != UInt64.max else { return nil }

        // First sample anchors the measurement window.
        if bitrateMeasurementStart == nil {
            bitrateMeasurementStart = now
            bitrateSamples = [BitrateSample(bytes: bytes, timestamp: now)]
            return nil
        }

        bitrateSamples.append(BitrateSample(bytes: bytes, timestamp: now))

        // Trim to the moving window.
        let cutoff = now - bitrateMeasurementWindow
        bitrateSamples.removeAll { $0.timestamp < cutoff }

        // Suppress during the initial prefetch burst — accumulate samples so
        // we have history when we cross the threshold, but don't publish.
        guard now - (bitrateMeasurementStart ?? now) > bitrateInitialIgnore else {
            return nil
        }

        guard let first = bitrateSamples.first,
              let last = bitrateSamples.last,
              last.timestamp - first.timestamp > 1.0,
              last.bytes > first.bytes else {
            return nil
        }

        let deltaBytes = Double(last.bytes - first.bytes)
        let deltaTime = last.timestamp - first.timestamp
        let kbps = Int((deltaBytes * 8.0 / 1000.0) / deltaTime)

        // Sanity bound — pathological values point at math/wraparound bugs,
        // not a real bitrate.
        guard kbps > 0, kbps < 100_000 else { return nil }

        let isVBR = detectVBR(samples: bitrateSamples)
        return isVBR ? "\(kbps)kbps VBR" : "\(kbps)kbps"
    }

    /// Estimate VBR via coefficient of variation across the per-sample
    /// instantaneous rates. CBR streams hold a steady byte-per-second rate
    /// (CV ~= 0); VBR streams vary 10-30% by content complexity.
    private func detectVBR(samples: [BitrateSample]) -> Bool {
        guard samples.count >= 4 else { return false }
        var rates: [Double] = []
        for i in 1..<samples.count {
            let prev = samples[i - 1]
            let curr = samples[i]
            let dt = curr.timestamp - prev.timestamp
            guard dt > 0.5, curr.bytes > prev.bytes else { continue }
            rates.append(Double(curr.bytes - prev.bytes) / dt)
        }
        guard rates.count >= 3 else { return false }
        let mean = rates.reduce(0, +) / Double(rates.count)
        guard mean > 0 else { return false }
        let variance = rates.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(rates.count)
        let cv = variance.squareRoot() / mean
        return cv > 0.10
    }

    private func resetBitrateMeasurement() {
        bitrateSamples.removeAll()
        bitrateMeasurementStart = nil
    }

    // MARK: - Buffer Skip Ahead for Multi-Room Audio

    /// Number of bytes remaining to skip (for drift correction when player is behind).
    /// Decoder loop checks this and discards data instead of pushing to BASS.
    /// Note: effect is delayed by the BASS push-queue depth (currently ~30s headroom
    /// for cellular resilience). Server-side skipAhead corrections will be slow to
    /// take effect — this is the trade-off documented in the sync drift plan.
    private var skipAheadBytesRemaining: Int = 0

    // MARK: - PauseForInterval for sync correction (Fix 2 in sync drift plan)

    /// Pending BASS_ChannelStart work item for sync-correction pauseForInterval.
    /// Cancelled when superseded by stop/flush/another pause/unpause/skipAhead/free.
    private var pendingResumeWorkItem: DispatchWorkItem?
    var hasPendingResume: Bool { pendingResumeWorkItem != nil }

    /// Generation counter for pendingResumeWorkItem. Defends against BASS handle
    /// reuse: after BASS_StreamFree, the same DWORD value may be allocated to a
    /// new stream. Incrementing this counter on cancel/free invalidates any
    /// in-flight closure even if it already passed the cancel check.
    private var pauseGeneration: Int = 0

    // MARK: - Buffer Ready Signaling for Multi-Room Audio

    /// Flag to track if we've sent STMl (buffer loaded) for current track
    /// Reset when starting new track, set when buffer threshold reached
    private var sentSTMl: Bool = false

    /// Write position (totalBytesPushed) at the current track's decode start.
    /// The STMl buffer-ready check measures bytes pushed for THIS track as
    /// (totalBytesPushed - stmlBaselineBytes) — totalBytesPushed itself is
    /// deliberately cumulative across gapless tracks, so comparing it directly
    /// against the threshold made STMl fire on the first chunk of every track
    /// after the first. Guarded by stateLock. bd LMS_StreamTest-433.4.5
    private var stmlBaselineBytes: UInt64 = 0

    /// Buffer threshold for STMl signaling (2 seconds of audio)
    /// When buffer reaches this level, we signal server we're ready for sync
    private var bufferReadyThreshold: Int {
        return sampleRate * channels * 4 * 2  // 2 seconds
    }

    /// Start playback at a specific jiffies time for synchronized multi-room audio
    /// - Parameter targetJiffies: Target jiffies time (ProcessInfo.systemUptime when to start)
    ///
    /// This delays BASS_ChannelPlay() until the target time while continuing to buffer audio
    /// data via BASS_StreamPutData(). This allows multiple players to start in sync.
    func startAtJiffies(_ targetJiffies: TimeInterval) {
        os_log(.info, log: logger, "🎯 Scheduling synchronized start in %.0f ms", (targetJiffies - ProcessInfo.processInfo.systemUptime) * 1000)

        // Store target jiffies and set waiting flag
        syncStartJiffies = targetJiffies
        isWaitingForUnpause = true

        // Start monitoring timer (check every 100ms like AudioPlayer)
        startSyncStartMonitoring(targetJiffies: targetJiffies)
    }

    /// Pre-set the sync-waiting flag, called when the server's 'strm s' command has
    /// autostart='0' or '2' (= "wait for unpause"). This prevents `flushBuffer()` and
    /// `startPlayback()` from calling BASS_ChannelPlay before the matching 'u' command
    /// arrives with synchronized jiffies. Without this, BASS plays ~300ms of audio
    /// during the 's' → 'u' gap, putting us ahead of squeezelite peers at sync start.
    func markUnpausePending() {
        isWaitingForUnpause = true
        os_log(.info, log: logger, "🎯 Sync start pending (autostart='0'/'2') — will wait for u command")
    }

    /// Start monitoring timer for synchronized start
    private func startSyncStartMonitoring(targetJiffies: TimeInterval) {
        // Clean up any existing timer first
        stopSyncStartMonitoring()

        os_log(.info, log: logger, "🎯 Starting sync start monitoring timer")

        // CRITICAL: Timer must be scheduled on main thread - socket callbacks are on background thread
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            self.syncStartMonitorTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self else { return }

            let currentJiffies = ProcessInfo.processInfo.systemUptime

            // Check if we've reached the target time
            if currentJiffies >= targetJiffies {
                os_log(.info, log: self.logger, "🎯 Target jiffies reached! (%.0f ms past the start time)", (currentJiffies - targetJiffies) * 1000)
                os_log(.info, log: self.logger, "▶️ Starting synchronized playback NOW")

                // Clear waiting flag and start playback
                self.isWaitingForUnpause = false
                self.syncStartJiffies = nil
                self.stopSyncStartMonitoring()

                // Now actually start BASS playback
                guard self.pushStream != 0 else {
                    os_log(.error, log: self.logger, "❌ Cannot start - no push stream")
                    return
                }

                // SILENT RECOVERY: mute BEFORE ChannelPlay — VOLDSP set after
                // play starts is delayed by the playback buffer (bd 34l).
                if self.muteNextStream {
                    self.applyMuting()
                }

                let result = BASS_ChannelPlay(self.pushStream, 0)

                if result != 0 {
                    os_log(.info, log: self.logger, "✅ Synchronized playback started successfully (muted: %{public}s)", self.muteNextStream ? "YES" : "NO")
                    self.delegate?.audioStreamDecoderDidStartPlayback(self)
                } else {
                    let error = BASS_ErrorGetCode()
                    os_log(.error, log: self.logger, "❌ Synchronized play failed: %d", error)
                }
            }
        }
        } // end DispatchQueue.main.async
    }

    /// Stop sync start monitoring timer
    private func stopSyncStartMonitoring() {
        syncStartMonitorTimer?.invalidate()
        syncStartMonitorTimer = nil
    }

    // MARK: - PauseForInterval for Multi-Room Audio (Fix 2 in sync drift plan)

    /// Pause the push stream for `duration` seconds, then resume.
    /// Server uses this (strm 'p' with non-zero interval) to slow down a player that's
    /// ahead of the sync group. BASS_ChannelPause freezes BASS_POS_BYTE; the iOS HAL
    /// ring drains for outputLatency (~16ms typical) then speaker silent. After
    /// `duration` wall time, BASS_ChannelStart resumes from the same music position.
    /// Apparent stream start time on the server shifts forward by `duration`,
    /// matching reference player.
    ///
    /// Replaces the previous BASS_StreamPutData(silence) approach which appended silence
    /// to the END of the queue (no effect on currently-playing music — Bug 3).
    func playSilence(duration: TimeInterval) {
        guard pushStream != 0 else {
            os_log(.error, log: logger, "❌ Cannot pauseForInterval - no push stream")
            return
        }
        guard duration > 0 else {
            os_log(.info, log: logger, "🔇 Zero duration pauseForInterval - skipping")
            return
        }

        // Supersede any existing pause window
        pendingResumeWorkItem?.cancel()

        // Treat PLAYING and PAUSED as both valid entry states for pauseForInterval:
        // - PLAYING: pause now, schedule resume.
        // - PAUSED: already paused (e.g. a prior pauseForInterval is still in window
        //   and was just superseded by us cancelling its resume); skip the redundant
        //   pause call but still schedule a new resume so the stream doesn't strand
        //   paused forever. Without this branch, BASS_ChannelPause returns FALSE on
        //   an already-paused stream (BASS_ERROR_NOPLAY) and we'd bail without
        //   scheduling resume — silent failure mode if the server ever rapid-fires
        //   sync corrections.
        let state = BASS_ChannelIsActive(pushStream)
        switch state {
        case DWORD(BASS_ACTIVE_PLAYING):
            BASS_ChannelPause(pushStream)
            os_log(.info, log: logger, "⏸️🔇 BASS_ChannelPause for %.3f seconds (drift correction)", duration)
        case DWORD(BASS_ACTIVE_PAUSED):
            os_log(.info, log: logger, "⏸️🔇 Already paused — extending pause window for %.3f seconds (supersede)", duration)
        default:
            // STOPPED or STALLED — nothing to pause, nothing to schedule.
            os_log(.info, log: logger, "playSilence: stream not playing/paused (state=%d), skipping", state)
            return
        }

        pauseGeneration += 1
        let myGeneration = pauseGeneration
        let myStream = pushStream

        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Generation guard: if cancelPendingResume() ran (e.g., stop/flush/free),
            // it incremented pauseGeneration. Bail if our generation is stale.
            guard self.pauseGeneration == myGeneration else {
                os_log(.info, log: self.logger, "⏸️→▶️ Resume skipped — generation mismatch (cancelled)")
                return
            }
            self.pendingResumeWorkItem = nil
            // Stream identity guard: BASS_StreamFree may have freed our handle and
            // BASS may have reused the DWORD for a new stream. Don't start the wrong stream.
            guard self.pushStream != 0, self.pushStream == myStream else {
                os_log(.info, log: self.logger, "⏸️→▶️ Resume skipped — stream handle changed")
                return
            }
            BASS_ChannelStart(self.pushStream)
            os_log(.info, log: self.logger, "▶️ Resumed after pauseForInterval")
        }
        pendingResumeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    /// Cancel any pending resume scheduled by playSilence().
    /// Called by stop/flush/skipAhead/unpause/freeStream paths to prevent
    /// a stale BASS_ChannelStart firing after the stream has changed state.
    func cancelPendingResume() {
        if pendingResumeWorkItem != nil {
            pendingResumeWorkItem?.cancel()
            pendingResumeWorkItem = nil
            // Invalidate any in-flight closure that may have already passed the cancel check.
            pauseGeneration += 1
            os_log(.debug, log: logger, "🚫 Cancelled pending resume work item")
        }
    }

    // MARK: - Rate Matching for Multi-Room Audio Drift Correction

    /// Slide BASS_ATTRIB_FREQ to apply a small playback-rate offset.
    /// Used by SyncController for sub-100ms drift corrections — inaudible at ±0.5%.
    /// - Parameter offsetPct: fraction (e.g. 0.005 = +0.5%, -0.005 = -0.5%). Pass 0 to return to nominal.
    func setRateOffsetPct(_ offsetPct: Double) {
        guard pushStream != 0 else { return }
        let newFreq = Float(Double(sampleRate) * (1.0 + offsetPct))
        let result = BASS_ChannelSlideAttribute(pushStream, DWORD(BASS_ATTRIB_FREQ), newFreq, DWORD(SyncControllerConstants.slideDurationMs))
        if result == 0 {
            os_log(.error, log: logger, "❌ SlideAttribute FREQ failed: %d", BASS_ErrorGetCode())
        }
    }

    /// Snap BASS_ATTRIB_FREQ immediately (no slide). Used by SyncController.reset()
    /// on stream recreate / reconnect where a smooth glissando would be the wrong shape.
    func setRateOffsetPctImmediate(_ offsetPct: Double) {
        guard pushStream != 0 else { return }
        let newFreq = Float(Double(sampleRate) * (1.0 + offsetPct))
        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_FREQ), newFreq)
    }

    // MARK: - Buffer Skip Ahead for Multi-Room Audio

    /// Skip ahead by discarding decoded audio for a specified duration (drift correction when player is behind)
    /// - Parameter duration: Duration to skip in seconds
    ///
    /// This reads from the decoder but doesn't push to BASS, effectively skipping ahead.
    /// Used when this player is behind the sync group and needs to catch up.
    func skipAhead(duration: TimeInterval) {
        guard pushStream != 0 else {
            os_log(.error, log: logger, "❌ Cannot skip ahead - no push stream")
            return
        }

        guard duration > 0 else {
            os_log(.info, log: logger, "⏩ Zero duration skip - ignoring")
            return
        }

        os_log(.info, log: logger, "⏩ Skipping ahead %.3f seconds for drift correction", duration)

        // Calculate how many bytes to skip
        // Float samples = 4 bytes per sample
        let bytesPerSecond = sampleRate * channels * 4
        let bytesToSkip = Int(duration * Double(bytesPerSecond))

        // Set the skip counter - decoder loop will discard this many bytes.
        // skipAhead is called from the control plane while the loop runs on
        // decodeQueue, so the counter is guarded by stateLock.
        stateLock.lock()
        skipAheadBytesRemaining = bytesToSkip
        stateLock.unlock()

        os_log(.info, log: logger, "⏩ Will discard next %d bytes (%.3f seconds) from decoder",
               bytesToSkip, duration)
    }

    // MARK: - Delegate

    weak var delegate: AudioStreamDecoderDelegate?
    weak var audioPlayer: AudioPlayer?  // Reference to update stream info

    // MARK: - Initialization

    init() {
        decodeQueue = DispatchQueue(label: "com.lyrplay.decoder", qos: .userInitiated)
        #if DEBUG
        os_log(.info, log: logger, "✅ AudioStreamDecoder initialized")
        #endif
    }

    // MARK: - Push Stream Management

    /// Initialize BASS push stream (called once per playback session)
    func initializePushStream(sampleRate: Int = 44100, channels: Int = 2) {
        self.sampleRate = sampleRate
        self.channels = channels

        os_log(.info, log: logger, "🎵 Creating push stream: %d Hz, %d channels", sampleRate, channels)

        // CRITICAL: Set the audio session rate to match content for bit-perfect playback.
        // Per Ian @ un4seen (topic 20831): Use AVAudioSession.setPreferredSampleRate
        // "BASS will also detect when the output rate is changed" via this method
        // (BASS_DEVICE_REINIT is not needed). Called HERE (not during prefetch) so
        // the rate changes only when the stream is actually recreated.
        // tvOS (API available since tvOS 9) only with "Match Output Sample Rate" on:
        // every switch makes the HDMI sink renegotiate, so off keeps the 48 kHz
        // BASS_Init asked for. Before, tvOS never asked and HDMI always carried
        // 48 kHz whatever the stream's rate (GH #150).
        #if os(tvOS)
        let wantedRate = SettingsManager.shared.matchOutputSampleRate ? sampleRate : 48000
        #else
        let wantedRate = sampleRate
        #endif
        do {
            let session = AVAudioSession.sharedInstance()
            let currentRate = session.sampleRate

            if Int(currentRate) != wantedRate {
                os_log(.info, log: logger, "🔄 Session rate (%.0fHz) != wanted rate (%dHz, stream %dHz) - updating", currentRate, wantedRate, sampleRate)

                // Set preferred sample rate - honoured for external DACs / HDMI sinks
                // that support it; built-in speakers may stay at 48kHz
                try session.setPreferredSampleRate(Double(wantedRate))

                // BASS detects the rate change (StreamFormat listener) - verify what we got
                var deviceInfo = BASS_INFO()
                if BASS_GetInfo(&deviceInfo) != 0 {
                    let finalRate = Int(deviceInfo.freq)
                    let actualRate = Int(session.sampleRate)

                    if finalRate == sampleRate && actualRate == sampleRate {
                        os_log(.info, log: logger, "✅ Bit-perfect playback: %.0fHz → %dHz (session + BASS device)", currentRate, finalRate)
                    } else if actualRate == wantedRate {
                        os_log(.info, log: logger, "✅ Session at %dHz (BASS shows %dHz)", actualRate, finalRate)
                    } else {
                        os_log(.info, log: logger, "ℹ️ Device limited to %dHz (session: %dHz) - audio will be resampled from %dHz", finalRate, actualRate, sampleRate)
                    }
                }
                // The check above runs microseconds after the request; the route
                // (an HDMI receiver renegotiating, GH #150) settles later. Log what
                // the output really runs at, at .default so the diagnostic export
                // has it: requested vs honoured vs BASS's mix tells "ignored by
                // tvOS" from "BASS didn't follow".
                let requested = wantedRate
                let streamRate = sampleRate
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self = self else { return }
                    var info = BASS_INFO()
                    let bassRate = BASS_GetInfo(&info) != 0 ? Int(info.freq) : 0
                    let s = AVAudioSession.sharedInstance()
                    let port = s.currentRoute.outputs.first
                    os_log(.default, log: self.logger,
                           "🔊 Output rate (stream %dHz): requested %dHz, preferred %.0fHz, session %.0fHz, BASS %dHz, route %{public}s/%{public}s, %dch",
                           streamRate, requested, s.preferredSampleRate, s.sampleRate, bassRate,
                           port?.portType.rawValue ?? "none", port?.portName ?? "none", s.outputNumberOfChannels)
                    // Settings → Signal Path, and on iOS the now-playing line
                    AudioManager.shared.audioPlayer.updateOutputDeviceInfo()
                }
            } else {
                os_log(.debug, log: logger, "✅ Session rate already %.0fHz (stream %dHz)", currentRate, sampleRate)
            }
        } catch {
            os_log(.error, log: logger, "❌ Failed to set preferred sample rate: %{public}s", error.localizedDescription)

            // Still check BASS device rate for logging
            var deviceInfo = BASS_INFO()
            if BASS_GetInfo(&deviceInfo) != 0 {
                os_log(.info, log: logger, "ℹ️ Continuing with BASS device at %dHz", Int(deviceInfo.freq))
            }
        }

        // Create push stream with STREAMPROC_PUSH
        // STREAMPROC_PUSH is defined as (STREAMPROC*)-1 in bass.h
        // Use helper function from bridging header to get the sentinel value
        pushStream = BASS_StreamCreate(
            UInt32(sampleRate),
            UInt32(channels),
            DWORD(BASS_SAMPLE_FLOAT),  // 32-bit float samples like squeezelite
            getLyrPlayStreamProcPush(),  // STREAMPROC_PUSH = -1
            nil
        )

        guard pushStream != 0 else {
            let error = BASS_ErrorGetCode()
            if error == BASS_ERROR_INIT {
                os_log(.error, log: logger, "❌ Push stream creation failed: BASS not initialized (media services re-init failed?)")
            } else {
                os_log(.error, log: logger, "❌ Push stream creation failed: %d", error)
            }
            return
        }

        // Safety net: BASS hard limit on queue (above our throttle target)
        // Throttle targets ~30s (11.5MB), this is a backstop at ~50MB
        let hardLimitBytes: Float = 50_000_000  // 50 MB
        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_PUSH_LIMIT), hardLimitBytes)
        os_log(.info, log: logger, "🔒 Set push stream queue limit: %.0f MB", hardLimitBytes / 1_048_576)

        // Set up buffer stall detection
        setupSyncCallbacks()

        // Apply stored volume setting (server may have sent audg before stream existed).
        // While the instant mute is engaged (bd 34l), the new stream must come up at
        // VOL=0 too — restoreOutputVolume() writes the stored value to this handle.
        if outputMuted {
            BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), 0.0)
            os_log(.info, log: logger, "🔇 New stream created VOL-muted (instant mute engaged)")
        } else if currentVolume != 1.0 {
            BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), currentVolume)
            os_log(.info, log: logger, "🔊 Applied stored volume to new stream: %.2f", currentVolume)
        }

        // SILENT RECOVERY: mute at creation, before any sample is processed.
        // VOLDSP changes during playback are delayed by BASS's playback buffer
        // (docs: "not heard instantaneously due to buffering") — a mute applied
        // at/after ChannelPlay lets the buffered head of the stream play at
        // full gain, which was the intermittent app-open blip (bd 34l). Here
        // the stream has processed zero samples, so everything is muted.
        if muteNextStream {
            applyMuting()
        }

        os_log(.info, log: logger, "✅ Push stream created: handle=%d", pushStream)

        // SyncController hook (D4): fresh stream → reset rate offset & drift residual.
        // Marshal to main so the controller's main-thread invariant holds.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.audioStreamDecoderDidRecreatePushStream(self)
        }
    }

    /// Set up BASS sync callbacks for monitoring
    private func setupSyncCallbacks() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // Buffer stall monitoring - also detects buffer end for push streams
        // For push streams, STALL with data=0 means buffer empty (track finished)
        // This is how we detect when to start deferred tracks
        // CRITICAL: Store separately from trackBoundarySyncs so it persists across track boundaries
        stallSync = BASS_ChannelSetSync(
            pushStream,
            DWORD(BASS_SYNC_STALL),
            0,
            bassBufferEndCallback,  // Use buffer end callback to handle deferred tracks
            selfPtr
        )

        os_log(.info, log: logger, "✅ Sync callbacks registered (STALL sync: %d)", stallSync)
    }

    /// Start BASS playback of push stream
    func startPlayback() -> Bool {
        guard pushStream != 0 else {
            os_log(.error, log: logger, "❌ Cannot start playback - no push stream")
            return false
        }

        // If waiting for synchronized start, don't play immediately
        // Decoder loop will continue buffering data via BASS_StreamPutData
        // Timer will call BASS_ChannelPlay when target jiffies is reached
        if isWaitingForUnpause {
            os_log(.debug, log: logger, "🎯 Buffering for synchronized start (in %.0f ms) - NOT starting playback yet", ((syncStartJiffies ?? ProcessInfo.processInfo.systemUptime) - ProcessInfo.processInfo.systemUptime) * 1000)
            os_log(.debug, log: logger, "📊 Decoder will continue pushing data, playback will start at target time")
            return true  // Return success - we're ready, just waiting for sync time
        }

        // SILENT RECOVERY: mute BEFORE ChannelPlay. VOLDSP set after play starts
        // is delayed by the playback buffer (bd 34l) — the buffered head would
        // play at full gain. Normally already muted at stream creation; this
        // re-assert covers a stream that existed before recovery armed.
        if muteNextStream {
            applyMuting()
        }

        let result = BASS_ChannelPlay(pushStream, 0)

        if result != 0 {
            os_log(.info, log: logger, "▶️ Push stream playback started (muted: %{public}s)", muteNextStream ? "YES" : "NO")
            // The control plane is main-confined (bd 433.2.1). Keep the call
            // synchronous when already on main — the deferred-STMs handshake
            // relies on the callback firing in the same turn as ChannelPlay —
            // and marshal when called from decodeQueue (format-mismatch path).
            if Thread.isMainThread {
                delegate?.audioStreamDecoderDidStartPlayback(self)
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.audioStreamDecoderDidStartPlayback(self)
                }
            }
            return true
        } else {
            let error = BASS_ErrorGetCode()
            os_log(.error, log: logger, "❌ Push stream play failed: %d", error)
            return false
        }
    }

    /// Pause push stream playback
    func pausePlayback() {
        guard pushStream != 0 else { return }
        BASS_ChannelPause(pushStream)
        os_log(.info, log: logger, "⏸️ Push stream paused")
    }

    /// Resume push stream playback
    func resumePlayback() {
        guard pushStream != 0 else {
            os_log(.error, log: logger, "[APP-RECOVERY] ❌ Cannot resume - no push stream")
            return
        }

        os_log(.error, log: logger, "[APP-RECOVERY] ▶️ RESUMING PUSH STREAM PLAYBACK")

        // SILENT RECOVERY: Apply muting if requested (for app foreground recovery)
        // resumePlayback() bypasses startPlayback(), so we need to check muteNextStream here too
        if muteNextStream {
            applyMuting()
        } else {
            os_log(.error, log: logger, "[APP-RECOVERY] 🔊 NO MUTING: muteNextStream = FALSE")
        }

        // After AVAudioSession interruption (phone call) or route change, BASS may leave
        // the output device in BASS_ACTIVE_PAUSED_DEVICE. BASS_ChannelPlay then succeeds
        // but produces no audio. BASS docs: "BASS_Start can be used to force resumption."
        let wasStarted = BASS_IsStarted()
        BASS_Start()
        os_log(.info, log: logger, "🔊 BASS_Start before resume (was started: %{public}s)", wasStarted != 0 ? "YES" : "NO")

        let result = BASS_ChannelPlay(pushStream, 0)
        if result != 0 {
            os_log(.error, log: logger, "[APP-RECOVERY] ✅ Push stream resumed successfully (muted: %{public}s)", muteNextStream ? "YES" : "NO")
            delegate?.audioStreamDecoderDidStartPlayback(self)
        } else {
            let error = BASS_ErrorGetCode()
            os_log(.error, log: logger, "[APP-RECOVERY] ❌ Push stream resume failed: BASS error %d", error)
        }
    }

    /// Apply muting (DSP gain) to current push stream — the single mute
    /// primitive for silent recovery (bd 34l); every mute site routes here.
    /// 0.001 rather than true 0.0 (-60dB = effectively silent) to avoid any
    /// potential BASS edge cases with a zero gain value.
    func applyMuting() {
        guard pushStream != 0 else { return }

        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOLDSP), 0.001)
        os_log(.info, log: logger, "🔇 APP OPEN RECOVERY: DSP gain = 0.001 (muted)")
    }

    /// Restore DSP gain after silent recovery (respects active ReplayGain)
    func restoreDSPGain() {
        guard pushStream != 0 else { return }

        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOLDSP), currentReplayGain)
        os_log(.info, log: logger, "🔊 APP OPEN RECOVERY: DSP gain restored to %.4f (ReplayGain-aware)", currentReplayGain)
    }

    /// Instant output-stage mute for the app-foreground pre-mute (bd 34l).
    /// VOLDSP gain is baked into samples at processing time, so it cannot
    /// silence audio already sitting in the playback buffer; BASS_ATTRIB_VOL
    /// applies at the output stage and takes effect immediately. Sets the
    /// flag even with no stream so setVolume can't unmute the window.
    func applyInstantMute() {
        outputMuted = true
        guard pushStream != 0 else { return }
        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), 0.0)
        os_log(.info, log: logger, "🔇 PRE-MUTE: push stream output volume = 0 (instant)")
    }

    /// Undo applyInstantMute(), re-applying the stored server volume.
    /// No-op when the instant mute isn't engaged, so it's safe to call
    /// from every restore path unconditionally.
    func restoreOutputVolume() {
        guard outputMuted else { return }
        outputMuted = false
        guard pushStream != 0 else { return }
        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), currentVolume)
        os_log(.info, log: logger, "🔊 PRE-MUTE: push stream output volume restored to %.2f", currentVolume)
    }

    /// Pause the push stream if it's stalled (BASS_ACTIVE_STALLED). A stream
    /// that stalled while the app was suspended auto-resumes at full volume
    /// the moment the thawed socket delivers data — pausing it here closes
    /// that window (bd 34l). Recovery flushes/recreates the stream anyway.
    func pauseIfStalled() {
        guard pushStream != 0 else { return }
        if BASS_ChannelIsActive(pushStream) == DWORD(BASS_ACTIVE_STALLED) {
            BASS_ChannelPause(pushStream)
            os_log(.info, log: logger, "⏸️ PRE-MUTE: paused stalled push stream")
        }
    }

    // MARK: - Volume Control (Server UI Volume)

    /// Set volume level from server audg command
    /// This controls the playback volume (BASS_ATTRIB_VOL)
    func setVolume(_ volume: Float) {
        let clampedVolume = max(0.0, min(1.0, volume))
        currentVolume = clampedVolume

        guard pushStream != 0 else {
            #if DEBUG
            os_log(.debug, log: logger, "🔊 Volume stored (no stream): %.2f", clampedVolume)
            #endif
            return
        }

        // Don't write while the instant mute is engaged (bd 34l) — the stored
        // value is applied on restoreOutputVolume().
        if outputMuted {
            os_log(.info, log: logger, "🔊 Volume stored (instant mute engaged): %.2f", clampedVolume)
            return
        }

        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), clampedVolume)
        #if DEBUG
        os_log(.debug, log: logger, "🔊 Volume set: %.2f", clampedVolume)
        #endif
    }

    /// Get current volume level
    func getVolume() -> Float {
        // While instant-muted the attribute reads 0; report the stored server
        // volume so UI sync doesn't echo a transient 0 back to the server.
        guard pushStream != 0, !outputMuted else { return currentVolume }

        var volume: Float = 1.0
        BASS_ChannelGetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), &volume)
        return volume
    }

    // MARK: - ReplayGain Support

    /// Apply replay gain from server STRM command
    /// Uses BASS_ATTRIB_VOLDSP for sample-level gain (like squeezelite)
    /// - Parameter gain: Linear gain multiplier (e.g., 0.501 for -6dB, 1.412 for +3dB)
    func setReplayGain(_ gain: Float) {
        // Clamp to safe range — squeezelite doesn't clamp at this stage,
        // but we cap at 4.0 (~+12dB) to prevent extreme amplification
        let clampedGain = min(max(gain, 0.0), 4.0)
        currentReplayGain = clampedGain

        guard pushStream != 0 else {
            os_log(.info, log: logger, "🎚️ ReplayGain stored (no stream): %.4f", clampedGain)
            return
        }

        // Don't apply if we're in silent recovery mode (muteNextStream)
        if muteNextStream {
            os_log(.info, log: logger, "🎚️ ReplayGain stored (muted for recovery): %.4f", clampedGain)
            return
        }

        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOLDSP), clampedGain)
        os_log(.info, log: logger, "🎚️ ReplayGain applied: %.4f", clampedGain)
    }

    /// Apply stored volume and replay gain to current stream
    /// Called after stream creation or when restoring from muted state
    private func applyStoredGainSettings() {
        guard pushStream != 0 else { return }

        // Apply volume
        BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOL), currentVolume)

        // Apply replay gain (only if not in silent recovery mode)
        if !muteNextStream && currentReplayGain != 1.0 {
            BASS_ChannelSetAttribute(pushStream, DWORD(BASS_ATTRIB_VOLDSP), currentReplayGain)
        }

        os_log(.info, log: logger, "🔊 Applied stored settings: volume=%.2f, replayGain=%.4f", currentVolume, currentReplayGain)
    }

    // MARK: - Decoder Stream Management

    /// Start decoding from HTTP URL (like squeezelite's decoder thread)
    /// - Parameters:
    ///   - url: HTTP URL to decode from
    ///   - format: Audio format (flc, mp3, ops, etc.)
    ///   - isNewTrack: Whether this is a new track (for gapless boundary marking)
    ///   - startTime: Seconds into track where this stream starts (for server-side seeks)
    ///   - replayGain: Linear gain multiplier from server (1.0 = no change)
    func startDecodingFromURL(_ url: String, format: String, isNewTrack: Bool = false, startTime: Double = 0.0, replayGain: Float = 1.0) {
        // Claim a generation slot NOW (caller order defines supersession),
        // then do the blocking work on decodeQueue — BASS_StreamCreateURL is
        // a synchronous HTTP connect (up to BASS NET_TIMEOUT ~5s) and must
        // never stall the main thread (bd LMS_StreamTest-433.2.2).
        stateLock.lock()
        decodeGeneration += 1
        let generation = decodeGeneration
        stateLock.unlock()
        cancelSupersededOpen()

        // Store the track start time offset SYNCHRONOUSLY (pre-433.2.2 timing).
        // Position reporting (getCurrentPosition → STAT elapsed → server time →
        // lock screen) adds this offset; if it were set inside the async
        // performStartDecoding, heartbeats in the window until
        // BASS_StreamCreateURL completes would report the OLD track's offset
        // against a flushed stream, making the displayed time hunt around
        // after a playlist-jump seek (bd LMS_StreamTest-egd).
        stateLock.lock()
        if isNewTrack { previousTrackStartTimeOffset = trackStartTimeOffset }  // the playing track keeps its offset
        trackStartTimeOffset = startTime  // also read on the decode queue (markDecodeCompletedNaturally)
        stateLock.unlock()

        decodeQueue.async { [weak self] in
            self?.performStartDecoding(url, format: format, isNewTrack: isNewTrack,
                                       startTime: startTime, replayGain: replayGain,
                                       generation: generation)
        }
    }

    /// Runs on decodeQueue. The decode loop executes inline at the end, so
    /// the serial queue naturally orders: [start A][loop A][start B][loop B] —
    /// a superseded start bails at the generation check, and a superseded
    /// loop exits within one iteration and frees only its own stream.
    private func performStartDecoding(_ url: String, format: String, isNewTrack: Bool, startTime: Double, replayGain: Float, generation: Int) {
        stateLock.lock()
        let superseded = (generation != decodeGeneration)
        stateLock.unlock()
        guard !superseded else {
            os_log(.info, log: logger, "⏭️ Skipping superseded decode start for %{public}s", url.maskingURLCredentials)
            return
        }
        // A start can pass AudioManager's check just before a media services
        // loss; re-check here, before any BASS stream is created (bd 27ye).
        stateLock.lock()
        let suspended = outputSuspended
        stateLock.unlock()
        guard !suspended else {
            os_log(.error, log: logger, "🔄 Media services down - skipping decode start for %{public}s", url.maskingURLCredentials)
            return
        }

        os_log(.info, log: logger, "🎵 Starting decoder for %{public}s: %{public}s (startTime: %.2f, replayGain: %.4f)", format, url.maskingURLCredentials, startTime, replayGain)

        // Reset measured-bitrate state — new track means a new decoder stream
        // with a new BASS_FILEPOS_DOWNLOAD counter starting at 0.
        resetBitrateMeasurement()

        // Reset STMl flag for new track
        sentSTMl = false
        os_log(.info, log: logger, "🎯 Reset sentSTMl flag for new track")

        // Server sends 0.0 when track has no ReplayGain metadata — treat as unity (1.0)
        let effectiveGain = (replayGain > 0.0) ? replayGain : 1.0

        if isNewTrack {
            // Gapless: defer gain until playback reaches the track boundary
            // Like squeezelite's output.next_replay_gain (slimproto.c:384)
            // Current track keeps playing with currentReplayGain until boundary fires
            pendingReplayGain = effectiveGain
            os_log(.info, log: logger, "🎚️ ReplayGain deferred for gapless: pending=%.4f (current=%.4f)", effectiveGain, currentReplayGain)
        } else {
            // Non-gapless (first track / skip): apply immediately, buffer was flushed
            pendingReplayGain = nil
            setReplayGain(effectiveGain)
        }

        // (trackStartTimeOffset is set synchronously in startDecodingFromURL —
        // see bd LMS_StreamTest-egd)

        currentFormat = format

        // DON'T reset totalBytesPushed yet - we need it to mark the boundary first!

        // Create decode-only stream from URL (like squeezelite's streambuf)
        // BASS_STREAM_DECODE = no playback, just decode
        // BASS_SAMPLE_FLOAT = 32-bit float PCM output
        guard let urlCString = url.cString(using: .utf8) else {
            os_log(.error, log: logger, "❌ Invalid URL string")
            return
        }

        // Stream-open timeout for THIS thread only (decodeQueue): BASS's 5s
        // default is shorter than a busy LMS can stall before answering
        // /stream.mp3 (GH #102: 5.1s). squeezelite allows 10s to connect and
        // then waits on the response; a gapless next-track open has the
        // current track's buffered tail to spare. Thread-scoped so the legacy
        // main-thread URL path keeps the 5s default.
        if format == "DSD" {
            // BASS_CONFIG_DSD_FREQ (bassdsd.h): the PCM rate DSD is converted to.
            // The iOS default is 44100. Set per track so a changed Max Sample Rate applies.
            let rate = SettingsManager.dsdConversionRate(maxSampleRate: SettingsManager.shared.maxSampleRate)
            BASS_SetConfig(0x10800, DWORD(rate))
            // BASS_CONFIG_DSD_GAIN: dB added in the conversion (BASSDSD default 6).
            BASS_SetConfig(0x10801, DWORD(SettingsManager.shared.dsdGainDB))
            os_log(.info, log: logger, "🎵 DSD → PCM at %d Hz, gain %d dB",
                   Int(BASS_GetConfig(0x10800)), Int(BASS_GetConfig(0x10801)))
        }
        let createError: Int32
        var lostStreamToSupersededOpen = false
        decoderIsLocalFile = Self.localFilePath(url) != nil
        if let localPath = Self.localFilePath(url) {
            // A downloaded copy (offline playback): decode the file directly.
            decoderStream = BASS_StreamCreateFile(DWORD(BASS_FILE_NAME), localPath, 0, 0,
                                                  DWORD(BASS_STREAM_DECODE | BASS_SAMPLE_FLOAT))
            createError = BASS_ErrorGetCode()
            stateLock.lock()
            supersededOpenEndedAt = nil  // only the network open right after it can have lost its stream
            stateLock.unlock()
            if decoderStream != 0 && startTime > 0 {
                BASS_ChannelSetPosition(decoderStream, BASS_ChannelSeconds2Bytes(decoderStream, startTime), DWORD(BASS_POS_BYTE))
            }
        } else {
            let openBegan = ProcessInfo.processInfo.systemUptime
            // Name the request, so a stop or a newer start can cancel it while
            // it blocks here. Superseded before it got this far: don't send it.
            stateLock.lock()
            lastOpenToken += 1
            let openToken = UnsafeMutableRawPointer(bitPattern: lastOpenToken)
            let supersededBeforeOpen = (generation != decodeGeneration) || openToken == nil
            if let openToken = openToken, !supersededBeforeOpen {
                openInFlight = (generation, openToken)
            }
            let markEpoch = supersededMarkEpoch  // the connection this open's request goes out on
            stateLock.unlock()
            guard !supersededBeforeOpen else {
                os_log(.info, log: logger, "⏭️ Superseded before the open - not requesting %{public}s", url.maskingURLCredentials)
                return
            }
            BASS_SetConfig(DWORD(BASS_CONFIG_NET_TIMEOUT) | DWORD(BASS_CONFIG_THREAD), 15000)
            decoderStream = BASS_StreamCreateURL(
                urlCString,
                0,
                DWORD(BASS_STREAM_DECODE | BASS_SAMPLE_FLOAT),
                nil,
                openToken
            )
            createError = BASS_ErrorGetCode()  // read before the next BASS call overwrites it
            BASS_SetConfig(DWORD(BASS_CONFIG_NET_TIMEOUT) | DWORD(BASS_CONFIG_THREAD), 0)  // back to global
            // This request was on the wire. Superseded meanwhile: the next
            // open may get what this one left. Still current: it answers for
            // any superseded one before it, once (bd 92bz.30).
            stateLock.lock()
            openInFlight = nil
            if generation == decodeGeneration {
                lostStreamToSupersededOpen = decoderStream == 0 && markEpoch == supersededMarkEpoch
                    && Self.openLostStreamToSupersededOpen(
                        error: createError, wasGaplessStart: isNewTrack,
                        openBegan: openBegan, supersededOpenEnded: supersededOpenEndedAt)
                supersededOpenEndedAt = nil
            } else if markEpoch == supersededMarkEpoch {
                supersededOpenEndedAt = ProcessInfo.processInfo.systemUptime
            }  // else: it began on a connection that has dropped since
            stateLock.unlock()
        }

        guard decoderStream != 0 else {
            let error = createError
            let lostStream = lostStreamToSupersededOpen
            os_log(.error, log: logger, "❌ Decoder stream creation failed: %d", error)
            // BASS not initialized (a media services re-init failed, bd 27ye):
            // the track is fine, our output isn't. STMn would make LMS fail
            // the track and skip to the next one, which fails the same way.
            guard Self.openFailureIsTrackError(error) else {
                os_log(.error, log: logger, "❌ BASS not initialized - not reporting STMn (track is not at fault)")
                return
            }
            // Report to the server like the decode-loop error paths do (→ STMn,
            // squeezelite's DECODE_ERROR) — a bare return left the pipeline
            // silently dead: the current track drained its buffer and playback
            // just stopped, no transition, until a skip or recovery kicked it
            // (bd uqi — tester's WireGuard-VPN stops; error 40 = BASS timeout).
            // On STMn the server marks the track failed and advances.
            // Gate on generation, NOT manualStop: manualStop is only cleared on
            // the success path below, so here it still holds the PREVIOUS
            // track's stop state — a reconnect's strm 'q' right before this
            // start left it true and suppressed the STMn, freezing the server
            // in a playing-at-0s zombie state (dead-spot log, 2026-07-14).
            // A stop arriving during creation bumps decodeGeneration, so the
            // generation check covers the case manualStop was guarding.
            stateLock.lock()
            let stillCurrent = (generation == decodeGeneration)
            stateLock.unlock()
            if stillCurrent {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    // Re-check on main: a server 'q' queued ahead of this block
                    // supersedes the start — reporting then would fail the
                    // user's next track and re-arm gapless across the 'q'.
                    self.stateLock.lock()
                    let stillCurrentOnMain = (generation == self.decodeGeneration)
                    self.stateLock.unlock()
                    guard stillCurrentOnMain else { return }
                    self.delegate?.audioStreamDecoderDidFailToOpenStream(self, error: Int(error), wasGaplessStart: isNewTrack,
                                                                         lostStreamToSupersededOpen: lostStream)
                }
            }
            return
        }

        // CRITICAL: Get actual sample rate from decoder stream
        var info = BASS_CHANNELINFO()
        BASS_ChannelGetInfo(decoderStream, &info)
        let actualSampleRate = Int(info.freq)
        let actualChannels = Int(info.chans)

        os_log(.info, log: logger, "✅ Decoder created: %dHz, %dch (expected: %dHz, %dch)",
               actualSampleRate, actualChannels, sampleRate, channels)

        // NOTE: Don't update stream info here! This happens during PREFETCHING.
        // Stream info is updated when track actually starts (just before runDecoderLoop).
        // Updating here would show the NEXT track's sample rate while CURRENT track plays.

        if pushStream == 0 {
            // First track of a session — creation was deferred by
            // startPushStreamPlayback so the stream is born at the decoder's
            // ACTUAL format instead of a 44.1k placeholder that gets torn down
            // on mismatch. Runs here on decodeQueue (same as the mismatch-
            // recreate path below); startPlayback honors isWaitingForUnpause
            // and muteNextStream, and its delegate callback marshals to main.
            // bd LMS_StreamTest-433.5.3
            os_log(.info, log: logger, "🎵 Creating push stream at decoder format: %dHz/%dch", actualSampleRate, actualChannels)
            sampleRate = actualSampleRate
            channels = actualChannels
            initializePushStream(sampleRate: sampleRate, channels: channels)
            setReplayGain(currentReplayGain)  // apply gain stored while streamless
            _ = startPlayback()
        }
        // If sample rate doesn't match, we need to recreate push stream
        else if actualSampleRate != sampleRate || actualChannels != channels {
            os_log(.error, log: logger, "⚠️ Format mismatch! Decoder: %dHz/%dch, Stream: %dHz/%dch",
                   actualSampleRate, actualChannels, sampleRate, channels)

            // CRITICAL: If this is a gapless transition, defer the track start!
            // We can't recreate the stream now because it would destroy buffered audio
            // Instead, store the pending track and wait for buffer to empty
            if isNewTrack {
                os_log(.error, log: logger, "🎵 Gapless transition with format mismatch - DEFERRING track start")
                os_log(.error, log: logger, "📊 Current track will play to completion, then new track will start")
                os_log(.error, log: logger, "📊 Keeping decoder alive to preserve HTTP connection from position 0:00")

                // Store pending track info WITH live decoder
                // CRITICAL: Don't close decoder! Keep HTTP connection open so we get track from 0:00
                // Only while this start is still current: a stop that landed
                // during the open has already cleared the pending track, and
                // this one would play when the buffer next empties (bd 92bz.6).
                stateLock.lock()
                let stillCurrent = (generation == decodeGeneration)
                if stillCurrent {
                    pendingTrack = PendingTrackInfo(
                        url: url,
                        format: format,
                        decoderStream: decoderStream,  // Keep alive!
                        sampleRate: actualSampleRate,
                        channels: actualChannels
                    )
                }
                stateLock.unlock()
                guard stillCurrent else {
                    os_log(.info, log: logger, "⏭️ Deferred start superseded during stream creation — freeing")
                    if BASS_StreamFree(decoderStream) == 0 {
                        os_log(.error, log: logger, "❌ Freeing the superseded decoder stream failed: %d", BASS_ErrorGetCode())
                    }
                    decoderStream = 0
                    return
                }

                // DON'T close decoder - we need to keep the HTTP connection alive
                // If we close it, we lose the beginning of the track
                // Set to 0 so stopDecoding() doesn't try to free it
                decoderStream = 0

                // Return early - don't start decoder loop yet
                // Buffer end callback will start this track when current track finishes
                return
            }

            // Not gapless - safe to recreate stream immediately, here on
            // decodeQueue (initializePushStream's AVAudioSession sample-rate
            // call is blocking and must stay off main; startPlayback marshals
            // its own delegate callback to main).
            os_log(.error, log: logger, "⚠️ Format mismatch! Recreating push stream to match decoder")

            // Update our stored format
            sampleRate = actualSampleRate
            channels = actualChannels

            // Recreate push stream with correct format
            if pushStream != 0 {
                cancelPendingResume()  // Stream identity changes; invalidate any pending resume.
                BASS_StreamFree(pushStream)
            }

            initializePushStream(sampleRate: sampleRate, channels: channels)
            _ = startPlayback()
        }

        // ONE critical section: re-check the generation (a stopDecoding/new
        // start may have landed while BASS_StreamCreateURL was blocking),
        // mark position tracking (flushBuffer on the control plane resets
        // these same fields), and claim the loop slot.
        stateLock.lock()
        let stillCurrent = (generation == decodeGeneration)
        if stillCurrent, pushStream != 0 {
            if isNewTrack {
                // New track: Set flag to mark boundary when FIRST DECODED CHUNK is written
                // Like squeezelite: decode.new_stream = true when STRM arrives
                // Boundary gets marked when first frame is actually written to buffer
                // This ensures old decoder finishes pushing buffered audio before boundary
                pendingTrackBoundary = true
                os_log(.info, log: logger, "🎯 New track pending - boundary will be marked when first decoded chunk is written")

                // CRITICAL: Save old track start BEFORE new boundary is marked
                // Need this to continue reporting old track's position until boundary crossed
                previousTrackStartPosition = trackStartPosition
                os_log(.info, log: logger, "📊 Saved previous track start: %llu", previousTrackStartPosition)

                // CRITICAL: Do NOT reset totalBytesPushed! It must be cumulative like squeezelite's writep!
                // totalBytesPushed tracks the absolute write position in the push stream buffer
                // BASS sync callbacks use absolute positions, so totalBytesPushed must remain cumulative
                os_log(.info, log: logger, "📊 Continuing cumulative write tracking: totalBytesPushed=%llu", totalBytesPushed)
            } else {
                recentPCM.reset()  // flushed: what played before is gone
                // First track: Mark current playback position as track start
                let currentPlaybackPosition = BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))
                previousTrackStartPosition = 0  // No previous track
                trackStartPosition = currentPlaybackPosition
                os_log(.info, log: logger, "🎯 First track - marking start position: %llu", trackStartPosition)

                // For first track, totalBytesPushed should start at current playback position
                // This handles cases where push stream already has data
                totalBytesPushed = currentPlaybackPosition
                skippedSecondsThisTrack = 0  // Fresh (non-gapless) start — no carried skip credit
                os_log(.info, log: logger, "📊 Initializing cumulative write tracking: totalBytesPushed=%llu", totalBytesPushed)
            }
        }
        if stillCurrent {
            isDecoding = true
            manualStop = false  // This is a fresh start, not a manual stop
            decodeCompletedNaturally = false  // New data incoming — a drain now is a stall, not end-of-playback
            stmlBaselineBytes = totalBytesPushed  // STMl threshold measures from THIS track's start
            lastDecodeEndSeconds = nil
            statStreamConnected = true  // until the loop's first snapshot says otherwise
            abandonNetworkRequested = false
        } else {
            pendingTrackBoundary = false
        }
        stateLock.unlock()

        // If superseded, free the stream we just created — the newer start
        // is queued behind us on decodeQueue.
        guard stillCurrent else {
            os_log(.info, log: logger, "⏭️ Decode start superseded during stream creation — freeing")
            if decoderStream != 0 {
                BASS_StreamFree(decoderStream)
                decoderStream = 0
            }
            return
        }

        // Update stream info NOW (track is actually starting, not just buffering)
        updateStreamInfoFromDecoder(decoderStream)

        // Run the decoder loop inline (like squeezelite's decode_thread) —
        // decodeQueue serializes it against any queued starts.
        runDecoderLoop(generation: generation)
    }

    /// Stop current decoder stream
    func stopDecoding() {
        os_log(.info, log: logger, "⏹️ Stopping decoder (manual stop)")
        stateLock.lock()
        decodeGeneration += 1   // Supersede any queued start and running loop
        manualStop = true       // Mark as manual stop
        isDecoding = false
        decodeCompletedNaturally = false  // Manual stop — drain must not report end-of-playback
        statStreamConnected = false
        lastDecodeEndSeconds = nil
        abandonNetworkRequested = false
        // supersededOpenEndedAt stays: a skip is strm q then strm s, the start
        // for the s stops again first, and the open the q cancelled is back
        // (and noted) before that second stop. Its 5 s window ends it.
        stateLock.unlock()
        cancelSupersededOpen()

        // Clean up sync start monitoring
        if isWaitingForUnpause {
            os_log(.debug, log: logger, "🎯 Canceling synchronized start due to manual stop")
            stopSyncStartMonitoring()
            isWaitingForUnpause = false
            syncStartJiffies = nil
        }

        // Clear pending replay gain (no boundary will fire after manual stop)
        pendingReplayGain = nil

        // Clear any pending track (user manually stopped, so don't start deferred track)
        if let pending = pendingTrack {
            os_log(.info, log: logger, "🎵 Clearing pending track due to manual stop")
            // Free the pending decoder stream (HTTP connection)
            if pending.decoderStream != 0 {
                BASS_StreamFree(pending.decoderStream)
                os_log(.info, log: logger, "🧹 Freed pending decoder stream")
            }
            pendingTrack = nil
        }

        // Do NOT free decoderStream here: the decode loop owns its handle and
        // frees it on exit — it notices the generation bump within one
        // iteration (≤50ms). Freeing from here raced the loop's
        // BASS_ChannelGetData, and could free a NEWER stream created by a
        // start that was queued after this stop (bd LMS_StreamTest-433.2.2).
    }

    /// Flush push stream buffer (clear all buffered audio)
    /// Used when starting a new track to remove old audio
    /// Per BASS docs: "User streams... it is possible to reset a user stream
    /// (including its buffer contents) by setting its position to byte 0."
    func flushBuffer() {
        guard pushStream != 0 else { return }

        let buffered = BASS_ChannelGetData(pushStream, nil, DWORD(BASS_DATA_AVAILABLE))
        let currentPos = BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))
        os_log(.info, log: logger, "🧹 Flushing buffer: %d bytes buffered, position at %llu BEFORE flush", buffered, currentPos)

        // CRITICAL: DON'T stop stream - BASS auto-manages audio session/device changes
        // Stopping interferes with BASS's automatic route change handling
        // Just reset position and restart to clear buffer

        // Method 1: Set position to 0 to reset stream (per BASS docs)
        // This resets both buffer contents AND position counter.
        // The reset and the write-position math must be one critical section:
        // the decode loop's push+count runs under the same lock, so a chunk
        // either lands fully before the flush (and is cleared with the
        // buffer) or is dropped by the loop's generation check — never
        // half-counted across the reset (bd LMS_StreamTest-433.2.2).
        stateLock.lock()
        BASS_ChannelSetPosition(pushStream, 0, DWORD(BASS_POS_BYTE))
        // Boundary syncs are byte positions in the old stream's audio: after the
        // reset they'd fire at the same byte of the new one and count a track
        // that never started (seen 2026-10-19: index 0→1 ~29s into a new album).
        for sync in trackBoundarySyncs {
            BASS_ChannelRemoveSync(pushStream, sync)
        }
        trackBoundarySyncs.removeAll()

        // Sync mode: don't restart playback here — the sync timer (after 'u' arrives)
        // is responsible for the actual BASS_ChannelPlay. Calling it here would start
        // BASS playing ~300ms before the synchronized start fires, putting us ahead
        // of squeezelite peers in the sync group.
        //
        // CRITICAL: We must also explicitly PAUSE BASS. Coming from a previous track,
        // the channel is in BASS_ACTIVE_PLAYING state — SetPosition(0) clears the queue
        // contents but leaves the channel in PLAYING state, so as soon as the decoder
        // pushes new data BASS consumes it. Pausing here gives a guaranteed STOPPED-or-
        // PAUSED state until the sync timer's BASS_ChannelPlay() fires.
        if isWaitingForUnpause {
            BASS_ChannelPause(pushStream)
            trackStartPosition = 0
            previousTrackStartPosition = 0
            trackBoundaryPosition = nil
            totalBytesPushed = 0
            lastBufferDiagnosticBytes = 0
            statStreamBufferedBytes = 0
            statStreamBytesReceived = 0
            decodeCompletedNaturally = false
            skippedSecondsThisTrack = 0
            stmlBaselineBytes = 0
            stateLock.unlock()
            let stateAfter = BASS_ChannelIsActive(pushStream)
            os_log(.info, log: logger, "🧹 Buffer cleared + BASS paused (state=%d), playback deferred to sync timer", stateAfter)
            return
        }

        // Method 2: Restart to clear the buffer
        // BASS_ChannelPlay with restart=TRUE clears buffer contents
        // Trust BASS to handle device switching automatically
        // Re-assert silent-recovery mute across the restart — VOLDSP persists on
        // the handle, but every play site checks explicitly rather than relying
        // on that implicitly (bd 34l).
        if muteNextStream {
            applyMuting()
        }
        let result = BASS_ChannelPlay(pushStream, 1)  // 1 = restart (clears buffer)
        if result != 0 {
            trackStartPosition = 0  // Reset track start for position calculation
            previousTrackStartPosition = 0
            trackBoundaryPosition = nil  // Clear old gapless boundary from previous track
            totalBytesPushed = 0  // Reset write position
            lastBufferDiagnosticBytes = 0  // Reset buffer diagnostic counter
            statStreamBufferedBytes = 0
            statStreamBytesReceived = 0
            decodeCompletedNaturally = false
            skippedSecondsThisTrack = 0
            stmlBaselineBytes = 0
        }
        stateLock.unlock()

        if result != 0 {
            // Verify position was reset
            let newPos = BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))
            os_log(.info, log: logger, "📊 BASS position AFTER flush: %llu (should be 0)", newPos)
            os_log(.info, log: logger, "✅ Buffer flushed and restarted - BASS auto-handled device switching")
        } else {
            let error = BASS_ErrorGetCode()
            os_log(.error, log: logger, "❌ Failed to flush buffer: error %d", error)
        }
    }

    /// Loop-continuation check, taken once per iteration under stateLock.
    private func shouldContinueDecoding(generation: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isDecoding && generation == decodeGeneration
    }

    /// Whether `generation` is still the current decode. A loop's end or
    /// error is checked again with this on main, where a stop or a new start
    /// queued ahead of the delivery has already run: reporting then would
    /// send the old track's STMd or STMn for the new one (bd 92bz.6).
    /// When the last network open that was superseded while in flight came
    /// back (system uptime), until an open that is still current comes back.
    /// LMS serves a player's stream to whichever /stream connection asks, in
    /// the order the requests reach it (Slim/Web/HTTP.pm addStreamingResponse:
    /// the request names the player, not the song): a superseded request that
    /// reaches LMS after the next strm takes the start of the new song, and
    /// the open for that strm gets what is left. cancelSupersededOpen() closes
    /// the superseded connection at once, but a request already on the wire
    /// can still be answered first. Guarded by stateLock. bd 92bz.30
    private var supersededOpenEndedAt: TimeInterval?
    /// Bumped when the connection to LMS drops (forgetSupersededOpen): the
    /// mark belongs to one connection. Guarded by stateLock.
    private var supersededMarkEpoch = 0

    /// The connection to LMS dropped: an open after the reconnect is another
    /// session's, not the one a superseded open could have taken a stream from.
    /// Decoding goes on across a disconnect, so an open that began before it
    /// may come back after it: it neither leaves the mark nor reads it
    /// (supersededMarkEpoch).
    func forgetSupersededOpen() {
        stateLock.lock()
        supersededOpenEndedAt = nil
        supersededMarkEpoch += 1
        stateLock.unlock()
    }

    /// Cancel the network open a generation bump just superseded, so its
    /// socket closes now (squeezelite closes the stream socket on strm 'q',
    /// slimproto.c:287-294 → stream.c stream_disconnect) and the start queued
    /// behind it does not wait out the 15 s open timeout. Call right after
    /// bumping decodeGeneration, outside stateLock. The cancelled open comes
    /// back with BASS_ERROR_CANCEL and is dropped by its generation check
    /// like any superseded open. BASS_StreamCancel only signals; it does not
    /// wait. bd 92bz.30
    private func cancelSupersededOpen() {
        stateLock.lock()
        var token: UnsafeMutableRawPointer?
        if let open = openInFlight, open.generation != decodeGeneration { token = open.token }
        stateLock.unlock()
        guard let token = token else { return }
        if BASS_StreamCancel(token) != 0 {
            os_log(.default, log: logger, "✂️ Cancelled the superseded stream open")
        } else {
            // BASS_ERROR_HANDLE: no pending request has this token - the open
            // came back in the meantime, or BASS had not registered it yet.
            let error = BASS_ErrorGetCode()
            os_log(.default, log: logger, "✂️ Superseded stream open was not pending (BASS error %d)", error)
        }
    }

    /// An open for the current strm starting this long after a superseded one
    /// came back may have lost the song's start to it.
    static let supersededOpenWindow: TimeInterval = 5

    /// Whether a failed open of the current strm is the mark of a superseded
    /// request having taken the stream (bd 92bz.30), and not the song's fault:
    /// the answer had no decodable start (BASS_ERROR_FILEFORM: an empty body,
    /// or the song from somewhere in the middle), the open was not a gapless
    /// next song (a skip or seek flushes; LMS streams the next song only
    /// after our STMd), and it began right after a superseded open came back.
    static func openLostStreamToSupersededOpen(error: Int32, wasGaplessStart: Bool,
                                               openBegan: TimeInterval, supersededOpenEnded: TimeInterval?) -> Bool {
        guard error == BASS_ERROR_FILEFORM, !wasGaplessStart, let ended = supersededOpenEnded else { return false }
        let gap = openBegan - ended
        return gap >= 0 && gap <= supersededOpenWindow
    }

    private func isCurrentGeneration(_ generation: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == decodeGeneration
    }

    /// Arm the drain→STMu latch (called from the loop's natural-completion exits).
    private func markDecodeCompletedNaturally() {
        stateLock.lock()
        decodeCompletedNaturally = true
        statStreamConnected = false
        let bytesPerSecond = Double(sampleRate * channels * 4)
        lastDecodeEndSeconds = trackStartTimeOffset
            + Double(totalBytesPushed &- stmlBaselineBytes) / bytesPerSecond
        if decoderIsLocalFile, decoderStream != 0 {
            // A copy's position is track time: exact, whatever the stream's
            // start offset was (rig O22: the tracker had stopped 3.4s early).
            let end = BASS_ChannelGetPosition(decoderStream, DWORD(BASS_POS_BYTE))
            if end != QWORD.max {
                lastDecodeEndSeconds = BASS_ChannelBytes2Seconds(decoderStream, end)
            }
        }
        stateLock.unlock()
    }

    /// Consume the drain→STMu latch; returns whether it was armed.
    private func consumeDecodeCompletedNaturally() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let wasArmed = decodeCompletedNaturally
        decodeCompletedNaturally = false
        return wasArmed
    }

    /// manualStop read for the loop's exit paths (guarded by stateLock).
    private func wasManuallyStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return manualStop
    }

    /// Decoder loop - pulls PCM from decoder stream and pushes to push stream
    /// This matches squeezelite's decode_thread() architecture.
    /// Runs INLINE on decodeQueue (from performStartDecoding /
    /// startDeferredTrack), so the serial queue orders loops against queued
    /// starts. Exits within one iteration when its generation is superseded,
    /// and its exit cleanup is the only place the active decoder stream is
    /// freed (bd LMS_StreamTest-433.2.2).
    private func runDecoderLoop(generation: Int) {
            os_log(.info, log: self.logger, "🔄 Decoder loop started")

            // Snapshot for no-progress timeout: detect streams that never produce audio
            let loopStartTime = Date()
            let bytesAtLoopStart = self.totalBytesPushed

            // Buffer for decoded PCM (4KB chunks like squeezelite)
            let bufferSize = 4096
            var buffer = [Float](repeating: 0, count: bufferSize)

            while self.shouldContinueDecoding(generation: generation) && self.decoderStream != 0 {
                // Check if push stream has space (like squeezelite checks outputbuf space)
                guard self.pushStream != 0 else {
                    os_log(.error, log: self.logger, "⚠️ No push stream available")
                    break
                }

                // Check TOTAL buffer: playback buffer + push queue
                // Like squeezelite checking _buf_space(outputbuf) before each decode
                let rawPB = BASS_ChannelGetData(self.pushStream, nil, DWORD(BASS_DATA_AVAILABLE))
                let rawQ = BASS_StreamPutData(self.pushStream, nil, 0)
                // BASS returns -1 (DWORD.max) on error (e.g. stream ended) — treat as 0
                let throttlePB = (rawPB == DWORD.max) ? 0 : Int(rawPB)
                let throttleQ = (rawQ == DWORD.max) ? 0 : Int(rawQ)

                // Stash input-side STAT telemetry: only this loop may touch
                // decoderStream (ownership, bd 433.2.2), so the control plane
                // reads these snapshots instead. -1 (QWORD.max) = not available.
                let statDownloaded = BASS_StreamGetFilePosition(self.decoderStream, DWORD(BASS_FILEPOS_DOWNLOAD))
                let statReadPos = BASS_StreamGetFilePosition(self.decoderStream, DWORD(BASS_FILEPOS_CURRENT))
                let statConnected = BASS_StreamGetFilePosition(self.decoderStream, DWORD(BASS_FILEPOS_CONNECTED))
                if statDownloaded != UInt64.max {
                    self.stateLock.lock()
                    self.statStreamBytesReceived = statDownloaded
                    self.statStreamBufferedBytes = (statReadPos != UInt64.max && statDownloaded > statReadPos)
                        ? statDownloaded - statReadPos : 0
                    self.statStreamConnected = statConnected != 0 && statConnected != UInt64.max
                    self.stateLock.unlock()
                }

                // Throttle if total buffer is full (~10s of audio)
                if (throttlePB + throttleQ) > self.maxBufferSize {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }

                // Pull decoded PCM from decoder stream (like squeezelite's read_cb)
                let bytesRead = BASS_ChannelGetData(
                    self.decoderStream,
                    &buffer,
                    DWORD(bufferSize * 4)  // 4 bytes per float
                )

                // Check for error
                if bytesRead == DWORD.max {
                    let error = BASS_ErrorGetCode()

                    if error == DWORD(BASS_ERROR_ENDED) {
                        // BASS_ERROR_ENDED means decoder buffer is empty right now
                        // Check if HTTP is done - if so, we're truly finished
                        let connected = BASS_StreamGetFilePosition(self.decoderStream, DWORD(BASS_FILEPOS_CONNECTED))

                        if Self.decodeSourceFinished(connected: connected, abandoned: self.abandonRequested()) {
                            // HTTP done AND decoder buffer empty = track complete
                            let totalSeconds = Double(self.totalBytesPushed) / Double(self.sampleRate * self.channels * 4)
                            os_log(.info, log: self.logger, "✅ Decoder finished (ENDED + HTTP disconnected)")
                            os_log(.info, log: self.logger, "📊 Total decoded: %llu bytes (%.2f seconds of audio)", self.totalBytesPushed, totalSeconds)

                            if !self.wasManuallyStopped() {
                                os_log(.info, log: self.logger, "🎵 Track decode COMPLETE (natural end) - notifying delegate")
                                self.markDecodeCompletedNaturally()
                                DispatchQueue.main.async {
                                    guard self.isCurrentGeneration(generation) else { return }
                                    self.delegate?.audioStreamDecoderDidCompleteTrack(self)
                                }
                            } else {
                                os_log(.info, log: self.logger, "⏹️ Track decode stopped (manual skip)")
                            }
                            break
                        }

                        // HTTP still active - wait for more data to decode
                        // Rate limit logging to once per second to avoid log spam
                        let now = Date()
                        if now.timeIntervalSince(self.lastBufferEmptyLogTime) >= 1.0 {
                            os_log(.debug, log: self.logger, "⏳ Decoder buffer empty (HTTP still active), waiting...")
                            self.lastBufferEmptyLogTime = now
                        }

                        // No-progress timeout: if 10s with no new audio decoded, stream is undecodable
                        if self.totalBytesPushed == bytesAtLoopStart && now.timeIntervalSince(loopStartTime) > 10.0 {
                            os_log(.error, log: self.logger, "❌ Decoder timeout: 10s with no audio decoded - stream may be undecodable")
                            if !self.wasManuallyStopped() {
                                DispatchQueue.main.async {
                                    guard self.isCurrentGeneration(generation) else { return }
                                    self.delegate?.audioStreamDecoderDidEncounterError(self, error: -1)
                                }
                            }
                            break
                        }

                        Thread.sleep(forTimeInterval: 0.01)
                        continue
                    }

                    // Real error (not ENDED)
                    os_log(.error, log: self.logger, "❌ Decoder stream error: %d", error)

                    // On error, notify delegate
                    if !self.wasManuallyStopped() {
                        DispatchQueue.main.async {
                            guard self.isCurrentGeneration(generation) else { return }
                            self.delegate?.audioStreamDecoderDidEncounterError(self, error: Int(error))
                        }
                    }
                    break
                }

                if bytesRead == 0 {
                    // CRITICAL: Like squeezelite opus.c:224-229
                    // bytesRead == 0 means decoder has no frames left to decode
                    // Check if HTTP stream is also disconnected (truly finished)
                    let connected = BASS_StreamGetFilePosition(self.decoderStream, DWORD(BASS_FILEPOS_CONNECTED))

                    if Self.decodeSourceFinished(connected: connected, abandoned: self.abandonRequested()) {
                        // Like squeezelite: n == 0 && stream.state <= DISCONNECT → return DECODE_COMPLETE
                        let totalSeconds = Double(self.totalBytesPushed) / Double(self.sampleRate * self.channels * 4)
                        os_log(.info, log: self.logger, "✅ Decoder finished (no more frames + HTTP disconnected)")
                        os_log(.info, log: self.logger, "📊 Total decoded: %llu bytes (%.2f seconds of audio)", self.totalBytesPushed, totalSeconds)

                        if !self.wasManuallyStopped() {
                            os_log(.info, log: self.logger, "🎵 Track decode COMPLETE (natural end) - notifying delegate")
                            self.markDecodeCompletedNaturally()
                            DispatchQueue.main.async {
                                guard self.isCurrentGeneration(generation) else { return }
                                self.delegate?.audioStreamDecoderDidCompleteTrack(self)
                            }
                        } else {
                            os_log(.info, log: self.logger, "⏹️ Track decode stopped (manual skip)")
                        }
                        break
                    }

                    // No-progress timeout: if 10s with no new audio decoded, stream is undecodable
                    if self.totalBytesPushed == bytesAtLoopStart && Date().timeIntervalSince(loopStartTime) > 10.0 {
                        os_log(.error, log: self.logger, "❌ Decoder timeout: 10s with no audio decoded - stream may be undecodable")
                        if !self.wasManuallyStopped() {
                            DispatchQueue.main.async {
                                guard self.isCurrentGeneration(generation) else { return }
                                self.delegate?.audioStreamDecoderDidEncounterError(self, error: -1)
                            }
                        }
                        break
                    }

                    // Still connected - no data available yet, wait a bit (like squeezelite's usleep)
                    Thread.sleep(forTimeInterval: 0.001)
                    continue
                }

                // Push + write-position math is ONE critical section with the
                // control plane's flushBuffer/skipAhead: a chunk either lands
                // fully before a flush (and is cleared with the buffer) or is
                // dropped by the generation check — never half-counted
                // (bd LMS_StreamTest-433.2.2).
                self.stateLock.lock()

                guard self.isDecoding && generation == self.decodeGeneration else {
                    // Superseded after this chunk was decoded — drop it rather
                    // than pushing stale audio past a stop/flush.
                    self.stateLock.unlock()
                    break
                }

                // SQUEEZELITE-STYLE: Mark boundary when first chunk of new track is written
                // Like squeezelite: flac.c:176 - if (decode.new_stream) { output.track_start = outputbuf->writep; }
                // This ensures boundary is marked AFTER old decoder finishes pushing buffered audio
                if self.pendingTrackBoundary {
                    os_log(.info, log: self.logger, "🎯 First chunk of new track - marking boundary NOW at writep: %llu", self.totalBytesPushed)
                    self.markTrackBoundary()
                    self.pendingTrackBoundary = false

                    // Update trackStartPosition to the boundary we just marked
                    if let boundaryPos = self.trackBoundaryPosition {
                        self.trackStartPosition = boundaryPos
                        os_log(.info, log: self.logger, "🎯 Track start position updated to boundary: %llu (previous: %llu)", self.trackStartPosition, self.previousTrackStartPosition)
                    }
                }

                // Check if we should skip this data (drift correction)
                if self.skipAheadBytesRemaining > 0 {
                    // Discard this data - don't push to BASS
                    let bytesToDiscard = min(Int(bytesRead), self.skipAheadBytesRemaining)
                    self.skipAheadBytesRemaining -= bytesToDiscard

                    os_log(.debug, log: self.logger, "⏩ Discarding %d bytes (%.3f sec), %d bytes remaining to skip",
                           bytesToDiscard, Double(bytesToDiscard) / Double(self.sampleRate * self.channels * 4),
                           self.skipAheadBytesRemaining)

                    // Discarded bytes must NOT count into totalBytesPushed — it is
                    // the write position boundaries are marked against, and only
                    // bytes actually in the push stream belong there (bd 433.5.1).
                    // Track the skipped song content separately so position
                    // reporting stays continuous. The whole chunk is discarded
                    // (`continue` below), so bytesRead is the truthful amount.
                    self.skippedSecondsThisTrack += Double(bytesRead) / Double(self.sampleRate * self.channels * 4)

                    // Continue to next loop iteration - don't push this data
                    self.stateLock.unlock()
                    continue
                }

                // Push decoded PCM to push stream (like squeezelite's write_cb to outputbuf)
                let pcmData = Data(bytes: &buffer, count: Int(bytesRead))
                let pushed = pcmData.withUnsafeBytes { ptr in
                    BASS_StreamPutData(
                        self.pushStream,
                        UnsafeMutableRawPointer(mutating: ptr.baseAddress),
                        bytesRead
                    )
                }

                if pushed == DWORD.max {
                    self.stateLock.unlock()
                    let error = BASS_ErrorGetCode()
                    os_log(.error, log: self.logger, "❌ StreamPutData failed: %d", error)
                    break
                }

                // Count the chunk immediately — it IS in the push buffer now.
                // (The soft-throttle `continue` below used to skip this
                // increment, silently dropping throttled chunks from the
                // write-position math.)
                self.totalBytesPushed += UInt64(bytesRead)
                self.stateLock.unlock()
                self.recentPCM.append(buffer, count: Int(bytesRead) / 4,
                                      capacity: 2 * self.sampleRate * self.channels)

                // DIAGNOSTIC: Check what "queued" actually means
                // Per BASS docs: BASS_StreamPutData returns "amount of data currently queued"
                // Per BASS docs: BASS_ChannelGetData(BASS_DATA_AVAILABLE) returns "playback buffer level"
                let playbackBuffered = BASS_ChannelGetData(self.pushStream, nil, DWORD(BASS_DATA_AVAILABLE))
                let queuedAmount = Int(pushed)  // Return value from StreamPutData
                let totalBuffered = queuedAmount + Int(playbackBuffered)

                // Too spammy - uncomment only for debugging buffer levels
                // #if DEBUG
                // // Log buffer stats every ~2MB pushed (works with any chunk size)
                // let bytesSinceLastLog = self.totalBytesPushed - self.lastBufferDiagnosticBytes
                // if bytesSinceLastLog >= 2_000_000 {  // Every ~2MB
                //     os_log(.info, log: self.logger, "📊 BUFFER DIAGNOSTIC: playback=%d KB, queue=%d KB, total=%d KB (%.1f MB total)",
                //            playbackBuffered / 1024, queuedAmount / 1024, totalBuffered / 1024,
                //            Double(totalBuffered) / 1_048_576)
                //     self.lastBufferDiagnosticBytes = self.totalBytesPushed
                // }
                // #endif

                // SOFT THROTTLE: Slow down decoder when queue gets large
                // Hard limit (150 MB) is enforced by BASS_ATTRIB_PUSH_LIMIT
                // Soft limit (100 MB) triggers throttling to reduce CPU usage
                let softLimitBytes = 100_000_000  // 100 MB
                if queuedAmount > softLimitBytes {
                    // Queue is getting full - sleep to let playback consume buffer
                    // This prevents 100% CPU on long podcasts while maintaining smooth playback
                    // Log only every 50 throttles (~5 seconds) to avoid spam
                    self.throttleLogCounter += 1
                    if self.throttleLogCounter >= 50 {
                        os_log(.info, log: self.logger, "⏸️ Queue large (%.1f MB) - throttling decoder (logged every ~5s)", Double(queuedAmount) / 1_048_576)
                        self.throttleLogCounter = 0
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                    continue  // Skip to next loop iteration
                }

                // Reset throttle counter when not throttling
                self.throttleLogCounter = 0

                // Check if buffer ready for STMl signaling — measured against
                // THIS track's decode start, not the cumulative write position
                // (see stmlBaselineBytes).
                self.stateLock.lock()
                let pushedThisTrack = self.totalBytesPushed >= self.stmlBaselineBytes
                    ? self.totalBytesPushed - self.stmlBaselineBytes : 0
                self.stateLock.unlock()
                if !self.sentSTMl && pushedThisTrack >= UInt64(self.bufferReadyThreshold) {
                    os_log(.info, log: self.logger, "📊 Buffer threshold reached (%llu bytes this track >= %d), signaling STMl",
                           pushedThisTrack, self.bufferReadyThreshold)
                    self.sentSTMl = true

                    // Notify delegate on main thread (server expects STMl before synchronized start)
                    DispatchQueue.main.async {
                        self.delegate?.audioStreamDecoderBufferReady(self)
                    }
                }
            }

            os_log(.info, log: self.logger, "🛑 Decoder loop stopped")

            // Clean up decoder stream — safe unconditionally: any newer start
            // is queued behind this block on the serial decodeQueue, so the
            // handle here is still this loop's own.
            if self.decoderStream != 0 {
                BASS_StreamFree(self.decoderStream)
                self.decoderStream = 0
            }
    }

    // MARK: - Offline continuation (ride out network loss, phase 2)

    /// "file://" URLs are downloaded copies; returns the path.
    static func localFilePath(_ url: String) -> String? {
        guard url.hasPrefix("file://"), let parsed = URL(string: url) else { return nil }
        return parsed.path
    }

    /// The decode source has no more data coming: an internet stream whose
    /// connection closed, a local file (BASS reports CONNECTED only for
    /// internet streams: -1 otherwise), or a stalled stream given up for a
    /// downloaded copy.
    static func decodeSourceFinished(connected: UInt64, abandoned: Bool) -> Bool {
        connected == 0 || connected == UInt64.max || abandoned
    }

    private func abandonRequested() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return abandonNetworkRequested
    }

    /// Give up a network stream that has stopped delivering (dead spot with
    /// the connection still open): the loop ends it like a cut download as
    /// soon as it runs out of data.
    func abandonNetworkStream() {
        stateLock.lock()
        abandonNetworkRequested = true
        stateLock.unlock()
        os_log(.info, log: logger, "🛟 Giving up the stalled network stream")
    }

    /// Below this the match is not trusted (identical audio scores ~1.0,
    /// two lossy encodes of the same track well above 0.9). The caller passes
    /// a stricter floor for lossless-vs-lossless.
    static let minimumMatchConfidence: Float = 0.8

    /// Seconds of our last audio matched against the copy. Short enough to
    /// keep the coarse search cheap over a wide window, long enough that a
    /// repeated beat doesn't pass for the right place (rig O16: 0.5s matched
    /// a bar 29s away at 0.964).
    static let matchReferenceSeconds: Double = 1.0

    struct ContinuationResult {
        /// Track seconds in the file where playback continues.
        let fileSeconds: Double
        /// fileSeconds minus the estimate, in ms (how far the estimate was off).
        let correctionMs: Double
        /// Normalized correlation at the match (1 = identical audio).
        let confidence: Float
        /// The match was trusted; otherwise the estimate was used.
        let aligned: Bool
    }

    /// Why a continuation didn't happen. Only `format` is for good: the
    /// other two can succeed with another estimate or a later attempt.
    enum ContinuationFailure: Error {
        case format            // the copy's rate/channels differ from the push stream
        case noMatch(Float)    // our last audio wasn't found in the window (best score)
        case transient         // decoder busy, superseded, file open error
    }

    /// Continue the track the stream was cut off in from a downloaded copy.
    /// The stream's position in the track isn't known exactly (LMS never says
    /// where a stream starts), so `estimatedSeconds` is refined by finding the
    /// last audio we played in `searchSeconds` of the file around it, and
    /// playback continues at the very next sample. Call after the decode loop
    /// ended. The file must have the push stream's rate and channels. The
    /// decoder's own position stays stream-relative (LMS adds the stream's
    /// start offset to our STAT elapsed itself, StreamingController.pm
    /// playingSongElapsed; rig O16/O17: correcting it here doubled a seek);
    /// the coordinator seeds the time tracker from the match instead.
    func continueFromLocalFile(path: String, estimatedSeconds: Double, searchSeconds: Double = 8,
                               minimumConfidence: Float = minimumMatchConfidence,
                               completion: @escaping (Result<ContinuationResult, ContinuationFailure>) -> Void) {
        // The generation now, on the caller's thread: a start queued after this
        // call (a skip, a new strm) supersedes the continuation.
        stateLock.lock()
        let generation = decodeGeneration
        stateLock.unlock()
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stopped = self.manualStop || generation != self.decodeGeneration
            self.stateLock.unlock()
            let fail = { (why: String, failure: ContinuationFailure) in
                os_log(.error, log: self.logger, "🛟 Can't continue from the downloaded copy: %{public}s", why)
                DispatchQueue.main.async { completion(.failure(failure)) }
            }
            guard !stopped, self.pushStream != 0, self.decoderStream == 0 else {
                return fail("decoder busy or stopped", .transient)
            }

            let file = BASS_StreamCreateFile(DWORD(BASS_FILE_NAME), path, 0, 0, DWORD(BASS_STREAM_DECODE | BASS_SAMPLE_FLOAT))
            guard file != 0 else { return fail("open error \(BASS_ErrorGetCode())", .transient) }
            var info = BASS_CHANNELINFO()
            BASS_ChannelGetInfo(file, &info)
            guard Int(info.freq) == self.sampleRate, Int(info.chans) == self.channels else {
                BASS_StreamFree(file)
                return fail("format \(info.freq)Hz/\(info.chans)ch, playing \(self.sampleRate)Hz/\(self.channels)ch", .format)
            }

            // Decode a window around the estimate and find our last audio in it.
            // The window is capped by memory (float PCM): 60s at 48 kHz stereo is 23 MB.
            let rate = self.sampleRate, chans = self.channels
            let span = min(searchSeconds, 60.0 * 48000.0 / Double(rate))
            let windowStart = max(0, estimatedSeconds - span / 2)
            BASS_ChannelSetPosition(file, BASS_ChannelSeconds2Bytes(file, windowStart), DWORD(BASS_POS_BYTE))
            let windowFrames = Int(span * Double(rate))
            var window = [Float](repeating: 0, count: windowFrames * chans)
            var filled = 0
            let windowSamples = window.count
            while filled < windowSamples {
                let got = window.withUnsafeMutableBufferPointer { buf in
                    BASS_ChannelGetData(file, buf.baseAddress! + filled, DWORD((windowSamples - filled) * 4))
                }
                if got == DWORD.max || got == 0 { break }
                filled += Int(got) / 4
            }
            window.removeSubrange(filled..<windowSamples)
            let reference = self.recentPCM.last(frames: Int(Self.matchReferenceSeconds * Double(rate)), channels: chans)

            // Coarse search at ~11 kHz whatever the rate (keeps 96/192k affordable).
            let decimation = max(4, rate / 11025)
            let match = PCMAligner.find(reference: reference, in: window, channels: chans, decimation: decimation)
            guard let match = match, match.confidence >= minimumConfidence else {
                // Continuing at a guess would skip or repeat audibly: let the coordinator recover instead.
                BASS_StreamFree(file)
                return fail(String(format: "no reliable match (%.3f, need %.2f, %.0fs window)",
                                   match?.confidence ?? 0, minimumConfidence, span), .noMatch(match?.confidence ?? 0))
            }
            var joinFrame = match.frame + reference.count / chans
            let seconds = windowStart + Double(joinFrame) / Double(rate)
            let result = ContinuationResult(fileSeconds: seconds, correctionMs: (seconds - estimatedSeconds) * 1000,
                                            confidence: match.confidence, aligned: true)
            joinFrame = min(max(0, joinFrame), window.count / chans)

            // Claim the loop slot for the file, then push the rest of the window.
            self.stateLock.lock()
            guard generation == self.decodeGeneration, !self.manualStop else {
                self.stateLock.unlock()
                BASS_StreamFree(file)
                return fail("superseded", .transient)
            }
            self.decoderStream = file
            self.decoderIsLocalFile = true
            self.isDecoding = true
            self.decodeCompletedNaturally = false
            self.lastDecodeEndSeconds = nil
            self.abandonNetworkRequested = false
            self.statStreamConnected = false
            let tail = Array(window[(joinFrame * chans)...])
            if !tail.isEmpty {
                let pushed = tail.withUnsafeBytes { ptr in
                    BASS_StreamPutData(self.pushStream, UnsafeMutableRawPointer(mutating: ptr.baseAddress), DWORD(tail.count * 4))
                }
                if pushed != DWORD.max { self.totalBytesPushed += UInt64(tail.count * 4) }
            }
            self.stateLock.unlock()
            self.recentPCM.append(tail, count: tail.count, capacity: 2 * rate * chans)

            os_log(.info, log: self.logger, "🛟 Continuing from the downloaded copy at %.3fs (estimate %.3fs, %+.0f ms, match %.3f, %.0fs window)",
                   result.fileSeconds, estimatedSeconds, result.correctionMs, result.confidence, span)
            DispatchQueue.main.async { completion(.success(result)) }
            self.updateStreamInfoFromDecoder(file)
            self.runDecoderLoop(generation: generation)
        }
    }

    // MARK: - Stream Info Update

    /// currentStreamInfo is @Published (SwiftUI-observed) — assignments must
    /// happen on main. This path is reached from decodeQueue during track
    /// start (performStartDecoding), so marshal when off-main.
    private func setCurrentStreamInfoOnMain(_ info: AudioPlayer.StreamInfo?) {
        if Thread.isMainThread {
            audioPlayer?.currentStreamInfo = info
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.audioPlayer?.currentStreamInfo = info
            }
        }
    }

    /// Update stream info from decoder stream (shows actual format: FLAC, MP3, etc.)
    private func updateStreamInfoFromDecoder(_ stream: HSTREAM) {
        guard stream != 0 else {
            setCurrentStreamInfoOnMain(nil)
            return
        }

        // Get channel info from BASS decoder stream
        var info = BASS_CHANNELINFO()
        guard BASS_ChannelGetInfo(stream, &info) != 0 else {
            os_log(.error, log: logger, "❌ Failed to get decoder stream info: %d", BASS_ErrorGetCode())
            return
        }

        // Map ctype to human-readable format name
        let formatName = formatNameFromCType(info.ctype)

        // Extract bit depth from origres (LOWORD contains bits)
        let bitDepth = Int(info.origres & 0xFFFF)

        // bitrate comes from LMS metadata, not BASS — see StreamInfo.bitrateText.
        let streamInfo = AudioPlayer.StreamInfo(
            format: formatName,
            sampleRate: Int(info.freq),
            channels: Int(info.chans),
            bitDepth: bitDepth > 0 ? bitDepth : 16,  // Default to 16-bit if not specified
            bitrateText: audioPlayer?.carryOverBitrateText,
            isSavedCopy: decoderIsLocalFile
        )

        setCurrentStreamInfoOnMain(streamInfo)
        os_log(.info, log: logger, "📊 Stream info: %{public}s", streamInfo.displayString)
    }

    private func formatNameFromCType(_ ctype: DWORD) -> String {
        // BASS codec type constants
        let BASS_CTYPE_STREAM_MP3: DWORD = 0x10005
        let BASS_CTYPE_STREAM_VORBIS: DWORD = 0x10002  // OGG Vorbis
        let BASS_CTYPE_STREAM_OPUS: DWORD = 0x11200    // From bassopus.h
        let BASS_CTYPE_STREAM_FLAC: DWORD = 0x10900    // From bassflac.h
        let BASS_CTYPE_STREAM_DSD: DWORD = 0x11700     // From bassdsd.h
        let BASS_CTYPE_STREAM_FLAC_OGG: DWORD = 0x10901  // FLAC in OGG container
        let BASS_CTYPE_STREAM_WAV: DWORD = 0x40000     // WAV format flag
        let BASS_CTYPE_STREAM_WAV_PCM: DWORD = 0x10001
        let BASS_CTYPE_STREAM_WAV_FLOAT: DWORD = 0x10003
        let BASS_CTYPE_STREAM_AIFF: DWORD = 0x10004
        let BASS_CTYPE_STREAM_CA: DWORD = 0x10007      // CoreAudio (AAC on iOS)

        // Check for WAV format flag first (0x40000 bit set)
        if (ctype & BASS_CTYPE_STREAM_WAV) != 0 {
            // Extract codec from LOWORD
            let codec = ctype & 0xFFFF
            switch codec {
            case 0x0001:  // WAVE_FORMAT_PCM
                return "WAV PCM"
            case 0x0003:  // WAVE_FORMAT_IEEE_FLOAT
                return "WAV Float"
            default:
                return "WAV (codec \(String(format: "0x%X", codec)))"
            }
        }

        switch ctype {
        case BASS_CTYPE_STREAM_DSD:
            return "DSD"
        case BASS_CTYPE_STREAM_MP3:
            return "MP3"
        case BASS_CTYPE_STREAM_VORBIS:
            return "OGG Vorbis"
        case BASS_CTYPE_STREAM_OPUS:
            return "Opus"
        case BASS_CTYPE_STREAM_FLAC:
            return "FLAC"
        case BASS_CTYPE_STREAM_FLAC_OGG:
            return "FLAC (OGG)"
        case BASS_CTYPE_STREAM_WAV_PCM:
            return "WAV PCM"
        case BASS_CTYPE_STREAM_WAV_FLOAT:
            return "WAV Float"
        case BASS_CTYPE_STREAM_AIFF:
            return "AIFF"
        case BASS_CTYPE_STREAM_CA:
            return "AAC"
        default:
            return "Unknown (\(String(format: "0x%X", ctype)))"
        }
    }

    /// Stop and cleanup push stream
    func cleanup() {
        os_log(.info, log: logger, "🧹 Cleaning up push stream")

        // Clear stream info when cleaning up
        audioPlayer?.currentStreamInfo = nil

        // Clean up sync start monitoring
        if isWaitingForUnpause {
            os_log(.debug, log: logger, "🎯 Cleaning up synchronized start timer")
            stopSyncStartMonitoring()
            isWaitingForUnpause = false
            syncStartJiffies = nil
        }

        // Stop decoding (bumps the generation and clears isDecoding under lock)
        stopDecoding()

        // Cancel any pending sync-correction resume before freeing.
        // Generation counter inside cancelPendingResume defends against BASS handle
        // reuse if the freed DWORD is allocated to a new stream.
        cancelPendingResume()

        // Free stream (automatically removes all syncs/DSP/FX per BASS documentation)
        if pushStream != 0 {
            if BASS_StreamFree(pushStream) == 0 {
                // The handle is dropped either way: nothing is left to resume.
                os_log(.error, log: logger, "❌ BASS_StreamFree failed for the push stream: %d", BASS_ErrorGetCode())
            }
            pushStream = 0
        }

        // Clear our local sync arrays (syncs already removed by BASS_StreamFree)
        trackBoundarySyncs.removeAll()
        stallSync = 0  // Reset STALL sync handle (already freed by BASS_StreamFree)
        // No boundary is pending in a stream that is gone: left set, the
        // next stream counts as "decoding ahead" until a boundary that
        // never comes, and its decode end is held.
        stateLock.lock()
        trackBoundaryPosition = nil
        pendingTrackBoundary = false
        stateLock.unlock()

        os_log(.info, log: logger, "✅ Cleanup complete")
    }

    /// Mirrors AudioManager's media services suspension (bd 27ye). Guarded
    /// by stateLock: set on main, read on decodeQueue.
    private var outputSuspended = false

    func setOutputSuspended(_ suspended: Bool) {
        stateLock.lock()
        outputSuspended = suspended
        stateLock.unlock()
    }

    /// Whether a BASS_StreamCreateURL failure is the track's fault (→ STMn).
    /// BASS_ERROR_INIT means our output isn't initialized (bd 27ye).
    static func openFailureIsTrackError(_ code: Int32) -> Bool {
        code != BASS_ERROR_INIT
    }

    /// Run `work` on main once everything already queued on decodeQueue has
    /// finished. After cleanup() the running decode loop exits within one
    /// iteration and frees its own decoder stream; waiting for it keeps that
    /// free from landing after BASS_Free + BASS_Init, where the handle value
    /// could belong to a new stream (bd 27ye).
    func afterQueuedDecodeWork(_ work: @escaping () -> Void) {
        decodeQueue.async {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// For tests: returns once everything already queued on decodeQueue has
    /// finished, without letting main run (what a decode sent to main then
    /// stays queued there).
    func waitForQueuedDecodeWork() {
        decodeQueue.sync {}
    }

    /// Mark current buffer position as track boundary for gapless transition
    private func markTrackBoundary() {
        // SQUEEZELITE-STYLE: Use totalBytesPushed as the boundary position.
        // This is our "writep" — the exact byte offset where Track B begins in the push stream.
        // BASS_SYNC_POS fires when BASS_ChannelGetPosition (our "readp") reaches this value.
        // Previous approach predicted boundary = playbackPos + playbackBuffer + queue,
        // which sampled 3 non-atomic BASS APIs and drifted ~42s with large queues.
        trackBoundaryPosition = totalBytesPushed

        let playbackPos = BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))
        let playbackBuffered = BASS_ChannelGetData(pushStream, nil, DWORD(BASS_DATA_AVAILABLE))
        let queuedAmount = Int(BASS_StreamPutData(pushStream, nil, 0))
        let totalBuffered = queuedAmount + Int(playbackBuffered)

        let bytesPerSec = sampleRate * channels * 4
        let boundarySeconds = Double(trackBoundaryPosition!) / Double(bytesPerSec)
        let playbackSeconds = Double(playbackPos) / Double(bytesPerSec)
        let oldPredicted = UInt64(playbackPos + UInt64(totalBuffered))

        os_log(.error, log: logger, "[BOUNDARY] 🎯 BOUNDARY = totalBytesPushed: %llu (%.2fs)", trackBoundaryPosition!, boundarySeconds)
        os_log(.error, log: logger, "[BOUNDARY] 📊 playbackPos: %llu (%.2fs), old predicted would be: %llu (delta: %lld bytes)",
               playbackPos, playbackSeconds, oldPredicted, Int64(oldPredicted) - Int64(trackBoundaryPosition!))
        os_log(.error, log: logger, "[BOUNDARY] 📊 buffer: pb=%dKB, queue=%dKB, total=%dKB (%.1fMB)",
               playbackBuffered / 1024, queuedAmount / 1024, totalBuffered / 1024, Double(totalBuffered) / 1_048_576)

        let bytesUntilBoundary = Int64(trackBoundaryPosition!) - Int64(playbackPos)
        let secondsUntilBoundary = Double(bytesUntilBoundary) / Double(bytesPerSec)
        os_log(.error, log: logger, "[BOUNDARY] 📊 ETA: %.2fs (%lld bytes ahead of playback)", secondsUntilBoundary, bytesUntilBoundary)

        // Set sync callback for this boundary
        // CRITICAL: Use BASS_SYNC_POS without MIXTIME so callback fires when audio is HEARD, not when mixed!
        // MIXTIME would fire ~0.5s early (when audio reaches mix buffer, ahead of playback)
        let sync = BASS_ChannelSetSync(
            pushStream,
            DWORD(BASS_SYNC_POS),  // Fire at playback time, not mixtime
            trackBoundaryPosition!,
            bassTrackBoundaryCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        if sync != 0 {
            trackBoundarySyncs.append(sync)
            os_log(.error, log: logger, "[BOUNDARY-DRIFT] ✅ BASS sync callback registered for boundary position: %llu", trackBoundaryPosition!)
        } else {
            let error = BASS_ErrorGetCode()
            os_log(.error, log: logger, "[BOUNDARY-DRIFT] ❌ Failed to set boundary sync! BASS error: %d", error)
        }
    }

    // MARK: - Buffer Monitoring

    /// Monitor buffer level and request more data if needed
    @discardableResult
    func monitorBufferLevel() -> Int {
        guard pushStream != 0 else { return 0 }

        let buffered = Int(BASS_ChannelGetData(pushStream, nil, DWORD(BASS_DATA_AVAILABLE)))

        // Calculate threshold (2 seconds of audio)
        let threshold = sampleRate * channels * 4 * 2  // 4 bytes per float, 2 seconds

        if buffered < threshold {
            os_log(.debug, log: logger, "⚠️ Buffer low: %d bytes (threshold: %d)", buffered, threshold)
            delegate?.audioStreamDecoderNeedsMoreData(self)
        }

        return buffered
    }

    // MARK: - Track Boundary Handling

    /// Handle track boundary reached event (called from global callback)
    /// `channel` and `sync`: the stream and the boundary sync the callback
    /// fired for. Queued on main, it can run after that stream was freed
    /// (pushStream 0) or replaced: then it is not this stream's boundary,
    /// and acting on it would read a dead handle, remove the new stream's
    /// syncs and report a track start that did not happen.
    func handleTrackBoundary(channel: DWORD, sync: HSYNC) {
        guard pushStream != 0, channel == pushStream, trackBoundarySyncs.contains(sync) else {
            os_log(.info, log: logger, "[BOUNDARY] Boundary callback for a push stream that was freed or replaced - ignored")
            return
        }
        // Get current playback position to verify timing
        var playbackPos = BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))
        if playbackPos == QWORD.max {
            // -1: no position (only used for the log lines below).
            os_log(.error, log: logger, "[BOUNDARY] ❌ BASS_ChannelGetPosition failed: %d", BASS_ErrorGetCode())
            playbackPos = 0
        }
        let playbackSeconds = Double(playbackPos) / Double(sampleRate * channels * 4)

        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 🎯🎯🎯 TRACK BOUNDARY REACHED - playback entered new track audio")
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 Playback position: %llu bytes (%.2f seconds)", playbackPos, playbackSeconds)

        if let boundaryPos = trackBoundaryPosition {
            let boundarySeconds = Double(boundaryPos) / Double(sampleRate * channels * 4)
            os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 Expected boundary: %llu bytes (%.2f seconds)", boundaryPos, boundarySeconds)

            // Log the difference (should be very close)
            let diff = Int64(playbackPos) - Int64(boundaryPos)
            let diffSeconds = Double(diff) / Double(sampleRate * channels * 4)
            os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 Timing accuracy: %lld bytes difference (%.3f seconds)", diff, diffSeconds)
        }

        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 Write position (totalBytesPushed): %llu bytes", totalBytesPushed)
        let writeReadGap = Int64(totalBytesPushed) - Int64(playbackPos)
        let writeReadGapSeconds = Double(writeReadGap) / Double(sampleRate * channels * 4)
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 Write-Read gap: %lld bytes (%.3f seconds ahead of playback)", writeReadGap, writeReadGapSeconds)

        // CRITICAL BUFFER ANALYSIS: Check buffer when STMs is about to be sent
        let playbackBuffered = BASS_ChannelGetData(pushStream, nil, DWORD(BASS_DATA_AVAILABLE))
        let queuedAmount = Int(BASS_StreamPutData(pushStream, nil, 0))  // Get current queue size without adding data
        let totalBuffered = queuedAmount + Int(playbackBuffered)
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📊 BUFFER AT STMs SEND: playback=%d KB, queue=%d KB, total=%d KB",
               playbackBuffered / 1024, queuedAmount / 1024, totalBuffered / 1024)

        // CRITICAL: Remove all OLD boundary syncs that have now fired
        // Only keep syncs for future boundaries (prevents stale callbacks)
        // Note: BASS_ChannelRemoveSync is safe to call even if sync already auto-removed
        let syncCount = trackBoundarySyncs.count
        for sync in trackBoundarySyncs {
            BASS_ChannelRemoveSync(pushStream, sync)
        }
        trackBoundarySyncs.removeAll()
        os_log(.info, log: logger, "[BOUNDARY-DRIFT] 🧹 Cleared %d old boundary sync(s)", syncCount)

        // trackStartPosition is already set to boundary position in startDecodingFromURL()
        // Don't update it here - it's already correct!
        // The boundary position IS the track start position

        // Apply pending ReplayGain now that playback has reached the new track
        // Like squeezelite's output.c:161: current_replay_gain = next_replay_gain
        if let pending = pendingReplayGain {
            os_log(.info, log: logger, "🎚️ ReplayGain boundary swap: %.4f → %.4f", currentReplayGain, pending)
            setReplayGain(pending)
            pendingReplayGain = nil
        }

        // Notify delegate of track transition - THIS SENDS STMs!
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] 📡 ABOUT TO SEND STMs - notifying delegate now...")
        delegate?.audioStreamDecoderDidReachTrackBoundary(self)
        os_log(.error, log: logger, "[BOUNDARY-DRIFT] ✅ STMs SENT - new track should start playing now")

        // Clear boundary marker - now getCurrentPosition() will calculate
        // normally (under stateLock — the decode loop marks the NEXT track's
        // boundary under the same lock). Skipped-content credit belongs to the
        // track that just finished — the new track's data is complete.
        stateLock.lock()
        trackBoundaryPosition = nil
        skippedSecondsThisTrack = 0
        stateLock.unlock()

        os_log(.error, log: logger, "[BOUNDARY-DRIFT] ✅ Boundary handling complete")
    }

    /// Handle buffer end event (all audio has been played)
    /// This is where we start deferred tracks when format mismatch occurred
    /// `channel` and `sync`: the stream and the stall sync the callback fired
    /// for; a stall of a stream that was freed or replaced since is not this one's.
    func handleBufferEnd(channel: DWORD, sync: HSYNC) {
        guard pushStream != 0, channel == pushStream, sync == stallSync else {
            os_log(.info, log: logger, "📊 Stall callback for a push stream that was freed or replaced - ignored")
            return
        }
        os_log(.info, log: logger, "🎵 Buffer end reached - checking for pending track")

        guard let pending = pendingTrack else {
            // Natural drain with nothing queued. If the last track's decode
            // completed naturally, this is squeezelite's output-underrun moment
            // (output empty + decode stopped + stream disconnected) — report it
            // so the server can end playback (STMu). Without this, at true
            // end-of-playlist the server stays in "play" forever and its
            // displayed time sawtooths between extrapolation and stale STAT
            // anchors. bd LMS_StreamTest-nzj
            if consumeDecodeCompletedNaturally() {
                os_log(.info, log: logger, "🏁 Output drained after natural decode completion - playback finished")
                delegate?.audioStreamDecoderDidDrainAfterTrackComplete(self)
            } else {
                os_log(.info, log: logger, "📊 No pending track - buffer ran dry mid-track")
                delegate?.audioStreamDecoderDidUnderrunMidTrack(self)
            }
            return
        }

        // A STALL with a deferred track queued is only "current track finished"
        // when the current track's decode actually completed. STALL also fires
        // on a mid-track network underrun — starting the deferred track then
        // would truncate the rest of the current track. Keep it queued; BASS
        // resumes automatically when the decoder pushes more data, and the
        // real end-of-track drain re-enters here with the latch armed.
        // bd LMS_StreamTest-433.5.2
        guard consumeDecodeCompletedNaturally() else {
            os_log(.error, log: logger, "⏳ Buffer stalled mid-track (network underrun?) with deferred track queued - waiting, NOT starting it early")
            delegate?.audioStreamDecoderDidUnderrunMidTrack(self)
            return
        }

        os_log(.info, log: logger, "🎵 Starting deferred track due to format mismatch")
        os_log(.info, log: logger, "📊 Deferred track: %{public}s (format: %{public}s)",
               pending.url.maskingURLCredentials, pending.format)

        // Clear pending track first
        pendingTrack = nil

        // Flush buffer and recreate stream with new format
        // Then start the deferred track
        startDeferredTrack(pending)
    }

    /// Start a track that was deferred due to format mismatch
    /// Uses existing decoder to preserve HTTP connection and get track from 0:00
    private func startDeferredTrack(_ track: PendingTrackInfo) {
        os_log(.error, log: logger, "[APP-RECOVERY] 🎵 STARTING DEFERRED TRACK (format mismatch recovery)")
        os_log(.error, log: logger, "[APP-RECOVERY] 📊 Using existing decoder: %{public}s", track.url.maskingURLCredentials)
        os_log(.error, log: logger, "[APP-RECOVERY] 📊 Mute state BEFORE stream recreation: muteNextStream=%{public}s", muteNextStream ? "TRUE" : "FALSE")

        // CRITICAL FIX: Clear sync wait state - deferred tracks are NOT synchronized starts
        // If we had a previous sync command, those flags are stale and will block playback
        if isWaitingForUnpause {
            os_log(.info, log: logger, "[APP-RECOVERY] 🔄 Clearing stale sync wait state for deferred track")
            isWaitingForUnpause = false
            syncStartJiffies = nil
            stopSyncStartMonitoring()
        }

        // CRITICAL FIX: Prevent STMl from being sent for deferred track starts
        // Deferred tracks send STMs immediately (not buffering for sync), so STMl would be invalid
        // Server expects: BUFFERING → STMl → wait → strm 'u' → PLAYING
        // Deferred track: start immediately → STMs → PLAYING (skip buffering phase)
        sentSTMl = true  // Pretend we already sent it to prevent buffer callback from firing

        // Update our format to match the new track
        sampleRate = track.sampleRate
        channels = track.channels
        currentFormat = track.format

        // Recreate push stream with new format
        // The buffer is now empty, so this is safe
        if pushStream != 0 {
            os_log(.error, log: logger, "[APP-RECOVERY] 🧹 Freeing old push stream before recreation")
            cancelPendingResume()  // Stream identity changes; invalidate any pending resume.
            BASS_StreamFree(pushStream)
            pushStream = 0
        }

        os_log(.error, log: logger, "[APP-RECOVERY] 🔄 Initializing new push stream: %dHz, %dch", sampleRate, channels)
        initializePushStream(sampleRate: sampleRate, channels: channels)

        // Promote pending ReplayGain — fresh stream, no old audio to protect
        if let pending = pendingReplayGain {
            os_log(.info, log: logger, "🎚️ ReplayGain deferred→active for format-mismatch track: %.4f", pending)
            setReplayGain(pending)
            pendingReplayGain = nil
        }

        os_log(.error, log: logger, "[APP-RECOVERY] ▶️ Calling startPlayback() - should apply muting if muteNextStream=TRUE")
        startPlayback()

        // Mark as first track (new stream, starting fresh) and claim a fresh
        // generation for the deferred track's loop
        stateLock.lock()
        decodeGeneration += 1
        let generation = decodeGeneration
        trackStartPosition = 0
        previousTrackStartPosition = 0
        totalBytesPushed = 0
        lastBufferDiagnosticBytes = 0
        isDecoding = true
        manualStop = false
        decodeCompletedNaturally = false  // New data incoming — a drain now is a stall, not end-of-playback
        skippedSecondsThisTrack = 0
        stmlBaselineBytes = 0  // totalBytesPushed was just reset above
        stateLock.unlock()
        cancelSupersededOpen()

        // Use the EXISTING decoder (already connected, at position 0:00!)
        // This preserves the HTTP connection so we get the track from the
        // beginning. Handle assignment + decode loop run on decodeQueue,
        // which owns the decoder stream (bd LMS_StreamTest-433.2.2).
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.decoderStream = track.decoderStream
            self.runDecoderLoop(generation: generation)
        }

        // Update stream info NOW (deferred track is actually starting)
        updateStreamInfoFromDecoder(track.decoderStream)

        // Notify delegate that deferred track started (for STMs)
        os_log(.error, log: logger, "[APP-RECOVERY] 📡 Notifying delegate of deferred track start")
        delegate?.audioStreamDecoderDidStartDeferredTrack(self)
    }

    // MARK: - Position Tracking

    /// Get current playback position within current track
    /// Returns PLAYBACK position (not decode position) - what's actually been played
    /// This matches squeezelite reporting frames_played (not frames_decoded)
    /// Position is relative to trackStartPosition (like squeezelite's output.track_start)
    func getCurrentPosition() -> TimeInterval {
        guard pushStream != 0 else { return 0 }

        // CRITICAL: Validate stream state before querying position
        // During route changes (CarPlay, AirPods, etc), stream may be in PAUSED_DEVICE or invalid state
        // Calling BASS_ChannelGetPosition() on corrupted streams returns garbage data
        // This garbage crashes iOS media UI (MPNowPlayingInfoCenter)
        let state = BASS_ChannelIsActive(pushStream)
        guard state == DWORD(BASS_ACTIVE_PLAYING) || state == DWORD(BASS_ACTIVE_PAUSED) else {
            os_log(.error, log: logger, "⚠️ Stream in invalid state (%d) - not querying position", state)
            return 0  // Safe fallback - don't query corrupted stream
        }

        // Get PLAYBACK position from BASS (not decode position!)
        // BASS_POS_BYTE gives playback position (what's actually played)
        // BASS_POS_DECODE would give decode position (ahead due to buffering)
        let playbackBytes = BASS_ChannelGetPosition(pushStream, DWORD(BASS_POS_BYTE))

        // Snapshot the boundary fields under stateLock — the decode loop
        // updates them mid-gapless under the same lock; a torn read here
        // would feed garbage to MPNowPlayingInfoCenter.
        stateLock.lock()
        let boundary = trackBoundaryPosition
        let trackStart = trackStartPosition
        let previousStart = previousTrackStartPosition
        let skippedSeconds = skippedSecondsThisTrack
        // The next track is queued but its boundary isn't marked yet: the
        // playing track's offset still applies (trackStartTimeOffset is the new one).
        let startOffset = pendingTrackBoundary ? previousTrackStartTimeOffset : trackStartTimeOffset
        let previousOffset = previousTrackStartTimeOffset
        stateLock.unlock()

        // CRITICAL: For gapless, keep reporting OLD track's position until boundary crossed
        // When new track is queued, trackStartPosition is updated to the boundary position
        // But we shouldn't report "new track at 0 seconds" until playback actually reaches that boundary!
        // Instead, continue reporting position from the PREVIOUS track's start position
        if let boundaryPos = boundary, playbackBytes < boundaryPos {
            // Still playing old track - calculate position from PREVIOUS track start
            // previousTrackStartPosition is saved before trackStartPosition gets updated to boundary

            // Protect against underflow
            guard playbackBytes >= previousStart else {
                os_log(.error, log: logger, "⚠️ Before boundary: playback (%llu) < previous start (%llu) - returning 0", playbackBytes, previousStart)
                return 0
            }

            let trackBytes = playbackBytes - previousStart
            let bytesPerSecond = sampleRate * channels * 4
            let seconds = Double(trackBytes) / Double(bytesPerSecond)
            let trackPosition = seconds + previousOffset + skippedSeconds

            // Log "before boundary" position, but throttle to every 4 seconds to prevent duplicate spam
            let now = Date()
            if now.timeIntervalSince(lastBeforeBoundaryLogTime) >= 4.0 {
                os_log(.info, log: logger, "⏳ Before boundary (at %llu, boundary at %llu) - reporting old track position: %.2f (offset: %.2f)",
                       playbackBytes, boundaryPos, trackPosition, trackStartTimeOffset)
                lastBeforeBoundaryLogTime = now
            }

            return max(0, trackPosition)
        }

        // After boundary: Calculate position within NEW track (like squeezelite: position - track_start)
        // CRITICAL: Protect against underflow if playback position < trackStart
        // This can happen after buffer flush or on edge cases
        guard playbackBytes >= trackStart else {
            os_log(.error, log: logger, "⚠️ Playback position (%llu) < track start (%llu) - returning 0", playbackBytes, trackStart)
            return 0
        }

        let trackBytes = playbackBytes - trackStart

        // Convert bytes to seconds
        // Float samples = 4 bytes per sample
        let bytesPerSecond = sampleRate * channels * 4  // 4 bytes per float sample
        let seconds = Double(trackBytes) / Double(bytesPerSecond)

        let trackPosition = seconds + startOffset + skippedSeconds
        return max(0, trackPosition)  // Ensure non-negative
    }

    /// Check if stream is currently playing
    func isPlaying() -> Bool {
        guard pushStream != 0 else { return false }
        return BASS_ChannelIsActive(pushStream) == DWORD(BASS_ACTIVE_PLAYING)
    }

    /// Player-state string for the push stream, mirroring the values
    /// AudioPlayer.getPlayerState() returns so AudioManager can report a
    /// single vocabulary regardless of which pipeline is active.
    func getPlayerState() -> String {
        guard pushStream != 0 else { return "No Stream" }
        switch BASS_ChannelIsActive(pushStream) {
        case DWORD(BASS_ACTIVE_STOPPED): return "Stopped"
        case DWORD(BASS_ACTIVE_PLAYING): return "Playing"
        case DWORD(BASS_ACTIVE_PAUSED): return "Paused"
        case DWORD(BASS_ACTIVE_STALLED): return "Buffering"
        default: return "Unknown"
        }
    }

    /// A push stream exists, in whatever state.
    var hasStream: Bool { pushStream != 0 }

    /// Check if we have a valid push stream (playing OR paused)
    func hasValidStream() -> Bool {
        guard pushStream != 0 else { return false }
        let state = BASS_ChannelIsActive(pushStream)
        // PLAYING / PAUSED: actively in use.
        // STALLED: playing, out of data (a slow link). Left out, a server pause
        //   during a stall went to the idle URL player and the push stream played
        //   on as data trickled in, so LMS's rebuffer never filled (bd tes3).
        // STOPPED + waiting for sync: fresh stream created via 's' command, queued for
        //   synchronized start by the upcoming 'u'. Without this case, the 'u' command's
        //   hasActiveStream check sees "STOPPED" and incorrectly routes to playlist-jump
        //   recovery instead of letting the sync timer fire.
        return state == DWORD(BASS_ACTIVE_PLAYING)
            || state == DWORD(BASS_ACTIVE_PAUSED)
            || state == DWORD(BASS_ACTIVE_STALLED)
            || (state == DWORD(BASS_ACTIVE_STOPPED) && isWaitingForUnpause)
    }

    deinit {
        cleanup()
        #if DEBUG
        os_log(.info, log: logger, "AudioStreamDecoder deinitialized")
        #endif
    }
}

// MARK: - Supporting Types

/// Delegate for AudioStreamDecoder events
protocol AudioStreamDecoderDelegate: AnyObject {
    /// Called when buffer level is low and more data is needed
    func audioStreamDecoderNeedsMoreData(_ decoder: AudioStreamDecoder)

    /// Called when playback reaches a track boundary
    func audioStreamDecoderDidReachTrackBoundary(_ decoder: AudioStreamDecoder)

    /// Called when decoder completes a track naturally (like squeezelite's DECODE_COMPLETE → STMd)
    /// This means the track finished decoding naturally (not manual skip)
    func audioStreamDecoderDidCompleteTrack(_ decoder: AudioStreamDecoder)

    /// Called when the output buffer drains AFTER a natural decode completion
    /// with no new track queued — squeezelite's output-underrun condition
    /// (output empty + decode stopped + stream disconnected → STMu). At true
    /// end-of-playlist this is the only signal that playback actually finished;
    /// without it the server stays in "play" forever. bd LMS_StreamTest-nzj
    func audioStreamDecoderDidDrainAfterTrackComplete(_ decoder: AudioStreamDecoder)

    /// Called when the output buffer drains while the track is still being
    /// decoded: data is not arriving fast enough. squeezelite's STMo moment
    /// (output empty, stream still STREAMING_HTTP); the coordinator decides
    /// whether this stall is the server's stream to report. bd LMS_StreamTest-tes3
    func audioStreamDecoderDidUnderrunMidTrack(_ decoder: AudioStreamDecoder)

    /// Called when decoder encounters an error
    func audioStreamDecoderDidEncounterError(_ decoder: AudioStreamDecoder, error: Int)

    /// Called when BASS_StreamCreateURL fails, before any of the track reached
    /// the push stream. wasGaplessStart: the previous track's tail is still in
    /// the buffer and must keep playing (GH #102, bd LMS_StreamTest-eiwd).
    /// lostStreamToSupersededOpen: the song is not at fault, a superseded
    /// request took its stream (openLostStreamToSupersededOpen, bd 92bz.30).
    func audioStreamDecoderDidFailToOpenStream(_ decoder: AudioStreamDecoder, error: Int, wasGaplessStart: Bool,
                                               lostStreamToSupersededOpen: Bool)

    /// Called when a deferred track (from format mismatch) starts playing
    /// This allows coordinator to send STMs notification to server
    func audioStreamDecoderDidStartDeferredTrack(_ decoder: AudioStreamDecoder)

    /// Called when buffer reaches ready threshold (PHASE 7.7)
    /// This allows coordinator to send STMl notification to server for sync readiness
    func audioStreamDecoderBufferReady(_ decoder: AudioStreamDecoder)

    /// Called immediately after a push stream is created or recreated.
    /// Used by SyncController to clear drift residual and reset rate offset to nominal —
    /// any prior offset is meaningless on a fresh stream.
    func audioStreamDecoderDidRecreatePushStream(_ decoder: AudioStreamDecoder)

    /// Called immediately after a successful BASS_ChannelPlay on the push stream.
    /// Mirrors squeezelite's `output.track_started` — the precise moment audio
    /// production transitions from 0 to >0. The coordinator uses this to send
    /// STMs at the right moment (and only if BASS actually plays — guards
    /// against the false-STMs case if BASS_ChannelPlay fails).
    func audioStreamDecoderDidStartPlayback(_ decoder: AudioStreamDecoder)
}

/// Track metadata for boundary updates
struct TrackMetadata {
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
}
