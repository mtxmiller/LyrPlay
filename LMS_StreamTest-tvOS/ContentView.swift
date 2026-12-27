import SwiftUI
import Combine
import MediaPlayer
import os.log

struct ContentView: View {
    @StateObject private var settings = SettingsManager.shared
    @State private var coordinator: SlimProtoCoordinator?
    @State private var connectionStatus: String = "Connecting…"
    @State private var isConnected: Bool = false
    @State private var remoteCommandsRegistered: Bool = false

    private let logger = OSLog(subsystem: "com.lmsstream", category: "tvOSContentView")
    private let pollTimer: Publishers.Autoconnect<Timer.TimerPublisher>

    /// `pollInterval`: tests set it so one path at a time is under test.
    init(pollInterval: TimeInterval = 1.0) {
        pollTimer = Timer.publish(every: pollInterval, on: .main, in: .common).autoconnect()
    }

    var body: some View {
        Group {
            if let coordinator, isConnected {
                TabView {
                    NavigationStack {
                        NowPlayingView(
                            nowPlaying: AudioManager.shared.getNowPlayingManager(),
                            coordinator: coordinator,
                            settings: settings,
                            audioPlayer: AudioManager.shared.audioPlayer
                        )
                    }
                    .tabItem { Label("Now Playing", systemImage: "play.circle.fill") }

                    NavigationStack {
                        SearchView(
                            coordinator: coordinator,
                            settings: settings
                        )
                    }
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }

                    NavigationStack {
                        LibraryView(
                            coordinator: coordinator,
                            nowPlaying: AudioManager.shared.getNowPlayingManager(),
                            settings: settings
                        )
                    }
                    .tabItem { Label("Library", systemImage: "music.note.house.fill") }

                    SettingsView(
                        settings: settings,
                        onServerChanged: handleServerChanged,
                        onAudioFormatChanged: { handleAudioFormatChanged(coordinator: coordinator) }
                    )
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                }
                // tvOS HW play/pause is asymmetric (hardware-verified 2026-05-07):
                // - press while PLAYING → tvOS routes to MPRC pauseCommand (registered below)
                // - press while PAUSED → tvOS does NOT route to MPRC playCommand
                //   (system demotes the app from Now Playing dispatch when no audio is
                //   producing, even with .playback session active + UIBackgroundModes
                //   audio + nowPlayingInfo playbackRate=0). The press falls through the
                //   responder chain to this .onPlayPauseCommand instead.
                // Attached at TabView level so it catches the press regardless of which
                // tab/sub-view has focus. Both this and MPRC route to sendLockScreenCommand.
                // With another player chosen (bd 9dtq) the press controls it.
                .playPauseTogglesChosenPlayer(coordinator)
            } else {
                connectingView
            }
        }
        .onAppear { startPlayerRegistration() }
        .onReceive(pollTimer) { _ in refreshConnectionStatus() }
        // LMS's first frame on a new connection: the socket is alive and LMS has
        // read our HELO, so show the tabs now, not at the next tick of the 1 s
        // poll. (It does not say JSON-RPC is ready.) A server that drops us or
        // never sends a frame is left to the poll.
        .onReceive(NotificationCenter.default.publisher(for: .slimProtoSessionEstablished)) { _ in refreshConnectionStatus() }
    }

    // MARK: - Connecting state

    private var connectingView: some View {
        VStack(spacing: 24) {
            Image(systemName: isConnected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                .imageScale(.large)
                .font(.system(size: 96))
                .foregroundStyle(isConnected ? .green : .yellow)

            Text(connectionStatus)
                .font(.largeTitle)

            Text(verbatim: "\(settings.serverHost):\(settings.serverWebPort)")
                .font(.title2)
                .foregroundStyle(.secondary)

            Button(role: .destructive) {
                resetConfiguration()
            } label: {
                Text("Reset configuration")
                    .padding(.horizontal, 32)
                    .padding(.vertical, 8)
            }
            .padding(.top, 32)
        }
        .padding()
    }

    // MARK: - Player registration

    private func startPlayerRegistration() {
        let audioMgr = AudioManager.shared
        let resolved: SlimProtoCoordinator
        if let existing = audioMgr.slimClient {
            os_log(.info, log: logger, "♻️ Reusing existing SlimProtoCoordinator")
            resolved = existing
        } else {
            os_log(.info, log: logger, "🆕 Creating SlimProtoCoordinator for tvOS")
            resolved = SlimProtoCoordinator(audioManager: audioMgr)
        }

        audioMgr.setSlimClient(resolved)
        resolved.updateServerSettings(
            host: settings.activeServerHost,
            port: UInt16(settings.activeServerSlimProtoPort)
        )

        if !resolved.isConnected {
            os_log(.info, log: logger, "📡 Initiating SlimProto connection from tvOS")
            resolved.connect()
        } else {
            os_log(.info, log: logger, "✅ Coordinator already connected")
        }

        coordinator = resolved
        refreshConnectionStatus()
    }

    private func refreshConnectionStatus() {
        guard let coordinator else {
            connectionStatus = "Not started"
            isConnected = false
            return
        }
        connectionStatus = coordinator.connectionState
        let nowConnected = coordinator.isConnected
        isConnected = nowConnected

        if nowConnected && !remoteCommandsRegistered {
            registerRemoteCommands(coordinator: coordinator)
        }
    }

    // MARK: - Reset

    private func resetConfiguration() {
        // Keep AudioManager's coordinator: the next ContentView reuses it
        // (startPlayerRegistration) and points it at the new server. A new
        // one would run next to this one with the same player MAC, as
        // Change Server did (CLAUDE.md rule #8).
        // End the session before the settings go: playback stops, the
        // connection (also one still connecting) closes without saving a
        // position, and late replies write nothing (bd 92bz.11).
        coordinator?.endSessionForReset()
        coordinator = nil
        unregisterRemoteCommands()
        ControlledPlayer.shared.selectThisDevice()
        // Forget the login too, so it can't follow the user to another
        // server. resetConfiguration() saves, which removes it from the
        // Keychain (empty username).
        settings.serverUsername = ""
        settings.serverPassword = ""
        settings.resetConfiguration()
    }

    // MARK: - Server change (Settings ▸ Change Server)

    /// Reconnects the existing SlimProtoCoordinator to the new host that
    /// ServerConnectView has already written to `settings.serverHost`. SettingsView clears the 3 recovery keys before
    /// invoking this closure (they point at the OLD server's playlist —
    /// CLAUDE.md rule #4 atomicity).
    ///
    /// Differs from `resetConfiguration()` in two ways:
    ///   1. Does NOT call `settings.resetConfiguration()` — that would zero
    ///      `serverHost`, but ServerConnectView just wrote the NEW host there.
    ///   2. Keeps the coordinator and reconnects it, so the user doesn't
    ///      need to drop back to the onboarding flow.
    // MARK: - Audio format change (Settings ▸ Audio Format)

    /// Audio format change requires a fresh HELO so the server learns the new
    /// capabilities. SlimProtoClient builds HELO from `settings.capabilitiesString`
    /// at connect time, so a quick disconnect+reconnect is enough — no need to
    /// tear down AudioManager.slimClient or clear recovery keys. Matches iOS
    /// SettingsView.swift:1733-1745 behavior.
    private func handleAudioFormatChanged(coordinator: SlimProtoCoordinator) {
        os_log(.info, log: logger, "🎵 Audio format changed — restarting SlimProto connection")
        Task {
            await coordinator.restartConnection()
        }
    }

    private func handleServerChanged() {
        // Reuse the one coordinator, as iOS does (ContentView.swift server
        // change). Replacing it left the old one alive and reconnecting:
        // its client reads the server from settings, so both connected to
        // the NEW server with the same player MAC and kept knocking each
        // other off (reconnect every ~2 s until the app restarted). CLAUDE.md
        // rule #8: never create a coordinator when one exists.
        guard let coordinator else {
            startPlayerRegistration()
            return
        }
        os_log(.info, log: logger, "🔄 Server change committed — reconnecting the coordinator to %{public}s", settings.activeServerHost)
        // Players belong to the old server.
        ControlledPlayer.shared.selectThisDevice()
        coordinator.disconnect()
        coordinator.updateServerSettings(
            host: settings.activeServerHost,
            port: UInt16(settings.activeServerSlimProtoPort)
        )
        coordinator.resetConnectionManager()
        // Drop to the connecting screen now. This also closes Settings and
        // the Change Server screens. Waiting for the 1 s status poll can
        // miss the short disconnect and leave the user on Sign In.
        isConnected = false
        connectionStatus = "Connecting…"
        // Same short pause as iOS so the SHUT + socket close finish first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            coordinator.connect()
        }
    }

    // MARK: - MPRemoteCommandCenter (per design D2 — register once, outlive sub-screens)
    //
    // D2 INVARIANT (98q.5): targets MUST be registered at ContentView scope, ABOVE TabView,
    // so Siri Remote hardware play/pause survives tab switching and sub-screen navigation.
    // Do NOT move this wiring into a tab content view or NowPlayingView — leaf-view
    // onAppear/onDisappear lifecycle silently breaks responsiveness when the user is on
    // another tab. See learning `tvos-mp-remotecommand-location` (8/10).
    private func registerRemoteCommands(coordinator: SlimProtoCoordinator) {
        let center = MPRemoteCommandCenter.shared()

        // Idempotent: clear any prior targets before registering
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)

        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true

        let mpccLogger = logger
        center.playCommand.addTarget { _ in
            os_log(.debug, log: mpccLogger, "🎛️ MPRC playCommand fired")
            coordinator.sendLockScreenCommand("play")
            return .success
        }
        center.pauseCommand.addTarget { _ in
            os_log(.debug, log: mpccLogger, "🎛️ MPRC pauseCommand fired")
            coordinator.sendLockScreenCommand("pause")
            return .success
        }
        center.togglePlayPauseCommand.addTarget { _ in
            os_log(.debug, log: mpccLogger, "🎛️ MPRC togglePlayPauseCommand fired (HW play/pause button)")
            let (_, playing) = coordinator.getCurrentInterpolatedTime()
            coordinator.sendLockScreenCommand(playing ? "pause" : "play")
            return .success
        }
        center.nextTrackCommand.addTarget { _ in
            os_log(.debug, log: mpccLogger, "🎛️ MPRC nextTrackCommand fired")
            coordinator.sendLockScreenCommand("next")
            return .success
        }
        center.previousTrackCommand.addTarget { _ in
            os_log(.debug, log: mpccLogger, "🎛️ MPRC previousTrackCommand fired")
            coordinator.sendLockScreenCommand("previous")
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { event in
            os_log(.debug, log: mpccLogger, "🎛️ MPRC changePlaybackPositionCommand fired")
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            coordinator.seek(toSeconds: positionEvent.positionTime)
            return .success
        }

        remoteCommandsRegistered = true
        os_log(.info, log: logger, "🎛️ Registered MPRemoteCommandCenter targets for tvOS")
    }

    private func unregisterRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
        remoteCommandsRegistered = false
    }
}

extension View {
    /// Siri Remote Play/Pause for the player chosen in the picker. A
    /// fullScreenCover and a `.searchable` screen do not pass the press on to
    /// the TabView, so each needs this itself.
    func playPauseTogglesChosenPlayer(_ coordinator: SlimProtoCoordinator) -> some View {
        onPlayPauseCommand {
            if ControlledPlayer.shared.isRemote {
                ControlledPlayer.shared.togglePlayPause()
            } else {
                coordinator.toggleLockScreenPlayPause()
            }
        }
    }
}

#Preview {
    ContentView()
}
