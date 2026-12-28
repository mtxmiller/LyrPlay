// File: SlimProtoCommandHandler.swift
// SlimProto strm/audg/setd command processing; audio playback runs on BASS
import Foundation
import Combine
import os.log

protocol SlimProtoCommandHandlerDelegate: AnyObject {
    func didStartStream(url: String, format: String, startTime: Double, replayGain: Float)
    func didStartDirectStream(url: String, format: String, startTime: Double, replayGain: Float, autostart: UInt8) // For gapless push streams. autostart from SlimProto strm packet ('0'/'1' for direct, '0' = wait for u).
    func didPauseStream()
    func didResumeStream()
    func didStopStream()
    func didFlushStream()
    func didReceiveStatusRequest()
}

/// Where a synchronized unpause hands its start deadline (the coordinator).
protocol SlimProtoSyncStartTarget: AnyObject {
    /// `deadline` is on the `systemUptime` clock, in seconds.
    func startAtJiffies(_ deadline: TimeInterval)
}

extension SlimProtoCoordinator: SlimProtoSyncStartTarget {}

extension SlimProtoCommandHandlerDelegate {
    /// strm 'f' is a stop to a delegate that does not tell them apart.
    func didFlushStream() { didStopStream() }
}

/// The volume LMS gave as the listener's, and what its audg frames did since.
struct ListenerVolume {
    let source: String
    let gain: Float
    private var last: Float
    /// Only the steps of a fade-out came: the volume first, then ever lower ones.
    private var fadeOut = true
    private var paused = false

    init(source: String, volume: Double) {
        self.source = source
        gain = Self.gain(volume: volume)
        last = gain
    }

    mutating func received(_ volume: Float) {
        // Gains are sent in 1/65536; the fade computes its first step anew.
        func isGain(_ v: Float) -> Bool { abs(v - gain) <= gain * 0.005 + 1 / 65536 }
        fadeOut = fadeOut && !paused && (volume < last || (isGain(volume) && isGain(last)))
        last = volume
    }

    mutating func serverPaused() { paused = last == 0 }

    /// What an offline Play is heard at. A frame other than LMS's fade before a
    /// pause may be a newer volume: the lower one, then.
    var offlineGain: Float { fadeOut && paused ? gain : min(gain, last) }

    /// LMS's volume (0-100, negative when muted) as the gain in its audg frame:
    /// Slim/Player/SqueezePlay.pm getVolumeParameters, Squeezebox2.pm getVolume and dBToFixed.
    static func gain(volume: Double) -> Float {
        guard volume > 0 else { return 0 }
        let dB = volume > 25 ? 37.0 / 75 * (min(volume, 100) - 100) : 1.48 * volume - 74
        let gain = pow(10, dB / 20)
        return Float(dB >= -30 ? floor(gain * 256 + 0.5) / 256 : floor(gain * 65536 + 0.5) / 65536)
    }
}

class SlimProtoCommandHandler: ObservableObject {
    
    // MARK: - Dependencies
    private let settings = SettingsManager.shared
    private let logger = OSLog(subsystem: "com.lmsstream", category: "SlimProtoCommands")
    
    // MARK: - State
    private(set) var isStreamActive = false
    var isPausedByLockScreen = false
    private var lastKnownPosition: Double = 0.0
    private var isManualSkipInProgress = false
    private var skipProtectionTimer: Timer?
    private var waitingForNextTrack = false  // True after STMd sent, waiting for server's response
    
    // MARK: - Delegation
    weak var delegate: SlimProtoCommandHandlerDelegate?
    weak var slimProtoClient: SlimProtoClient?
    
    // MARK: - Initialization
    init() {
        os_log(.info, log: logger, "SlimProtoCommandHandler initialized with FLAC support")
    }
    
    // MARK: - Command Processing
    func processCommand(_ command: SlimProtoCommand) {
        switch command.type {
        case "strm":
            processServerCommand(command.type, payload: command.payload)
        case "setd":
            // Handle SETD commands for player name
            processSetdCommand(command.payload)
            // In processCommand method - updated versions:
        case "audg":
            processVolumeCommand(command.payload)
            slimProtoClient?.sendStatus("STMt")  // ← Keep as-is (no timestamp needed)

        case "aude":
            slimProtoClient?.sendStatus("STMt")  // ← Keep as-is

        case "vers":
            slimProtoClient?.sendStatus("STMt")  // ← Keep as-is

        case "vfdc":
            if isPausedByLockScreen {
                slimProtoClient?.sendStatus("STMp")  // ← Keep as-is
            } else {
                slimProtoClient?.sendStatus("STMt")  // ← Keep as-is
            }

        case "grfe", "grfb":
            slimProtoClient?.sendStatus("STMt")  // ← Keep as-is

        default:
            slimProtoClient?.sendStatus("STMt")  // ← Keep as-is
        }
    }
    
    // MARK: - SETD Command Processing
    private func processSetdCommand(_ payload: Data) {
        guard payload.count >= 1 else {
            os_log(.error, log: logger, "SETD command payload too short")
            return
        }
        
        let setdId = payload[0]
        os_log(.info, log: logger, "📛 SETD command received - ID: %d, payload length: %d", setdId, payload.count)
        
        // Handle player name query and change (ID 0 = player name)
        if setdId == 0 {
            if payload.count == 1 {
                // Server is querying our player name - send it back
                os_log(.info, log: logger, "📛 Server requesting player name - sending: '%{public}s'", settings.effectivePlayerName)
                sendSetdPlayerName(settings.effectivePlayerName)
            } else if payload.count > 1 {
                // Server is setting our player name
                let nameData = payload.subdata(in: 1..<payload.count)
                if let newName = String(data: nameData, encoding: .utf8) {
                    let trimmedName = SettingsManager.cleanPlayerName(newName)
                    os_log(.info, log: logger, "📛 Server setting player name to: '%{public}s'", trimmedName)
                    
                    // Update our settings with the server-provided name
                    // (command processing runs on main — no hop needed)
                    settings.playerName = trimmedName
                    settings.saveSettings()


                    // Confirm the change back to server
                    sendSetdPlayerName(trimmedName)
                } else {
                    os_log(.error, log: logger, "📛 Failed to decode SETD player name")
                }
            }
        } else {
            os_log(.info, log: logger, "📛 SETD command with unsupported ID: %d", setdId)
        }
    }
    
    // MARK: - Send SETD Player Name Response
    private func sendSetdPlayerName(_ playerName: String) {
        guard let slimProtoClient = slimProtoClient else {
            os_log(.error, log: logger, "Cannot send SETD - no client reference")
            return
        }
        
        // Create SETD response packet
        var setdData = Data()
        
        // SETD ID (1 byte) - 0 = player name
        setdData.append(0)
        
        // Player name as UTF-8 string
        if let nameData = playerName.data(using: .utf8) {
            setdData.append(nameData)
        }
        
        // Create the full message
        let command = "SETD".data(using: .ascii)!
        let length = UInt32(setdData.count).bigEndian
        let lengthData = withUnsafeBytes(of: length) { Data($0) }
        
        var fullMessage = Data()
        fullMessage.append(command)      // 4 bytes: "SETD"
        fullMessage.append(lengthData)   // 4 bytes: length
        fullMessage.append(setdData)     // payload: ID + name
        
        // Send via the client's socket
        slimProtoClient.sendRawMessage(fullMessage)
        
        os_log(.info, log: logger, "✅ SETD player name sent: '%{public}s' (%d bytes)", playerName, setdData.count)
    }
    
    // MARK: - Stream Format Validation
    /// Map a strm 's' format byte to a display name; nil = unsupported format.
    static func formatName(forStrmFormatByte format: UInt8) -> String? {
        switch format {
        case UInt8(ascii: "a"): return "AAC"
        case UInt8(ascii: "l"): return "ALAC"  // LMS: alc → 'l' (Squeezebox.pm); squeezelite the same
        case UInt8(ascii: "m"): return "MP3"
        case UInt8(ascii: "f"): return "FLAC"
        case UInt8(ascii: "p"): return "PCM"
        case UInt8(ascii: "w"): return "WAV"
        case UInt8(ascii: "o"): return "OGG"
        case UInt8(ascii: "u"): return "Opus"
        case UInt8(ascii: "d"): return "DSD"
        default: return nil
        }
    }

    /// Whether a strm frame must be rejected with STMn for its format byte.
    /// Only 's' (start) carries a real format — every other command has a
    /// filler byte there and must never be answered with a decode error.
    static func rejectsFormat(streamCommand: UInt8, format: UInt8) -> Bool {
        streamCommand == UInt8(ascii: "s") && formatName(forStrmFormatByte: format) == nil
    }

    // MARK: - Stream Command Processing
    private func processServerCommand(_ command: String, payload: Data) {
        guard command == "strm" else { return }

        if payload.count >= 24 {
            let streamCommand = payload[0]
            let autostart = payload[1]
            let format = payload[2]

            // Too spammy - uncomment only for debugging STRM commands
            // os_log(.debug, log: logger, "🔍 STRM autostart byte: %d (0x%02X) - '0'=%d '3'=%d",
            //        autostart, autostart, Character("0").asciiValue!, Character("3").asciiValue!)

            // Extract replay_gain from bytes 14-17 (u32_t in 16.16 fixed point format)
            // Pack format: 'aaaaaaaCCCaCCCNnN' where the first N (4 bytes) is replay_gain at offset 14
            let replayGainBytes = payload.subdata(in: 14..<18)
            let replayGainFixed = replayGainBytes.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }

            // Convert 16.16 fixed point to float
            // LMS uses 8.8 fixed point for -30dB to 0dB range for better precision
            // Upper 16 bits = integer part, lower 16 bits = fractional part
            let replayGainFloat = Float(replayGainFixed) / 65536.0

            let commandChar = String(UnicodeScalar(streamCommand) ?? "?")

            if streamCommand != UInt8(ascii: "t") {  // 't' = status request
                os_log(.info, log: logger, "🎵 Server strm - command: '%{public}s' (%d), format: %d (0x%02x), replayGain: %.4f",
                       commandChar, streamCommand, format, format, replayGainFloat)
            }
            
            // Format is only meaningful on 's' (start) — LMS packs a filler
            // byte ('m') into every non-'s' frame, and squeezelite only parses
            // format in its 's' handler. Rejecting a status poll ('t') or
            // pause/unpause with STMn makes LMS treat the track as failed.
            let formatName = Self.formatName(forStrmFormatByte: format) ?? "Unknown"

            if Self.rejectsFormat(streamCommand: streamCommand, format: format) {
                os_log(.error, log: logger, "❓ Unknown format: %d (0x%02x)", format, format)
                slimProtoClient?.sendStatus("STMn")
                return
            }

            if payload.count > 24 {
                let httpData = payload.subdata(in: 24..<payload.count)
                if let httpRequest = String(data: httpData, encoding: .utf8) {
                    os_log(.info, log: logger, "HTTP request for %{public}s: %{public}s", formatName, Self.strmRequestSummary(httpRequest))
                    
                    if let extractedURL = extractURLFromHTTPRequest(httpRequest) {
                        // Inject credentials into URL for password-protected LMS servers
                        let url = SettingsManager.shared.injectCredentialsIntoURL(extractedURL)

                        // Log URL with masked credentials for security
                        let maskedURL = url.maskingURLCredentials
                        os_log(.info, log: logger, "✅ Accepting %{public}s stream: %{public}s", formatName, maskedURL)

                        // Check if this is a direct stream (autostart < '2') or HTTP stream (autostart >= '2')
                        // Per squeezelite: 0='direct wait', 1='direct play', 2/3='HTTP'
                        let isDirectStream = (autostart < Character("2").asciiValue!)

                        switch streamCommand {
                        case UInt8(ascii: "s"): // start
                            handleStartCommand(url: url, format: formatName, startTime: 0.0, replayGain: replayGainFloat, autostart: autostart)
                        case UInt8(ascii: "p"): // pause (check for timed pause)
                            // For strm 'p', replay_gain field may contain interval for timed pause (play silence)
                            let interval = replayGainFixed  // Interval in milliseconds
                            handlePauseCommand(interval: interval)
                        case UInt8(ascii: "u"): // unpause (with timing for sync)
                            // For strm 'u' commands, replay_gain field contains jiffies timestamp (not actual gain)
                            // Extract jiffies from bytes 14-17 (same as replay_gain field)
                            let jiffiesTimestamp = replayGainFixed  // Already extracted above
                            handleUnpauseCommand(jiffies: jiffiesTimestamp)
                        case UInt8(ascii: "a"): // skip ahead (sync drift correction)
                            // For strm 'a', replay_gain field contains interval to skip ahead (consume buffer)
                            let interval = replayGainFixed  // Interval in milliseconds
                            handleSkipAheadCommand(interval: interval)
                        case UInt8(ascii: "q"): // stop
                            handleStopCommand()
                        case UInt8(ascii: "t"): // status request
                            handleStatusRequest(payload)
                        case UInt8(ascii: "f"): // flush
                            handleFlushCommand()
                        default:
                            slimProtoClient?.sendStatus("STMt")
                        }
                    } else {
                        slimProtoClient?.sendStatus("STMn")
                    }
                } else {
                    slimProtoClient?.sendStatus("STMn")
                }
            } else {
                // Handle commands without HTTP data
                if streamCommand != UInt8(ascii: "t") {
                    // Only log for unexpected commands without HTTP data
                    os_log(.error, log: logger, "⚠️ Stream command '%{public}s' has no HTTP data - handling as control command", commandChar)
                }
                
                switch streamCommand {
                case UInt8(ascii: "s"): // start - but no URL!
                    os_log(.error, log: logger, "🚨 Server sent START command but no HTTP data!")
                    slimProtoClient?.sendStatus("STMn")
                case UInt8(ascii: "p"): // pause (check for timed pause)
                    let interval = replayGainFixed
                    handlePauseCommand(interval: interval)
                case UInt8(ascii: "u"): // unpause (with timing for sync)
                    // For strm 'u' commands, replay_gain field contains jiffies timestamp
                    let jiffiesTimestamp = replayGainFixed  // Already extracted above
                    handleUnpauseCommand(jiffies: jiffiesTimestamp)
                case UInt8(ascii: "a"): // skip ahead (sync drift correction)
                    let interval = replayGainFixed
                    handleSkipAheadCommand(interval: interval)
                case UInt8(ascii: "q"): // stop
                    handleStopCommand()
                case UInt8(ascii: "t"): // status request
                    handleStatusRequest(payload)
                case UInt8(ascii: "f"): // flush
                    handleFlushCommand()
                default:
                    os_log(.error, log: logger, "❓ Unknown stream command: '%{public}s' (%d)", commandChar, streamCommand)
                    slimProtoClient?.sendStatus("STMt")
                }
            }
        } else {
            slimProtoClient?.sendStatus("STMn")
        }
    }
    
    // MARK: - Individual Command Handlers (existing code...)
    private func handleStartCommand(url: String, format: String, startTime: Double, replayGain: Float, autostart: UInt8) {
        // Autostart values (per squeezelite): 0/1=direct stream, 2/3=HTTP stream
        let streamMode = (autostart < Character("2").asciiValue!) ? "DIRECT" : "HTTP"
        os_log(.info, log: logger, "▶️ Starting %{public}s stream (%{public}s mode, autostart=%d) from %.2f with replayGain %.4f",
               format, streamMode, autostart, startTime, replayGain)

        // CRITICAL DEBUG: Log if server is sending unexpected start times
        if startTime > 0.1 && startTime < lastKnownPosition - 5.0 {
            os_log(.error, log: logger, "🚨 SERVER ANOMALY: Start time %.2f is much less than last known %.2f",
                   startTime, lastKnownPosition)
        }

        // Send STMf (flush) first, like squeezelite
        slimProtoClient?.sendStatus("STMf")

        // Update state
        lastKnownPosition = startTime
        isPausedByLockScreen = false
        isStreamActive = true
        waitingForNextTrack = false  // Server responded with new track - playlist NOT ended

        // Route to appropriate playback mode based on autostart
        // Per squeezelite: 0/1=direct stream (gapless), 2/3=HTTP stream (traditional)
        let isDirectStream = (autostart < Character("2").asciiValue!)

        // Route streams based on autostart mode - all formats use same logic
        if isDirectStream {
            // Direct stream - use push stream for gapless (autostart 0 or 1)
            delegate?.didStartDirectStream(url: url, format: format, startTime: startTime, replayGain: replayGain, autostart: autostart)
        } else {
            // HTTP URL stream - use traditional pull stream (autostart 2 or 3)
            delegate?.didStartStream(url: url, format: format, startTime: startTime, replayGain: replayGain)
        }
    }

    func handleStreamConnected() {
        os_log(.info, log: logger, "🔗 Stream connected - track transition complete")
        waitingForNextTrack = false  // Reset flag - stream successfully created
        slimProtoClient?.sendStatus("STMc")
    }

    func handleStreamFailed() {
        os_log(.error, log: logger, "❌ Stream creation failed - notifying server")
        slimProtoClient?.sendStatus("STMn")
        waitingForNextTrack = false  // Reset flag - stream failed
    }

    func isInTrackTransition() -> Bool {
        return waitingForNextTrack
    }

    // Pause command with timed pause support for sync drift correction
    private func handlePauseCommand(interval: UInt32 = 0) {
        if interval == 0 {
            // Regular pause (no interval)
            os_log(.info, log: logger, "⏸️ Server pause command (last known position: %.2f)", lastKnownPosition)

            // Don't track position - server knows where we are
            // DON'T automatically set isPausedByLockScreen - only SlimProtoCoordinator should set this
            // for actual lock screen pauses

            // CRITICAL FIX: Only update playing state, NOT position when pausing
            // The pause command doesn't include accurate position data
            // Note: SimpleTimeTracker in coordinator handles time tracking

            delegate?.didPauseStream()
            // The coordinator sends the STMp.
        } else {
            // Timed pause - play silence for interval milliseconds (sync drift correction)
            let intervalSeconds = TimeInterval(interval) / 1000.0
            os_log(.info, log: logger, "⏸️🔇 Timed pause - play silence for %.3f seconds (drift correction)", intervalSeconds)

            // Forward to coordinator which routes to AudioManager → AudioPlayer
            if let coordinator = delegate as? SlimProtoCoordinator {
                coordinator.playSilence(duration: intervalSeconds)
            } else {
                os_log(.error, log: logger, "❌ Cannot access coordinator for timed pause - falling back to regular pause")
                delegate?.didPauseStream()
            }
        }
    }

    // Skip ahead command for sync drift correction
    private func handleSkipAheadCommand(interval: UInt32) {
        let intervalSeconds = TimeInterval(interval) / 1000.0
        os_log(.info, log: logger, "⏩ Skip ahead - consume buffer for %.3f seconds (drift correction)", intervalSeconds)

        // Forward to coordinator which routes to AudioManager → AudioPlayer
        if let coordinator = delegate as? SlimProtoCoordinator {
            coordinator.skipAhead(duration: intervalSeconds)
        } else {
            os_log(.error, log: logger, "❌ Cannot access coordinator for skip ahead")
        }

        // Send acknowledgment
        slimProtoClient?.sendStatus("STMt")
    }
    
    func getCurrentAudioTime() -> Double {
        // Access audio manager through the coordinator delegate
        if let coordinator = delegate as? SlimProtoCoordinator {
            return coordinator.getCurrentAudioTime()
        }
        return lastKnownPosition
    }

    /// Real STAT buffer/byte telemetry (bd LMS_StreamTest-433.4.3).
    func getStatTelemetry() -> SlimProtoStatTelemetry {
        if let coordinator = delegate as? SlimProtoCoordinator {
            return coordinator.getStatTelemetry()
        }
        return SlimProtoStatTelemetry()
    }

    // Unpause command with synchronized start timing
    /// The clock parameters are for tests.
    func handleUnpauseCommand(jiffies: UInt32 = 0, uptimeSeconds: TimeInterval? = nil,
                              baseUptime: TimeInterval = SlimProtoClient.jiffiesBaseUptime) {
        os_log(.info, log: logger, "▶️ Server unpause command (jiffies: %u)", jiffies)

        // The user paused on the phone and LMS has not confirmed it: this 'u'
        // is LMS finishing a buffer it was filling when the pause reached it
        // (dropped: StreamingController Pause × BUFFERING is a no-op). Stay
        // paused; the coordinator sends the pause again (bd LMS_StreamTest-jbbf).
        if let coordinator = delegate as? SlimProtoCoordinator, coordinator.holdUnpauseForPendingUserPause() {
            return
        }

        // LMS restarted a player it forgot; that stream was not opened (bd c5ta).
        if let coordinator = delegate as? SlimProtoCoordinator, coordinator.keepsPausedPlace { return }

        // CRITICAL FIX: Check if we have an active stream before unpausing
        // If no stream (e.g., after disconnect/reconnect), use playlist jump to recover position
        if let coordinator = delegate as? SlimProtoCoordinator {
            if !coordinator.hasActiveStream() {
                os_log(.info, log: logger, "🔄 No active stream after reconnect - using playlist jump for position recovery")

                // CRITICAL: Don't send STMd (that means "next track please")
                // Instead, use playlist jump which tells server to jump to current track at saved position
                // This will trigger strm 's' with correct HTTP URL for current track
                coordinator.performPlaylistRecovery()

                // Don't call didResumeStream() - wait for fresh stream from playlist jump
                isPausedByLockScreen = false
                return
            }
        }

        // Handle synchronized unpause with jiffies timestamp
        if jiffies == 0 {
            // Immediate unpause - no synchronization needed
            os_log(.info, log: logger, "▶️ Immediate unpause (jiffies=0) - starting playback now")
            isPausedByLockScreen = false
            delegate?.didResumeStream()
        } else {
            // Synchronized unpause - start at specific jiffies time
            // Convert wrapping 32-bit jiffies (milliseconds) to a deadline on the
            // unwrapped systemUptime clock (seconds) that the start timers compare with
            let now = uptimeSeconds ?? ProcessInfo.processInfo.systemUptime
            let startAtJiffies = SlimProtoClient.appSyncStartDeadline(
                targetJiffies: jiffies, uptimeSeconds: now, baseUptime: baseUptime)

            // Never log the deadline itself: it is raw system uptime.
            os_log(.info, log: logger, "🎯 Synchronized unpause - start at jiffies %u, in %.0f ms",
                   jiffies, (startAtJiffies - now) * 1000)

            // Call AudioPlayer.startAt() for synchronized multi-room playback
            if let coordinator = delegate as? SlimProtoSyncStartTarget {
                // Forward to coordinator which routes to AudioManager → AudioPlayer
                coordinator.startAtJiffies(startAtJiffies)

                isPausedByLockScreen = false
            } else {
                // Fallback if coordinator not available
                os_log(.error, log: logger, "❌ Cannot access coordinator for synchronized start - falling back to immediate resume")
                isPausedByLockScreen = false
                delegate?.didResumeStream()
            }
        }

        // Send STMr (resume acknowledgment) to server
        slimProtoClient?.sendStatus("STMr")
    }
    
    private func handleStopCommand() {
        os_log(.debug, log: logger, "⏹️ Server stop command")
        isPausedByLockScreen = false
        isStreamActive = false
        lastKnownPosition = 0.0
        
        delegate?.didStopStream()
        slimProtoClient?.sendStatus("STMf")
    }
    
    private func handleFlushCommand() {
        os_log(.info, log: logger, "🗑️ Server flush command")
        isPausedByLockScreen = false
        isStreamActive = false
        lastKnownPosition = 0.0
        
        delegate?.didFlushStream()
        slimProtoClient?.sendStatus("STMf")
    }
    
    /// Server timestamp to echo back in STAT for strm 't' — it lives in the
    /// replay_gain field, bytes 14..<18 of the 'aaaaaaaCCCaCCCNnN' strm layout
    /// (squeezelite slimproto.c: sendSTAT("STMt", strm->replay_gain)).
    /// Bytes 20..<24 are server_ip, which is NOT the timestamp.
    static func serverTimestamp(fromStrmPayload payload: Data) -> UInt32 {
        guard payload.count >= 24 else { return 0 }
        return payload.subdata(in: 14..<18).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    }

    private func handleStatusRequest(_ payload: Data) {
        let serverTimestamp = Self.serverTimestamp(fromStrmPayload: payload)

        // NOTE: no "poll after STMd = playlist ended" heuristic here. The server's
        // ~1Hz 't' polls run on an independent schedule from its STMd response, so a
        // poll landing in the STMd → next-strm-'s' gap (transcoder spin-up, slow
        // disk) is normal, not end-of-playlist — guessing from poll timing falsely
        // stopped playback between tracks. squeezelite answers polls truthfully and
        // lets the server drive; end-of-playback is reported via STMu when output
        // actually drains (see notifyTrackEnded). bd LMS_StreamTest-433.4.1

        delegate?.didReceiveStatusRequest()

        if isPausedByLockScreen {
            slimProtoClient?.sendStatus("STMp", serverTimestamp: serverTimestamp)
            // Too spammy - uncomment only for debugging status responses
            // os_log(.info, log: logger, "📍 Responding to status request with PAUSE status")
        } else {
            slimProtoClient?.sendStatus("STMt", serverTimestamp: serverTimestamp)
            // Too spammy - uncomment only for debugging status responses
            // os_log(.info, log: logger, "📍 Responding to status request with TIMER status")
        }
    }
    
    // MARK: - Utility Methods

    private func extractURLFromHTTPRequest(_ httpRequest: String) -> String? {
        let lines = httpRequest.components(separatedBy: "\n")
        guard let firstLine = lines.first else { return nil }
        
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2 else { return nil }
        
        let path = parts[1]
        let fullURL = settings.buildURLString(path: path)
        
        os_log(.info, log: logger, "🔍 Extracted stream URL: %{public}s",
               settings.buildURLString(path: Self.pathWithoutQueryValues(path)))
        return fullURL
    }

    /// What a strm command's HTTP request is logged as: the method, the path with
    /// its query values removed (names kept) and the names of the headers. Never
    /// header values or a body: LMS adds Authorization and Cookie lines, and a
    /// remote station's request can carry tokens. bd 92bz.2
    static func strmRequestSummary(_ httpRequest: String) -> String {
        let lines = httpRequest.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let requestLine = (lines.first ?? "").components(separatedBy: " ")
        let method = requestLine.first ?? ""
        let path = requestLine.count >= 2 ? pathWithoutQueryValues(requestLine[1]) : ""
        // Headers end at the first empty line; what follows is a body.
        let names = lines.dropFirst().prefix { !$0.isEmpty }.compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon]
            let isName = !name.isEmpty && name.count <= 40
                && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
            return isName ? String(name) : nil
        }
        return "\(method) \(path) [headers: \(names.joined(separator: ", "))]"
    }

    /// A request path for the log: `/stream.mp3?player=…&x=…`. Query values and
    /// any fragment are dropped, and a login if the path is a whole URL.
    static func pathWithoutQueryValues(_ path: String) -> String {
        let beforeFragment = path.prefix { $0 != "#" }
        guard let mark = beforeFragment.firstIndex(of: "?") else {
            return String(beforeFragment).maskingURLCredentials
        }
        let names = beforeFragment[beforeFragment.index(after: mark)...]
            .split(separator: "&")
            .map { String($0.prefix { $0 != "=" }) + "=…" }
        return String(beforeFragment[..<mark]).maskingURLCredentials + "?" + names.joined(separator: "&")
    }
    
    // MARK: - Public Interface
    func notifyTrackEnded() {
        // CRITICAL: Don't send track end signals during manual skips
        if isManualSkipInProgress {
            os_log(.info, log: logger, "🛡️ Track end blocked - manual skip in progress")
            return
        }

        // CRITICAL: Prevent duplicate STMd if we're already waiting for server response
        if waitingForNextTrack {
            os_log(.info, log: logger, "🛡️ Track end blocked - already waiting for server response to previous STMd")
            return
        }

        os_log(.info, log: logger, "🎵 Track ended - sending STMd (decoder ready) to server")

        // Reset all tracking state first
        isStreamActive = false
        isPausedByLockScreen = false
        lastKnownPosition = 0.0

        // Send STMd (decoder ready)
        slimProtoClient?.sendStatus("STMd")

        // Send STMu (output underrun / playback complete). BASS_SYNC_END on a URL
        // stream means decode complete AND output drained AND stream disconnected
        // simultaneously — squeezelite's exact STMu condition (slimproto.c:716:
        // output_full == 0 && stream_state <= DISCONNECT && DECODE_STOPPED).
        // The server's Stopped-event state table does the right thing with it:
        // end of playlist (streaming IDLE) → clean stop; next track being prepared
        // (TRACKWAIT/STREAMING) → buffer and continue. This replaces the removed
        // poll-timing heuristic as the truthful end-of-playback signal.
        slimProtoClient?.sendStatus("STMu")

        // Set flag to track that we're waiting for server's response
        waitingForNextTrack = true

        os_log(.info, log: logger, "✅ STMd+STMu sent - server drives next track or stop")
    }

    func startSkipProtection() {
        os_log(.info, log: logger, "🛡️ Starting skip protection - blocking track end detection")
        isManualSkipInProgress = true
        
        // Clear any existing timer
        skipProtectionTimer?.invalidate()
        
        // Protect for 5 seconds (enough time for the skip to complete)
        skipProtectionTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
            self?.endSkipProtection()
        }
    }

    private func endSkipProtection() {
        os_log(.info, log: logger, "🛡️ Ending skip protection")
        isManualSkipInProgress = false
        skipProtectionTimer?.invalidate()
        skipProtectionTimer = nil
    }
    
    
    // MARK: - Volume Command Processing
    // AUDG packet layout (slimserver Squeezebox2.pm pack 'NNCCNN'):
    //   [0..3]  old_gainL (u32, legacy 0-128 — unused)
    //   [4..7]  old_gainR (u32, legacy — unused)
    //   [8]     dvc       (u8, digitalVolumeControl: 1=variable, 0=fixed)
    //   [9]     preamp    (u8, unused)
    //   [10..13] new_gainL (u32, 16.16 fixed point; 65536 = unity)
    //   [14..17] new_gainR (u32, 16.16 fixed point)
    // Mirrors squeezelite's process_audg (slimproto.c): when dvc=0, apply unity gain.
    /// Map audg gains to the single BASS volume. BASS_ATTRIB_VOLDSP is one
    /// value for both channels, so true per-channel balance isn't representable
    /// without a mixer matrix (overkill for a phone/TV player). We take
    /// max(L, R): a hard-left/right balance in LMS keeps playing at the louder
    /// channel's level instead of silently halving or dropping the setting.
    /// dvc=0 (fixed volume) = unity, like squeezelite. bd LMS_StreamTest-433.4.4
    static func volume(fromAudgDVC dvc: UInt8, gainL: UInt32, gainR: UInt32) -> Float {
        guard dvc != 0 else { return 1.0 }
        let gain = max(gainL, gainR)
        return max(0.0, min(1.0, Float(gain) / 65536.0))
    }

    private func processVolumeCommand(_ payload: Data) {
        guard payload.count >= 18 else {
            os_log(.error, log: logger, "Volume command payload too short: %d bytes", payload.count)
            return
        }

        let dvc = payload[8]
        let newGainL = payload.subdata(in: 10..<14).withUnsafeBytes {
            $0.load(as: UInt32.self).bigEndian
        }
        let newGainR = payload.subdata(in: 14..<18).withUnsafeBytes {
            $0.load(as: UInt32.self).bigEndian
        }

        let clampedVolume = Self.volume(fromAudgDVC: dvc, gainL: newGainL, gainR: newGainR)

        #if DEBUG
        os_log(.debug, log: logger, "🔊 audg dvc=%d gainL=%u gainR=%u → volume=%.3f", dvc, newGainL, newGainR, clampedVolume)
        #endif

        if let coordinator = delegate as? SlimProtoCoordinator {
            coordinator.setPlayerVolume(clampedVolume, fixed: dvc == 0)
        }
    }

}
