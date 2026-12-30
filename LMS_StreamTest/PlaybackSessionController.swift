// File: PlaybackSessionController.swift
// Central coordinator for playback session state, AVAudioSession activation,
// lock-screen commands, and route/interruption events.
import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import os.log

// MARK: - Protocol Abstractions
protocol AudioSessionManaging {
    var currentOutputs: [AVAudioSession.Port] { get }
    var otherAudioIsPlaying: Bool { get }
}

extension AVAudioSession: AudioSessionManaging {
    var currentOutputs: [AVAudioSession.Port] {
        currentRoute.outputs.map { $0.portType }
    }

    var otherAudioIsPlaying: Bool { self.isOtherAudioPlaying }
}

protocol SlimProtoControlling: AnyObject {
    func sendLockScreenCommand(_ command: String)
    func toggleLockScreenPlayPause()
    func toggleShuffleMode(completion: ((Int) -> Void)?)
    func sendPauseWithConfirmation(maxRetries: Int, completion: ((Bool) -> Void)?)
    func outageHoldInterruptionBegan(isSiri: Bool)
    func mediaServicesWereLost()
    func mediaServicesWereReset()
}

extension SlimProtoCoordinator: SlimProtoControlling {}

protocol AudioPlaybackControlling: AnyObject {
    var isPlaying: Bool { get }
}

extension AudioManager: AudioPlaybackControlling {
    var isPlaying: Bool { getPlayerState() == "Playing" }
}

// MARK: - PlaybackSessionController
final class PlaybackSessionController {
    enum ActivationContext: String {
        case userInitiatedPlay
        case serverResume
        case backgroundRefresh
    }

    enum RemoteCommand {
        case play, pause, toggle, next, previous

        var slimCommand: String {
            switch self {
            case .play: return "play"
            case .pause: return "pause"
            case .toggle: return "toggle"
            case .next: return "next"
            case .previous: return "previous"
            }
        }
    }

    private enum InterruptionType: String {
        case phoneCall
        case facetimeCall
        case siri
        case alarm
        case otherAudio
        case unknown
    }

    private struct InterruptionContext {
        let type: InterruptionType
        let beganAt: Date
        let shouldAutoResume: Bool
        let wasPlaying: Bool
    }

    static let shared = PlaybackSessionController()

    private let logger = OSLog(subsystem: "com.lmsstream", category: "PlaybackSessionController")
    private let audioSession: AudioSessionManaging
    private let center: NotificationCenter
    private let commandCenter: MPRemoteCommandCenter
    private let runsOnMac: Bool
    private let workQueue = DispatchQueue(label: "com.lmsstream.playback-session", qos: .userInitiated)

    private weak var playbackController: AudioPlaybackControlling?
    private var slimProtoProvider: (() -> SlimProtoControlling?)?

    private var observersRegistered = false
    private var isCarPlayActive = false
    private var interruptionContext: InterruptionContext?
    private var wasPlayingBeforeCarPlayDetach = false
    private var lastCarPlayEvent: Date?
    private var interruptionHasEnded = false  // Track if iOS formally ended the interruption

    init(audioSession: AudioSessionManaging = AVAudioSession.sharedInstance(),
         notificationCenter: NotificationCenter = .default,
         commandCenter: MPRemoteCommandCenter = MPRemoteCommandCenter.shared(),
         runsOnMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) {
        self.audioSession = audioSession
        self.center = notificationCenter
        self.commandCenter = commandCenter
        self.runsOnMac = runsOnMac
    }

    func configure(audioManager: AudioPlaybackControlling,
                   slimProtoProvider: @escaping () -> SlimProtoControlling?) {
        self.playbackController = audioManager
        self.slimProtoProvider = slimProtoProvider

        os_log(.info, log: logger, "PlaybackSessionController configured")
        refreshRemoteCommandCenter()
        registerForSystemNotificationsIfNeeded()
    }

    func refreshRemoteCommandCenter() {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.configureRemoteCommands()
        }
    }

    // MARK: - Remote Commands
    private func configureRemoteCommands() {
        // CRITICAL: iOS requires an ACTIVE audio session to show lock screen controls
        // Activate session ONCE during setup, then BASS manages everything after
        do {
            let session = AVAudioSession.sharedInstance()

            // Let iOS use default sample rate (48kHz on modern devices)
            // Not calling setPreferredSampleRate - iOS defaults to 48kHz (iPhone 6S+)
            // BASS will request higher rates via BASS_DEVICE_FREQ when DAC supports it
            // Build 4 issue: Fixed 192kHz forced 96kHz content to upsample, causing artifacts
            os_log(.info, log: logger, "📡 Using iOS default sample rate (48kHz on modern devices)")

            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true, options: [])

            // Verify what iOS actually gave us
            let actualIOSRate = session.sampleRate
            os_log(.info, log: logger, "🔒 Audio session activated at %.0fHz (BASS requested 48kHz with BASS_DEVICE_FREQ)", actualIOSRate)

            if actualIOSRate >= 192000 {
                os_log(.info, log: logger, "✅ iOS honored 192kHz request - external DAC support active")
            } else if actualIOSRate >= 96000 {
                os_log(.info, log: logger, "✅ iOS provided 96kHz - external DAC partial support")
            } else {
                os_log(.info, log: logger, "📱 iOS limited to %.0fHz (device maximum or iOS 16+ regression)", actualIOSRate)
            }
        } catch {
            os_log(.error, log: logger, "❌ Failed to activate session for lock screen: %{public}s", error.localizedDescription)
        }

        #if DEBUG
        registerDebugRemoteCommands()
        #endif

        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.previousTrackCommand.removeTarget(nil)
        commandCenter.stopCommand.removeTarget(nil)
        commandCenter.skipForwardCommand.removeTarget(nil)
        commandCenter.skipBackwardCommand.removeTarget(nil)
        commandCenter.changePlaybackPositionCommand.removeTarget(nil)

        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.changeShuffleModeCommand.isEnabled = true

        commandCenter.stopCommand.isEnabled = false
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.isEnabled = false
        commandCenter.seekForwardCommand.isEnabled = false
        commandCenter.seekBackwardCommand.isEnabled = false

        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.handleRemoteCommand(.play) ?? .commandFailed
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.handleRemoteCommand(.pause) ?? .commandFailed
        }
        // A Mac's play/pause key sends only this command (GH #232). Not on iPhone,
        // where play and pause cover the car, headsets and the lock screen: a
        // press that came as both would undo itself.
        if runsOnMac {
            commandCenter.togglePlayPauseCommand.removeTarget(nil)
            commandCenter.togglePlayPauseCommand.isEnabled = true
            commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
                self?.handleRemoteCommand(.toggle) ?? .commandFailed
            }
        }
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.handleRemoteCommand(.next) ?? .commandFailed
        }
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.handleRemoteCommand(.previous) ?? .commandFailed
        }
        commandCenter.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let shuffleEvent = event as? MPChangeShuffleModeCommandEvent else {
                return .commandFailed
            }
            return self?.handleShuffleCommand(shuffleEvent.shuffleType) ?? .commandFailed
        }

        os_log(.info, log: logger, "✅ Remote command center configured (including shuffle)")
    }

    #if DEBUG
    private static var debugRemoteCommandsRegistered = false

    /// Test hook: a Darwin notification "com.lmsstream.debug.remote.<play|pause|next|previous>"
    /// presses that lock-screen button (scripts can't; `simctl spawn <sim> notifyutil -p <name>`).
    private func registerDebugRemoteCommands() {
        guard !Self.debugRemoteCommandsRegistered else { return }
        Self.debugRemoteCommandsRegistered = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in ["play", "pause", "next", "previous", "playsaved", "forgetposition"] {
            CFNotificationCenterAddObserver(center, Unmanaged.passUnretained(self).toOpaque(), { _, observer, cfName, _, _ in
                guard let observer = observer, let cfName = cfName else { return }
                let controller = Unmanaged<PlaybackSessionController>.fromOpaque(observer).takeUnretainedValue()
                let command = (cfName.rawValue as String).components(separatedBy: ".").last ?? ""
                DispatchQueue.main.async { controller.handleDebugRemoteCommand(command) }
            }, "com.lmsstream.debug.remote.\(name)" as CFString, nil, .deliverImmediately)
        }
    }

    private func handleDebugRemoteCommand(_ name: String) {
        if name == "playsaved" {
            // The "Play Saved Music" button (offline launch).
            os_log(.info, log: logger, "🧪 Debug: play saved music")
            (slimProtoProvider?() as? SlimProtoCoordinator)?.playSavedMusicOffline()
            return
        }
        if name == "forgetposition" {
            // The phone has no saved position (device log 2026-11-17: "No recovery data").
            os_log(.default, log: logger, "🧪 Debug: forgetting the saved recovery position")
            RecoveryStore.shared.remove(.index, .position, .timestamp)
            return
        }
        let commands: [String: RemoteCommand] = ["play": .play, "pause": .pause, "next": .next, "previous": .previous]
        guard let command = commands[name] else { return }
        os_log(.info, log: logger, "🧪 Debug remote command: %{public}s", name)
        _ = handleRemoteCommand(command)
    }
    #endif

    func handleRemoteCommand(_ command: RemoteCommand) -> MPRemoteCommandHandlerStatus {
        // BASS auto-manages audio session - no manual activation needed

        if command == .play {
            notePlayForLog(from: "remote command")
            wasPlayingBeforeCarPlayDetach = false
        }

        guard let coordinator = slimProtoProvider?() else {
            os_log(.error, log: logger, "❌ SlimProto coordinator unavailable for remote command")
            return .commandFailed
        }

        let endBackgroundTask = beginBackgroundTask(named: "LockScreenCommand")
        DispatchQueue.main.async {
            if command == .toggle {
                coordinator.toggleLockScreenPlayPause()
            } else {
                coordinator.sendLockScreenCommand(command.slimCommand)
            }
        }

        // Update idle timer after a short delay to let playback state settle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.updateIdleTimerState()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
            endBackgroundTask()
        }

        os_log(.default, log: logger, "🔒 Remote command handled: %{public}s", command.slimCommand)
        return .success
    }

    /// Logs the audio session as a remote Play finds it (bd usy5). Read off the
    /// caller's thread: these getters ask iOS's media server, which can be slow
    /// while a car connects, and the Play must not wait for a log line.
    func notePlayForLog(from source: String) {
        RemotePlayLog.shared.playPressed()
        DispatchQueue.main.async { [self] in   // where iOS posts interruptions
            let interruption = interruptionContext.map {
                String(format: "%@ %.0fs ago", $0.type.rawValue, Date().timeIntervalSince($0.beganAt))
            } ?? "none"
            let ended = interruptionHasEnded
            DispatchQueue.global(qos: .utility).async { [logger] in
                let session = AVAudioSession.sharedInstance()
                os_log(.default, log: logger, "📺 Play (%{public}s): interruption %{public}s, ended %{public}s; session %{public}s options %lu, output %{public}s, other audio %{public}s, silence hint %{public}s",
                       source, interruption, ended ? "yes" : "no", session.category.rawValue, session.categoryOptions.rawValue,
                       session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+"),
                       session.isOtherAudioPlaying ? "yes" : "no", session.secondaryAudioShouldBeSilencedHint ? "yes" : "no")
            }
        }
    }

    private func handleShuffleCommand(_ shuffleType: MPShuffleType) -> MPRemoteCommandHandlerStatus {
        guard let coordinator = slimProtoProvider?() else {
            os_log(.error, log: logger, "❌ SlimProto coordinator unavailable for shuffle command")
            return .commandFailed
        }

        os_log(.info, log: logger, "🔀 Shuffle command from MPRemoteCommandCenter")

        // Use shared toggle logic in coordinator (same as CarPlay button)
        // Lock screen/Control Center don't need icon updates (handled by MPRemoteCommandCenter)
        coordinator.toggleShuffleMode(completion: nil)

        return .success
    }

    // MARK: - System Notifications
    private func registerForSystemNotificationsIfNeeded() {
        guard !observersRegistered else { return }
        observersRegistered = true

        center.addObserver(self,
                           selector: #selector(handleInterruption(_:)),
                           name: AVAudioSession.interruptionNotification,
                           object: nil)

        center.addObserver(self,
                           selector: #selector(handleRouteChange(_:)),
                           name: AVAudioSession.routeChangeNotification,
                           object: nil)

        center.addObserver(self,
                           selector: #selector(handleMediaServicesLost(_:)),
                           name: AVAudioSession.mediaServicesWereLostNotification,
                           object: nil)

        center.addObserver(self,
                           selector: #selector(handleMediaServicesReset(_:)),
                           name: AVAudioSession.mediaServicesWereResetNotification,
                           object: nil)

        center.addObserver(self,
                           selector: #selector(handleAppDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification,
                           object: nil)

        center.addObserver(self,
                           selector: #selector(handleAppWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification,
                           object: nil)

        center.addObserver(self,
                           selector: #selector(handleSceneWillEnterForeground(_:)),
                           name: UIScene.willEnterForegroundNotification,
                           object: nil)
    }

    /// What iOS has been told, before the app-open recovery touches it (bd usy5).
    @objc private func handleSceneWillEnterForeground(_ notification: Notification) {
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        func number(_ key: String) -> String {
            (info?[key] as? NSNumber).map { String(format: "%.1f", $0.doubleValue) } ?? "none"
        }
        let role = (notification.object as? UIScene)?.session.role
        os_log(.default, log: logger, "📺 Now Playing as a screen comes forward (%{public}s): rate %{public}s, elapsed %{public}s, app %{public}s",
               role == .windowApplication ? "phone" : "other", number(MPNowPlayingInfoPropertyPlaybackRate),
               number(MPNowPlayingInfoPropertyElapsedPlaybackTime), RemotePlayLog.appState)
    }

    deinit {
        center.removeObserver(self)
    }

    // MARK: - Idle Timer (Keep Screen Awake)

    /// Update idle timer based on current playback state and user setting.
    /// Call this whenever playback state changes or the app enters/leaves foreground.
    private func updateIdleTimerState() {
        let shouldDisable = SettingsManager.shared.keepScreenAwake && (playbackController?.isPlaying ?? false)
        DispatchQueue.main.async {
            let shouldDisable = shouldDisable && UIApplication.shared.applicationState != .background
            guard UIApplication.shared.isIdleTimerDisabled != shouldDisable else { return }
            UIApplication.shared.isIdleTimerDisabled = shouldDisable
            os_log(.debug, log: self.logger, "💡 Idle timer disabled: %{public}s", shouldDisable ? "YES" : "NO")
        }
    }

    /// Called from SettingsView when the user toggles the Keep Screen Awake setting,
    /// and with every now-playing update: playback also starts and stops in Material.
    func applyIdleTimerSetting() {
        updateIdleTimerState()
    }

    @objc private func handleAppDidEnterBackground() {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @objc private func handleAppWillEnterForeground() {
        updateIdleTimerState()
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let interruptionType = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch interruptionType {
        case .began:
            // PAUSE FIX: Reset the ended flag when new interruption begins
            interruptionHasEnded = false

            let interruptionKind = determineInterruptionType(userInfo: userInfo)
            let wasPlaying = playbackController?.isPlaying ?? false
            let shouldResume = shouldAutoResume(after: interruptionKind, wasPlaying: wasPlaying)
            interruptionContext = InterruptionContext(type: interruptionKind,
                                                      beganAt: Date(),
                                                      shouldAutoResume: shouldResume,
                                                      wasPlaying: wasPlaying)

            os_log(.default, log: logger, "🚫 Interruption began (%{public}s, autoResume=%{public}s)",
                   interruptionKind.rawValue, shouldResume ? "YES" : "NO")
            // A call or another app's audio ends any outage-recovery attempt,
            // even when nothing is playing right now (bd 6lvg).
            slimProtoProvider?()?.outageHoldInterruptionBegan(isSiri: interruptionKind == .siri)
            if wasPlaying {
                // Send server pause command instead of local CBass pause
                slimProtoProvider?()?.sendLockScreenCommand("pause")
                os_log(.default, log: logger, "📡 Sent server pause command for interruption")
                updateIdleTimerState()
            }
        case .ended:
            let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let context = interruptionContext
            // PHONE CALL FIX: Don't rely on iOS .shouldResume flag - it's unreliable for phone calls
            // Apple docs: "There is no guarantee that a begin interruption will have an end interruption"
            // Trust our own shouldAutoResume logic instead
            let shouldResume = context?.shouldAutoResume ?? false

            os_log(.default, log: logger, "✅ Interruption ended (%{public}s, iOS.shouldResume=%{public}s, app.shouldResume=%{public}s)",
                   context?.type.rawValue ?? InterruptionType.unknown.rawValue,
                   options.contains(.shouldResume) ? "YES" : "NO",
                   shouldResume ? "YES" : "NO")

            // PAUSE FIX: Mark that iOS has formally ended the interruption
            // This prevents route change handler from prematurely resuming during phone calls
            interruptionHasEnded = true
            interruptionContext = nil

            guard shouldResume else { return }

            // BASS auto-manages audio session and route changes
            // Simply send server play command - BASS handles device routing automatically
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.slimProtoProvider?()?.sendLockScreenCommand("play")
                os_log(.info, log: self?.logger ?? OSLog.default, "📡 Sent server play command for interruption resume")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.updateIdleTimerState()
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        let previousHadCarPlay = previousRoute?.outputs.contains(where: { $0.portType == .carAudio }) ?? false
        let currentHasCarPlay = audioSession.currentOutputs.contains(.carAudio)

        os_log(.info, log: logger, "🔀 Route change (%{public}s) carPlayPrev=%{public}s carPlayNow=%{public}s",
               describe(reason: reason), previousHadCarPlay ? "YES" : "NO", currentHasCarPlay ? "YES" : "NO")

        // Determine if this is a CarPlay event (will be handled by specific CarPlay handlers below)
        let isCarPlayEvent = (currentHasCarPlay && !isCarPlayActive) || (!currentHasCarPlay && (isCarPlayActive || previousHadCarPlay))

        // PHONE CALL FIX v2: Distinguish between ENTERING and EXITING phone call routes
        let currentOutputs = audioSession.currentOutputs
        let previousOutputs = previousRoute?.outputs.map { $0.portType } ?? []

        let currentHasPhoneRoute = currentOutputs.contains(.builtInReceiver) || currentOutputs.contains(.bluetoothHFP)
        let previousHadPhoneRoute = previousOutputs.contains(.builtInReceiver) || previousOutputs.contains(.bluetoothHFP)

        // Only skip BASS reinit when ENTERING phone call (not when exiting)
        let isEnteringPhoneCall = currentHasPhoneRoute && !previousHadPhoneRoute

        os_log(.info, log: logger, "🔀 Phone call state: entering=%{public}s, current=%{public}s, previous=%{public}s",
               isEnteringPhoneCall ? "YES" : "NO",
               currentHasPhoneRoute ? "YES" : "NO",
               previousHadPhoneRoute ? "YES" : "NO")

        // BASS auto-manages route changes - no manual intervention needed
        // Log route changes for debugging, but BASS handles device switching automatically
        if !isCarPlayEvent && !isEnteringPhoneCall {
            if previousHadPhoneRoute && !currentHasPhoneRoute {
                os_log(.info, log: logger, "📞 Exited phone call route - BASS automatically switches to music profile")
            } else {
                os_log(.info, log: logger, "🔀 Route change detected - BASS auto-switching to new device")
            }
            // Trust BASS to handle route changes automatically - no manual cleanup
        }

        // PHONE CALL FIX v3: More robust auto-resume after interruption
        // REQUIRES: iOS formally ended the interruption (interruptionHasEnded flag)
        // This prevents spurious route changes mid-call from triggering premature resume
        if !currentHasPhoneRoute && interruptionContext != nil && interruptionHasEnded {
            if let context = interruptionContext,
               context.shouldAutoResume,
               Date().timeIntervalSince(context.beganAt) > 2.0 {
                // Only resume if: interrupted for >2s AND iOS sent interruption ended
                os_log(.info, log: logger, "📞 Interruption ended via route change - auto-resuming (duration: %.1fs)",
                       Date().timeIntervalSince(context.beganAt))

                // Clear state - we're handling it now
                interruptionContext = nil
                interruptionHasEnded = false

                // Send play command after a delay to allow BASS reinit to complete
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.slimProtoProvider?()?.sendLockScreenCommand("play")
                    os_log(.info, log: self?.logger ?? OSLog.default, "📞 Sent play command after interruption ended")
                }
            } else if let context = interruptionContext, !context.shouldAutoResume {
                os_log(.info, log: logger, "📞 Interruption ended but shouldNotResume")
                interruptionContext = nil
                interruptionHasEnded = false
            } else {
                os_log(.info, log: logger, "📞 Interruption too short (<2s) - skipping route-based resume")
            }
        } else if !currentHasPhoneRoute && interruptionContext != nil && !interruptionHasEnded {
            // Route changed but iOS hasn't formally ended the interruption - don't resume yet
            os_log(.info, log: logger, "📞 Route changed but interruption not formally ended - waiting for iOS notification")
        }

        // Handle CarPlay connect/disconnect (these have their own session management)
        if currentHasCarPlay && !isCarPlayActive {
            isCarPlayActive = true
            handleCarPlayConnected()
        } else if !currentHasCarPlay && (isCarPlayActive || previousHadCarPlay) {
            isCarPlayActive = false
            handleCarPlayDisconnected()
        }

        // Handle AirPods/headphone disconnection (but not CarPlay, which is handled separately)
        if reason == .oldDeviceUnavailable && !previousHadCarPlay {
            let wasPlaying = playbackController?.isPlaying ?? false
            if wasPlaying {
                os_log(.default, log: logger, "🎧 AirPods/headphones disconnected - pausing server")
                slimProtoProvider?()?.sendLockScreenCommand("pause")
            }
        }
    }

    // Media services (bd 27ye): BASS does NOT recover on its own. After the
    // reset the session has iOS's default category and can't play in the
    // background; the coordinator re-inits BASS so BASS sets it up again.
    @objc private func handleMediaServicesLost(_ notification: Notification) {
        os_log(.error, log: logger, "🔄 Media services lost")
        guard let coordinator = slimProtoProvider?() else {
            os_log(.error, log: logger, "🔄 Media services lost - no coordinator")
            return
        }
        coordinator.mediaServicesWereLost()
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        os_log(.error, log: logger, "🔄 Media services reset detected")
        guard let coordinator = slimProtoProvider?() else {
            os_log(.error, log: logger, "🔄 Media services reset - no coordinator, BASS not re-initialized")
            return
        }
        coordinator.mediaServicesWereReset()
    }

    // MARK: - CarPlay Handling
    private func handleCarPlayConnected() {
        guard !shouldThrottleCarPlayEvent() else { return }
        os_log(.default, log: logger, "🚗 CarPlay connected - BASS auto-switching to CarPlay audio route")

        // BASS automatically handles CarPlay route switching - no manual session management needed
        // DON'T refresh remote command center here - it activates audio session and triggers iOS auto-resume
        // Remote commands are already configured at app launch and persist across route changes
        wasPlayingBeforeCarPlayDetach = false
    }

    private func handleCarPlayDisconnected() {
        // The end of a call must not start the music on the phone.
        interruptionContext = nil
        guard !shouldThrottleCarPlayEvent() else { return }
        os_log(.default, log: logger, "🚗 CarPlay disconnected - BASS auto-switching from CarPlay route")
        wasPlayingBeforeCarPlayDetach = playbackController?.isPlaying ?? false
        let endBackgroundTask = beginBackgroundTask(named: "CarPlayDisconnect")

        // PAUSE FIX: Use pause with confirmation to ensure server receives pause command
        // Network may be transitioning (car WiFi → cellular) so fire-and-forget is unreliable
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { endBackgroundTask(); return }

            if let coordinator = self.slimProtoProvider?() {
                coordinator.sendPauseWithConfirmation(maxRetries: 3) { [weak self] success in
                    if success {
                        os_log(.info, log: self?.logger ?? OSLog.default, "✅ CarPlay disconnect: Server pause confirmed")
                    } else {
                        os_log(.error, log: self?.logger ?? OSLog.default, "❌ CarPlay disconnect: Failed to confirm server pause after retries")
                    }
                    // End background task after confirmation (success or failure)
                    endBackgroundTask()
                }
            } else {
                endBackgroundTask()
            }
        }
    }

    // MARK: - Interruption Helpers
    private func determineInterruptionType(userInfo: [AnyHashable: Any]) -> InterruptionType {
        if let reasonValue = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt,
           let reason = AVAudioSession.InterruptionReason(rawValue: reasonValue) {
            switch reason {
            case .appWasSuspended:
                // Siri often shows as appWasSuspended
                return .siri
            case .builtInMicMuted:
                return .otherAudio
            case .default:
                break
            default:
                break
            }
        }

        if let suspended = userInfo[AVAudioSessionInterruptionWasSuspendedKey] as? Bool, suspended {
            return .otherAudio
        }

        // Check if route changed to phone call routes
        let outputs = audioSession.currentOutputs
        if outputs.contains(.builtInReceiver) || outputs.contains(.bluetoothHFP) {
            return .phoneCall
        }

        // Siri/notification: other audio playing but route didn't change to phone
        if audioSession.otherAudioIsPlaying {
            return .siri  // Auto-resume for Siri notifications
        }

        if UIApplication.shared.applicationState != .active {
            return .phoneCall
        }

        return .unknown
    }

    private func shouldAutoResume(after type: InterruptionType, wasPlaying: Bool) -> Bool {
        guard wasPlaying else { return false }

        switch type {
        case .otherAudio:
            return false  // Music apps, podcasts - don't auto-resume
        case .siri:
            return true   // Siri notifications - auto-resume ✅
        default:
            return true   // Phone calls, alarms - auto-resume
        }
    }

    private func shouldThrottleCarPlayEvent() -> Bool {
        let now = Date()
        if let last = lastCarPlayEvent, now.timeIntervalSince(last) < 0.6 {
            os_log(.info, log: logger, "🚗 Ignoring rapid CarPlay route change (debounced)")
            return true
        }
        lastCarPlayEvent = now
        return false
    }

    /// Returns the call that ends this task. Each piece of work holds its own,
    /// so one that finishes does not end another's. Ending twice (the work
    /// finishes after iOS expired the task) does nothing.
    private func beginBackgroundTask(named name: String) -> () -> Void {
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        DispatchQueue.main.async {
            task = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: end)
        }
        return { DispatchQueue.main.async(execute: end) }
    }
}

private func describe(reason: AVAudioSession.RouteChangeReason) -> String {
    switch reason {
    case .newDeviceAvailable: return "New Device Available"
    case .oldDeviceUnavailable: return "Old Device Unavailable"
    case .categoryChange: return "Category Change"
    case .override: return "Override"
    case .wakeFromSleep: return "Wake From Sleep"
    case .noSuitableRouteForCategory: return "No Suitable Route"
    case .routeConfigurationChange: return "Route Configuration Change"
    @unknown default: return "Unknown"
    }
}
