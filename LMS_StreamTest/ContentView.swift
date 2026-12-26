// File: ContentView.swift
// Enhanced with Material skin settings integration
import SwiftUI
import WebKit
import os.log
import UIKit
#if canImport(SafariServices)
import SafariServices  // iOS-only; absent on tvOS (which has no in-app browser)
#endif

struct ContentView: View {
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var audioManager: AudioManager  // ← FIXED: Remove .shared here
    @StateObject private var slimProtoCoordinator: SlimProtoCoordinator
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var hasConnected = false
    /// This view has seen the app without a finished setup.
    @State private var awaitingSetup = false
    @State private var showingSettings = false
    private let logger = OSLog(subsystem: "com.lmsstream", category: "ContentView")
    @State private var isAppInBackground = false
    /// When the first appear ran the cold-launch recovery check: the scene's
    /// willEnterForeground of the same launch must not run it again.
    @State private var coldLaunchCheckedAt: Date?
    @State private var hasLoadedInitially = false
    @State private var webView: WKWebView?
    @State private var hasConnectionError = false
    @State private var hasHandledError = false
    @State private var hasShownError = false
    @State private var previousActiveServer: SettingsManager.ServerType?
    @State private var coldLaunchRecoveryChecked = false
    // bd toz7: Material link restarts (see nudgeMaterial)
    @State private var slimProtoConnections = 0
    @State private var lastMaterialRestart: Date?
    // True top safe-area inset, captured by a normally-placed GeometryReader (below).
    // Drives reactive topPad injection in WebView.updateUIView: when this changes
    // (cold launch / CarPlay foreground 0→59, rotation), updateUIView re-injects.
    @State private var topInset: CGFloat = 0
    /// Playing downloaded copies while the server can't be reached (shows the offline banner).
    @State private var offlineStatus: SlimProtoCoordinator.OfflinePlaybackStatus?
    @State private var savedMusicOffer: SlimProtoCoordinator.SavedMusicOffer?
    @State private var offlinePlayer: SlimProtoCoordinator.OfflinePlayerState?
    @State private var showingOfflinePlayer = false
    @State private var materialPlayerID: String?   // last player Material reported (bd vdb6)
    /// Opening the app while offline opens the offline player (Material is
    /// frozen then); a network drop while the app is in use only shows the banner.
    @State private var openOfflinePlayerUntil: Date?
    private let offlinePoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    // bd f9r0: loading-screen watchdog (LoadingWatchdog) and state notes (Breadcrumbs)
    @State private var loadingSeconds = 0
    @State private var loadingRetried = false
    @State private var showLoadingEscape = false
    @State private var lastCrumbState = ""
    @State private var gaveUpLoadingAt: Date?
    private static let offlineBannerHeight: CGFloat = 30
    /// GH#75: hardware volume rocker → external player forwarding
    @StateObject private var volumeRocker = VolumeRockerForwarder()

    /// Detect if running as iPad app on Mac (no status bar, so ignore top safe area)
    private var isRunningOnMac: Bool {
        ProcessInfo.processInfo.isiOSAppOnMac
    }

    init() {
        os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"), "ContentView initializing with Material Settings Integration")

        // ✅ FIXED: Use the same singleton instance for EVERYTHING
        let audioMgr = AudioManager.shared
        self._audioManager = StateObject(wrappedValue: audioMgr)

        // ✅ CRITICAL: Reuse existing coordinator if one exists (from CarPlay or previous scene)
        // This prevents stopping/restarting playback when opening the app
        let coordinator: SlimProtoCoordinator
        if let existingCoordinator = audioMgr.slimClient {
            os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"), "♻️ Reusing existing SlimProtoCoordinator (from CarPlay or previous scene)")
            coordinator = existingCoordinator
        } else {
            os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"), "🆕 Creating new SlimProtoCoordinator")
            coordinator = SlimProtoCoordinator(audioManager: audioMgr)
            audioMgr.slimClient = coordinator
        }
        self._slimProtoCoordinator = StateObject(wrappedValue: coordinator)

        os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"), "✅ FIXED: Single AudioManager and SlimProtoCoordinator instances shared")
    }
    
    var body: some View {
        Group {
            if !settings.isConfigured {
                // Show onboarding flow for first-time users
                OnboardingFlow()
            } else {
                // Show main app interface for configured users
                mainAppView
            }
        }
        .onReceive(settings.$isConfigured) { isConfigured in
            guard isConfigured else {
                awaitingSetup = true
                return
            }
            // The publisher also delivers its current value when this view appears.
            let setupJustFinished = awaitingSetup
            awaitingSetup = false
            hasShownError = false  // Reset error flag
            leaveCantConnectScreen()
            // Setup just finished: on first run, or after Reset All Settings and
            // setup again. A connection that already exists (from before the
            // reset, or made at launch from the old settings) carries the old
            // server, name or player ID, so drop it and connect with the values
            // just entered. Keeping it left the player off the new server until
            // the next background/foreground cycle reconnected (bd t4o5).
            if setupJustFinished && (hasConnected || slimProtoCoordinator.isConnected) {
                os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"),
                       "🔄 Setup finished with a connection already up - reconnecting with the new settings")
                hasConnected = true   // mainAppView's onAppear must not start a second connect
                audioManager.setSlimClient(slimProtoCoordinator)
                slimProtoCoordinator.resetConnectionManager()
                Task {
                    // Drops the socket, waits half a second, connects with the
                    // settings as they are now (host, port, name, player ID).
                    await slimProtoCoordinator.restartConnection()
                }
            } else {
                connectToLMS()
            }
        }
        // ADD THE .sheet MODIFIER HERE (after .onReceive):
        .sheet(isPresented: $showingSettings, onDismiss: {
            // Reset error states when dismissing settings
            leaveCantConnectScreen()
            hasShownError = false
            hasHandledError = false
            loadError = nil

            // Reset All Settings: there is no server to reconnect to until setup
            // finishes (the isConfigured publisher above connects then). Without
            // this the empty host counted as a change and started a connection
            // to "" (bd t4o5).
            guard settings.isConfigured else {
                slimProtoCoordinator.disconnect()
                hasConnected = false
                return
            }

            // IMPROVED: Force update server settings and reconnect if ANY server setting changed
            let currentHost = settings.activeServerHost
            let currentWebPort = settings.activeServerWebPort
            let currentSlimPort = settings.activeServerSlimProtoPort

            // Check if any critical settings changed (including backup server changes)
            let hostChanged = currentHost != slimProtoCoordinator.lastKnownHost
            let portChanged = currentSlimPort != Int(slimProtoCoordinator.lastKnownPort)

            // The web port or http/https changed with the same host and
            // SlimProto port: the socket would stay, but the server's
            // identity is only asked (and offline copies only downloaded) on
            // a connection opened to the server Settings name (bd 92bz.3).
            let webChanged = slimProtoCoordinator.connectionIsToAnotherAddressThanSettings

            if hostChanged || portChanged || webChanged {
                os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"),
                       "🔄 Server settings changed - force updating and reconnecting (host: %{public}s, port: %d)",
                       currentHost, currentSlimPort)

                // Reset connection flag
                hasConnected = false

                // CRITICAL FIX: Disconnect first to clear stale state
                slimProtoCoordinator.disconnect()

                // CRITICAL FIX: Force update coordinator AND client with new settings
                slimProtoCoordinator.updateServerSettings(
                    host: currentHost,
                    port: UInt16(currentSlimPort)
                )

                // Also clear reconnection counter to prevent failover interference
                slimProtoCoordinator.resetConnectionManager()

                // Reconnect after a short delay
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.connectToLMS()
                }
            } else {
                os_log(.info, log: OSLog(subsystem: "com.lmsstream", category: "ContentView"),
                       "✅ No server changes detected - keeping existing connection")
            }
        }) {
            SettingsView()
                .environmentObject(slimProtoCoordinator)
        }

    }
    
    private var mainAppView: some View {
        ZStack {
            // Background that fills everything
            Color(red: 0.25, green: 0.25, blue: 0.25) // Dark gray like Material
                .ignoresSafeArea(.all)
            
            // Loading screen overlay that covers the entire view when loading.
            // Never over the can't-connect screen: there is no web view loading then,
            // and the loading screen would hide that screen's buttons (bd f9r0).
            // It appears at once and fades out over the page, which is fully there
            // below it (bd 92bz.35). Before, it went in one step and the WebView
            // faded in, with the gray background in view between the two.
            ZStack {
                if loadingScreenVisible {
                    lyrPlayLoadingScreen
                        .ignoresSafeArea(.all)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.5), value: loadingScreenVisible)
            .zIndex(1) // Ensure it appears above WebView
            
            // WebView - on iOS respects top safe area for status bar, on Mac ignores all safe areas
            if let url = URL(string: materialWebURL), !hasConnectionError {
                WebView(
                    url: url,
                    topInset: materialTopPad,
                    isLoading: $isLoading,
                    loadError: $loadError,
                    hasConnectionError: $hasConnectionError,
                    webViewReference: $webView,
                    onSettingsPressed: {
                        showingSettings = true
                    },
                    onMaterialPlayerChanged: { player in
                        // Refresh the JS channel alongside every report — the
                        // WebView reference may have been recreated (reload).
                        volumeRocker.webView = webView
                        volumeRocker.materialPlayerChanged(player)
                        // Material moves to its default player when the list
                        // refreshes after a reconnect; put LyrPlay back (bd vdb6).
                        let previous = materialPlayerID
                        materialPlayerID = player?.id
                        if MaterialPlayerRestore.shouldRestore(
                            previousID: previous, newID: player?.id, localID: settings.playerMACAddress,
                            reconnectedAgo: slimProtoCoordinator.connectedAt.map { Date().timeIntervalSince($0) },
                            playing: audioManager.getPlayerState() == "Playing") {
                            let name = player?.name ?? player?.id ?? "?"
                            webView?.evaluateJavaScript(MaterialPlayerRestore.restoreScript(localID: settings.playerMACAddress)) { result, _ in
                                if (result as? String) == "user" {
                                    os_log(.info, log: logger, "🔁 Material switched to %{public}s after the reconnect - the user chose it, left alone", name)
                                } else {
                                    os_log(.info, log: logger, "🔁 Material switched to %{public}s after the reconnect - selecting LyrPlay again (%{public}s)",
                                           name, (result as? String) ?? "?")
                                }
                            }
                        }
                    },
                    onMaterialConnectionChanged: { connected in
                        if connected {
                            os_log(.default, log: logger, "🌐 Material: connected to LMS")
                        } else {
                            os_log(.default, log: logger, "🌐 Material: lost its LMS connection")
                        }
                        // bd toz7: Material gave up while our own link is fine (its
                        // long-poll died with the old network path, or LMS went silent
                        // on it): restart Material's link, since it cannot itself.
                        guard !connected, slimProtoCoordinator.isConnected else { return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            nudgeMaterial(force: false, reason: "Material lost LMS while SlimProto is connected")
                        }
                    }
                )
                // WebView fills edge-to-edge; Material's topPad CSS var handles status bar spacing.
                // The real top inset comes from the ZStack-level GeometryReader (.background below),
                // NOT from here — a GeometryReader under .ignoresSafeArea reads 0. WebView reacts
                // to topInset changes in updateUIView (rotation, cold launch / CarPlay foreground).
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .opacity(isLoading ? 0 : 1) // Hidden while loading; the loading screen fades out over it
                .onChange(of: webView) { newWebView in
                    // Pass webView reference to coordinator for Material UI refresh
                    if let webView = newWebView {
                        slimProtoCoordinator.setWebView(webView)
                    }
                }
            } else {
                serverErrorView
            }
            
            // Error overlay (only show when there's an error)
            if loadError != nil {
                errorOverlay
            }

            if showsOfflineBanner {
                offlineBanner
                    .zIndex(2)
            }

            if showingOfflinePlayer, let player = offlinePlayer {
                OfflinePlayerView(
                    state: player,
                    onCommand: { slimProtoCoordinator.offlinePlayerCommand($0) },
                    onPlayTrack: { slimProtoCoordinator.playSavedTrackOffline(index: $0) },
                    onSettings: { showingSettings = true },
                    onClose: { showingOfflinePlayer = false })
                    .transition(.move(edge: .bottom))
                    .zIndex(3)
            }

        }
        // Capture the TRUE top safe-area inset. This GeometryReader is normally placed
        // (the ZStack respects the safe area), so safeAreaInsets.top reports the real
        // value (~59 portrait / 0 landscape / 0 on Mac). Seed on appear and track changes
        // so WebView.updateUIView re-injects topPad on rotation and on the cold-launch /
        // CarPlay foreground transition (where the WebView first loaded with a 0 inset).
        .background(
            GeometryReader { geometry in
                Color.clear
                    .onAppear { topInset = geometry.safeAreaInsets.top }
                    .onChange(of: geometry.safeAreaInsets.top) { topInset = $0 }
            }
        )
        .onAppear {
            // bd toz7: a connect that beat this view (CarPlay launched the process)
            // counts as the first, so the next one is treated as a reconnect.
            if slimProtoConnections == 0, slimProtoCoordinator.isConnected {
                slimProtoConnections = 1
            }
            // Cold-launch recovery: the app-wide willEnterForegroundNotification doesn't fire on
            // Not Running → Active, so cold launches after a process kill are checked here. Set the trigger
            // here on first appear when persisted state shows a long background + saved recovery data.
            // Only set if no other path (e.g., racing lock-screen play) already set a trigger.
            // A new process holds no stream, so LMS no longer has ours (even if
            // CarPlay launched the process and connected first): whenever there's a
            // saved position, restore it. A server already playing us skips it later.
            if !coldLaunchRecoveryChecked {
                coldLaunchRecoveryChecked = true
                // CarPlay can launch the process and connect this window in the
                // background, or the phone opens while CarPlay shows: neither is the
                // user opening LyrPlay on the phone (device log 2026-10-25). A later
                // phone open runs the check from the scene's willEnterForeground.
                // (Scene state read in onAppear, an action, not in body.)
                let scenes = UIApplication.shared.connectedScenes
                let phoneInForeground = scenes.contains {
                    $0.session.role == .windowApplication && $0.activationState != .background
                }
                let otherInForeground = scenes.contains {
                    $0.session.role != .windowApplication && PhoneOpenPolicy.isForeground($0.activationState)
                }
                os_log(.info, log: logger, "❄️ First appear: phone screen in foreground: %{public}s, another scene in foreground: %{public}s",
                       phoneInForeground ? "yes" : "no", otherInForeground ? "yes" : "no")
                if PhoneOpenPolicy.isColdPhoneOpen(phoneSceneInForeground: phoneInForeground,
                                                   anotherSceneInForeground: otherInForeground) {
                    coldLaunchCheckedAt = Date()
                    // Unless this process already holds a stream (CarPlay launched it and
                    // played): that session is live, and the warm-resume route handles it.
                    let localState = audioManager.getPlayerState()
                    if slimProtoCoordinator.pendingRecoveryTrigger == .none,
                       localState == "No Stream" || localState == "Stopped",
                       settings.enableAppOpenRecovery,
                       RecoveryStore.shared.hasPositionToRestore {
                        os_log(.info, log: logger, "❄️ Cold launch + recovery data → setting appOpen trigger")
                        slimProtoCoordinator.pendingRecoveryTrigger = .appOpen
                        if slimProtoCoordinator.isConnected {
                            slimProtoCoordinator.handlePendingRecovery()
                        }
                    }
                }
            }

            if !hasConnected && !hasConnectionError {
                connectToLMS()
            }
            // Only when the server is already out of reach: a drop in the next
            // seconds while Material is in use gets the banner, not the player.
            openOfflinePlayerUntil = slimProtoCoordinator.connectionIsLive ? nil : Date().addingTimeInterval(15)

            // App open recovery for warm resume is handled by the phone scene's
            // UIScene.willEnterForegroundNotification below; cold launches by the block above.
        }
        .onReceive(audioManager.audioPlayer.$currentStreamInfo) { _ in
            pushStreamInfoToWebView()
        }
        // The line shows the output rate, and a USB DAC changes rate after the
        // stream info is set: push again when the output info changes.
        .onReceive(audioManager.audioPlayer.$currentOutputInfo) { _ in
            pushStreamInfoToWebView()
        }
        .onReceive(offlinePoll) { _ in
            let status = isAppInBackground ? nil : slimProtoCoordinator.offlinePlaybackStatus
            if status != offlineStatus { offlineStatus = status }
            let offer = isAppInBackground ? nil : slimProtoCoordinator.savedMusicOffer
            if offer != savedMusicOffer { savedMusicOffer = offer }
            let player = isAppInBackground ? nil : slimProtoCoordinator.offlinePlayerState
            if player != offlinePlayer { offlinePlayer = player }
            if hasConnectionError && !showingSettings && slimProtoCoordinator.connectionIsLive
                && !(gaveUpLoadingAt.map { Date().timeIntervalSince($0) < LoadingWatchdog.retryAfterGiveUp } ?? false) {
                // Launched offline and the server is back: load Material (as closing Settings does).
                // Not right after the watchdog gave up: the can't-connect screen stays up
                // a while instead of flashing for a second (review, bd f9r0).
                os_log(.info, log: logger, "🌐 Server reachable again - loading Material")
                leaveCantConnectScreen()
                hasShownError = false
                hasHandledError = false
                loadError = nil
            }
            if player != nil && slimProtoCoordinator.offlinePlayerRequested {
                // Play Saved Music pressed (here, in Settings, or a debug hook).
                slimProtoCoordinator.offlinePlayerRequested = false
                showingOfflinePlayer = true
            }
            if player == nil {
                showingOfflinePlayer = false  // back online: Material again
            } else if let until = openOfflinePlayerUntil, Date() < until {
                openOfflinePlayerUntil = nil
                showingOfflinePlayer = true
            }
            tickLoadingWatchdog()
            noteStateChanges()
            #if DEBUG
            LayoutProbe.tick(webView: webView, reload: loadMaterialFresh) {
                ["server": "\(settings.activeServerHost):\(settings.activeServerWebPort)/\(settings.activeServerSlimProtoPort)",
                 "expectedTopPad": Int(materialTopPad), "topInset": Int(topInset),
                 "loading": loadingScreenVisible, "cantConnect": hasConnectionError,
                 "error": loadError ?? "", "fallbackSettings": settings.showFallbackSettingsButton,
                 "offlineBanner": showsOfflineBanner, "offlinePlayer": showingOfflinePlayer,
                 "settings": showingSettings]
            }
            #endif
        }
        .onReceive(audioManager.audioPlayer.$currentOutputInfo) { _ in
            pushStreamInfoToWebView()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            isAppInBackground = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            isAppInBackground = false
            openOfflinePlayerUntil = slimProtoCoordinator.connectionIsLive ? nil : Date().addingTimeInterval(15)

            // Warm-resume layout correction. The reactive updateUIView path only fires
            // when topInset CHANGES; a same-orientation warm resume keeps the inset, so we
            // still need this. Fixes the cached scrollView.contentSize "half-sized" bug
            // (viewport=1080 but body=535) and re-injects topPad (the old code never did).
            if let webView = webView {
                logWebViewViewport(webView, source: "foreground-before")
                recalcWebViewLayout(webView)
                // bd p2dj: use the GeometryReader inset, not UIWindow.safeAreaInsets. The
                // window can still report 0 during the foreground transition (seen with
                // CarPlay connected); injecting that put Material's toolbar under the
                // notch, and updateUIView never corrected it because topInset itself
                // hadn't changed.
                os_log(.info, log: webViewLayoutLog, "📐 topPad on foreground: %dpx (window reports %dpx)",
                       Int(materialTopPad), Int(webView.window?.safeAreaInsets.top ?? -1))
                injectTopPad(into: webView, top: Int(materialTopPad), source: "willEnterForeground")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    logWebViewViewport(webView, source: "foreground+1s")
                    verifyTopPad(in: webView, expected: Int(materialTopPad), source: "foreground+1s")
                }

                // Material's cometd link may have died while we were in the background.
                // Its own visibilitychange handler only asks for a new connect, which
                // throws while the dead one is still in flight (bd toz7): restart the
                // link ourselves when Material reports it lost.
                nudgeMaterial(force: false, reason: "foreground")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willEnterForegroundNotification)) { note in
            // The app-open recovery belongs to the PHONE screen coming forward,
            // not to the app leaving the background: in this multi-scene app a
            // CarPlay launch does that too (device log 2026-10-25: the silent
            // recovery ran with the phone in a pocket, and CarPlay Resume did nothing).
            guard let scene = note.object as? UIScene else { return }
            let otherForeground = PhoneOpenPolicy.anotherSceneInForeground(than: scene)
            os_log(.info, log: logger, "📱 Scene entering foreground: %{public}s (another scene in foreground: %{public}s)",
                   String(describing: scene.session.role.rawValue), otherForeground ? "yes" : "no")
            guard PhoneOpenPolicy.isPhoneOpen(sceneRole: scene.session.role, anotherSceneInForeground: otherForeground) else { return }
            // A cold launch posts this too: if the first appear just ran the
            // check, don't run it twice. (If this comes first, the trigger
            // guards in both checks keep it to one recovery.)
            if let checked = coldLaunchCheckedAt, Date().timeIntervalSince(checked) < 3 { return }
            appOpenRecoveryCheck()
        }
        .onReceive(NotificationCenter.default.publisher(for: .slimProtoDidConnect)) { _ in
            // bd toz7: whatever cut our SlimProto socket (a dead spot, a Wi-Fi ↔
            // cellular handover, a suspension) has likely orphaned Material's
            // long-poll too, and Material would not notice for 70 s. The first
            // connect is skipped: Material is still loading beside it.
            slimProtoConnections += 1
            guard slimProtoConnections > 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                nudgeMaterial(force: true, reason: "SlimProto reconnected")
            }
        }
        .onReceive(settings.$shouldReloadWebView) { shouldReload in
            print("🔄 shouldReloadWebView changed to: \(shouldReload)")
            if shouldReload {
                print("🔄 Attempting to reload WebView...")
                // Reset the trigger
                settings.shouldReloadWebView = false
                
                // Force WebView reload by updating the URL with a new timestamp
                if let webView = webView, let newURL = URL(string: materialWebURL) {
                    print("🔄 WebView found, reloading...")
                    webView.load(WebView.materialRequest(url: newURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData))
                    // This load is for the current server and login: updateUIView must
                    // not follow it with a cached one (a login read after unlock).
                    (webView.navigationDelegate as? WebView.Coordinator)?.requestedTarget = MaterialURL.target(of: newURL)
                    print("🔄 WebView reload requested")
                } else {
                    print("❌ WebView is nil!")
                }
            }
        }
        .onReceive(settings.$currentActiveServer) { newServer in
            // Track previous value and update at end of handler
            defer { previousActiveServer = newServer }

            // Skip first fire (initial subscription during view creation)
            guard let previous = previousActiveServer else {
                os_log(.debug, log: logger, "⏭️ Skipping initial currentActiveServer subscription (value: %{public}s)", newServer.displayName)
                return
            }

            // Skip if server didn't actually change
            guard previous != newServer else {
                os_log(.debug, log: logger, "⏭️ Skipping - currentActiveServer unchanged (still: %{public}s)", newServer.displayName)
                return
            }

            // Server actually changed - reconnect. The WebView loads the new server in
            // updateUIView: this runs before the property has changed, so
            // materialWebURL still names the old server here.
            os_log(.info, log: logger, "🔄 Active server changed: %{public}s → %{public}s",
                   previous.displayName, newServer.displayName)

            // Update SlimProto connection to new server
            slimProtoCoordinator.updateServerSettings(
                host: settings.activeServerHost,
                port: UInt16(settings.activeServerSlimProtoPort)
            )

            // Reconnect SlimProto to new server
            Task {
                await slimProtoCoordinator.restartConnection()
                os_log(.info, log: logger, "✅ SlimProto reconnected to: %{public}s:%d", settings.activeServerHost, settings.activeServerSlimProtoPort)
            }
        }
    }

    // MARK: - Helper Functions
    /// The app-open recovery check: the phone screen came forward (see the
    /// UIScene.willEnterForegroundNotification receiver).
    private func appOpenRecoveryCheck() {
        // bd 34l: t=0 pre-mute, synchronous. A stream that stalled during
        // suspension auto-resumes at full volume the moment the thawed socket
        // delivers data — inside the 0.5s window before the recovery check
        // below runs — and VOLDSP muting can't silence samples already in the
        // playback buffer. Instantly VOL-mute in-flight audio now; restored by
        // the skip branches below, recovery's settle paths, or a 10s ceiling.
        // Recovery is only needed when LMS has dropped our connection (it closes
        // a player it hasn't heard from for 15s; a suspended app can't answer).
        let connectionWasLive = slimProtoCoordinator.connectionIsLive
        // Offline playback owns the audio and the reconnect (review H3).
        let offlineOwns = slimProtoCoordinator.offlinePlaybackOwnsRecovery
        if settings.enableAppOpenRecovery, !offlineOwns,
           !slimProtoCoordinator.isRecoveryActive,  // an in-flight (lock-screen) recovery owns the audio
           !connectionWasLive,
           audioManager.getPlayerState() != "Playing" {
            os_log(.info, log: logger, "🔇 App Foreground: pre-muting in-flight audio (connection not live)")
            audioManager.preMuteForPossibleRecovery()
        }

        // App foreground recovery: Use backgrounding duration to determine if recovery needed
        // Wait 2 seconds to ensure connection is stable after foregrounding
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if slimProtoCoordinator.offlinePlaybackOwnsRecovery {
                os_log(.info, log: logger, "📱 App Foreground: offline playback owns recovery - skipping")
                return
            }
            // Skip recovery if already playing (background audio kept connection alive)
            let currentState = audioManager.getPlayerState()
            if currentState == "Playing" {
                os_log(.info, log: logger, "📱 App Foreground: Skipping recovery - already playing (state: %{public}s)", currentState)
                audioManager.cancelPreMute(reason: "already playing")
                return
            }

            // Check settings first: the pre-mute above only engaged with it on.
            guard settings.enableAppOpenRecovery else {
                os_log(.info, log: logger, "📱 App Foreground: Recovery disabled in settings - skipping")
                return
            }

            // Nothing saved to restore (never played, or already restored).
            // (Or one that waits for the server to say which LMS it is.)
            guard RecoveryStore.shared.hasPositionToRestore else {
                audioManager.cancelPreMute(reason: "no recovery data")
                return
            }

            // A lock-screen / CarPlay recovery already under way owns this.
            guard slimProtoCoordinator.pendingRecoveryTrigger == .none else {
                os_log(.info, log: logger, "📱 App Foreground: a recovery is already pending - leaving it")
                audioManager.cancelPreMute(reason: "recovery already pending")
                return
            }

            slimProtoCoordinator.decideResumeRoute { route in
                guard route == .recover else {
                    // LMS still has our paused stream: nothing to restore.
                    os_log(.info, log: logger, "📱 App Foreground: paused stream still on the server - no recovery needed")
                    audioManager.cancelPreMute(reason: "stream still on server")
                    return
                }
                // A lock-screen / CarPlay play is being decided: it owns this.
                guard slimProtoCoordinator.pendingRecoveryTrigger == .none,
                      !slimProtoCoordinator.remotePlayPending else { return }

                os_log(.error, log: logger, "[APP-RECOVERY] 🎯 APP OPEN RECOVERY TRIGGERED (connection live: %{public}s)",
                       connectionWasLive ? "yes" : "no")
                os_log(.error, log: logger, "[APP-RECOVERY] 📊 Audio format: %{public}s", settings.audioFormat.displayName)
                os_log(.error, log: logger, "[APP-RECOVERY] 📊 Current player state: %{public}s", audioManager.getPlayerState())

                // UNIFIED RECOVERY: Set trigger and let slimProtoDidConnect handle recovery (LMS_StreamTest-6lb)
                slimProtoCoordinator.pendingRecoveryTrigger = .appOpen

                if slimProtoCoordinator.connectionIsLive {
                    // Live connection, LMS just doesn't hold our stream: recover on it.
                    slimProtoCoordinator.handlePendingRecovery()
                } else {
                    // Reconnect - slimProtoDidConnect (or a kept socket) runs handlePendingRecovery().
                    // connect() replaces a quiet old socket (possible zombie).
                    slimProtoCoordinator.connect()
                }
            }
        }
    }

    private func getLyrPlayPlayerName() -> String {
        return settings.effectivePlayerName
    }

    // MARK: - Stream Info WebView Bridge
    private func pushStreamInfoToWebView() {
        guard let webView = webView else { return }

        // Clear stream text when no info available (between tracks, disconnected)
        guard let streamInfo = audioManager.audioPlayer.currentStreamInfo else {
            webView.evaluateJavaScript("window.lyrplayStreamText = null;", completionHandler: nil)
            return
        }

        // Sanitize format string for safe JS interpolation
        let safeFormat = streamInfo.format
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")

        // Use output device sample rate (actual hardware output) if available,
        // otherwise fall back to stream info sample rate
        let outputSampleRate = audioManager.audioPlayer.currentOutputInfo?.outputSampleRate ?? streamInfo.sampleRate
        // LMS-reported bitrate string (e.g. "850kbps"). Sanitize for JS interpolation.
        let safeBitrate = (streamInfo.bitrateText ?? "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")

        // LMS player IDs are lowercase MACs; the replacer only touches the tech
        // line while Material shows LyrPlay's own player.
        let playerID = settings.playerMACAddress.lowercased()

        // The replacer edits the nodes Vue owns (text node data / v-html
        // innerHTML) instead of replacing children, so Vue's later patches still
        // land in the visible DOM. When it backs off (other player selected,
        // LMS 9.2+ where Material shows transcoded info itself, no stream) it
        // puts Material's text back.
        let js = """
        (function() {
            var parts = [];
            parts.push('\(safeFormat)');
            parts.push('\(AudioPlayer.formatSampleRateKHz(outputSampleRate))kHz');
            if (\(streamInfo.isConvertedDSD ? "false" : "true")) parts.push('\(streamInfo.bitDepth)bit');
            if ('\(safeBitrate)'.length > 0) parts.push('\(safeBitrate)');
            window.lyrplayStreamText = parts.join(', ');
            window.lyrplayPlayerId = '\(playerID)';

            // Start polling replacer if not already running
            if (!window.lyrplayTechReplacer) {
                var shouldReplace = function() {
                    if (!window.lyrplayStreamText) return false;
                    // LMS 9.2+ reports transcoded tech info and Material (6.4.7+) shows it
                    if (typeof LMS_VERSION !== 'undefined' && LMS_VERSION >= 90200) return false;
                    if (typeof store === 'undefined' || !store.state || !store.state.player) return false;
                    return String(store.state.player.id).toLowerCase() === window.lyrplayPlayerId;
                };
                // Write `ours(current)` into node[prop], remembering Material's value
                var apply = function(node, prop, ours) {
                    var cur = node[prop];
                    var mark = node.__lyrplayTech;
                    var orig = (mark && cur === mark.ours) ? mark.orig : cur;
                    var target = ours(orig);
                    if (cur !== target) node[prop] = target;
                    node.__lyrplayTech = { orig: orig, ours: target, prop: prop };
                };
                var restore = function(node) {
                    var mark = node && node.__lyrplayTech;
                    if (!mark) return;
                    if (node[mark.prop] === mark.ours) node[mark.prop] = mark.orig;
                    delete node.__lyrplayTech;
                };
                window.lyrplayTechReplacer = setInterval(function() {
                    var active = shouldReplace();
                    var text = window.lyrplayStreamText;

                    // Mobile/full now playing view
                    var npTech = document.querySelector('.np-tech');
                    if (npTech) {
                        // Material 6.4.7+: tech info in its own v-html element, track count after it
                        var techObj = npTech.querySelector('obj.link-item');
                        // Older Material: one text node "tech • 3 of 6"
                        var textNode = techObj ? null : npTech.firstChild;
                        if (textNode && textNode.nodeType !== 3) textNode = null;
                        var node = techObj || textNode;
                        if (node && active) {
                            if (techObj) {
                                apply(techObj, 'innerHTML', function() { return text; });
                            } else {
                                apply(textNode, 'data', function(orig) {
                                    // Preserve track count (" • 11 of 16") if present
                                    var sepIdx = orig.indexOf(' \\u2022 ');
                                    return text + (sepIdx >= 0 ? orig.substring(sepIdx) : '');
                                });
                            }
                        } else {
                            restore(node);
                        }
                    }

                    // Desktop bar view: only the tech-info variant (has .ellipsis)
                    var npBar = document.querySelector('.np-bar-tech.ellipsis');
                    if (npBar) {
                        var barText = npBar.firstChild && npBar.firstChild.nodeType === 3 && npBar.childNodes.length === 1;
                        // Material 6.4.7+ renders it with v-html; older with a single text node
                        var barNode = barText ? npBar.firstChild : npBar;
                        var barProp = barText ? 'data' : 'innerHTML';
                        if (active) {
                            apply(barNode, barProp, function() { return text; });
                        } else {
                            restore(barNode);
                        }
                    }
                }, 1000);
            }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - Material Integration URL
    /// bd toz7: restart Material's cometd link to LMS when Material cannot
    /// (MaterialReconnect has the why). `force` false only acts when Material
    /// reports the link lost. At most one restart per 10 s: a flapping network
    /// reconnects SlimProto over and over, and each restart costs Material a
    /// handshake and a handful of requests.
    private func nudgeMaterial(force: Bool, reason: String) {
        guard let webView = webView else { return }
        if let last = lastMaterialRestart, Date().timeIntervalSince(last) < 10 { return }
        webView.evaluateJavaScript(MaterialReconnect.script(force: force)) { result, error in
            let outcome = (result as? String) ?? error.map { "error: \($0.localizedDescription)" } ?? "?"
            if outcome.hasPrefix("reconnected") {
                lastMaterialRestart = Date()
                os_log(.default, log: logger, "🌐 Material link restarted (%{public}s): %{public}s", reason, outcome)
            } else {
                os_log(.info, log: logger, "🌐 Material link check (%{public}s): %{public}s", reason, outcome)
            }
        }
    }

    private var materialWebURL: String {
        let baseURL = settings.webURL
        let settingsURL = "lmsstream://settings"

        let encodedSettingsURL = settingsURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? settingsURL

        // Add player parameter to show only LyrPlay when iOS Player Focus is enabled
        let playerName = settings.iOSPlayerFocus ? MaterialURL.queryValue(getLyrPlayPlayerName()) : ""

        // REMOVED: Cache busting timestamp - let browser cache Material skin static assets
        // Material skin handles data freshness via its own API calls

        // Material topPad: Material's own parameter for apps that draw under the status
        // bar. It extends the toolbar background into that area and keeps the controls
        // below it. Use the GeometryReader-captured inset, NOT UIWindow.safeAreaInsets:
        // reading the window inset during body evaluation makes UIKit query the hosting
        // controller's status-bar preference, re-entering the view graph mid-update
        // (AttributeGraph cycle) — the main screen then stops updating and stays on the
        // loading screen.
        // A cold launch loads without it (the inset is still 0 on the first body pass)
        // and reload() reuses the first address, so injectTopPad (didCommit, didFinish,
        // inset change, foreground) is what keeps it right; on Retry and server-switch
        // loads the parameter gives Material the value from the first script on.
        let topPad = Int(topInset)
        let topPadParam = topPad > 0 ? "&topPad=\(topPad)" : ""

        // Add Material skin query parameters:
        // - hide=mediaControls: Hides lock screen/notification settings (prevents Material web player from interfering with native iOS lock screen)
        //   NOTE: Material code checks for 'mediaControls' not 'notif' (ui-settings.js:506)
        // - appSettings: Custom iOS app settings integration
        // - player: Show only specified player when iOS Player Focus is enabled
        // - topPad: Extends Material toolbar background behind iOS status bar
        // - nativePlayer=w: Material posts MATERIAL-PLAYER messages to the mskNative
        //   handler on every player switch (GH#75 volume rocker). The VALUE must be
        //   the letter 'w' (WebKit) — Material's parser maps w→3, c→2, anything
        //   else→1 (Android NativeReceiver, which silently no-ops in WKWebView).
        //   Verified against Material 6.4.2's served bundle. Must be in BOTH
        //   branches; in Player Focus mode only LyrPlay is visible so the rocker
        //   feature is intentionally inert there.
        // - nativeConnectionStatus=w: Material posts MATERIAL-CONNETIONSTATUS (its
        //   spelling) to the same handler whenever its cometd link to LMS comes or
        //   goes (bd toz7: we restart that link when Material cannot).
        if settings.iOSPlayerFocus {
            return "\(baseURL)?player=\(playerName)&single&hide=mediaControls&nativePlayer=w&nativeConnectionStatus=w\(topPadParam)&appSettings=\(encodedSettingsURL)"
        } else {
            return "\(baseURL)?hide=mediaControls&nativePlayer=w&nativeConnectionStatus=w\(topPadParam)&appSettings=\(encodedSettingsURL)"
        }
    }

    
    private var serverErrorView: some View {
        VStack(spacing: 20) {
            Image(systemName: errorIcon)
                .font(.largeTitle)
                .foregroundColor(errorColor)

            Text(errorTitle)
                .font(.headline)
                .foregroundColor(.red)

            Text("Server: \(settings.activeServerHost)")
                .font(.body)
                .foregroundColor(.white)

            Text(errorMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if let offline = offlineStatus {
                // No server, but the downloaded copies are playing (or paused).
                // A button, like the banner over Material: once a copy plays the
                // Play Saved Music offer is gone, and this is the only way back
                // to the offline player from here (bd gqyn, forum #815).
                Button {
                    withAnimation { showingOfflinePlayer = true }
                } label: {
                    VStack(spacing: 4) {
                        Label(offline.isPaused ? "Offline · paused" : "Playing saved music", systemImage: "wifi.slash")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.orange)
                        Text(offline.artist.isEmpty ? offline.title : "\(offline.title) · \(offline.artist)")
                            .font(.caption)
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text(offline.minutesLeft < 1 ? "under 1 min left" : "\(offline.minutesLeft) min left")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Label("Open Player", systemImage: "chevron.up")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.orange)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the offline player")
            } else if let offer = savedMusicOffer {
                Button("Play Saved Music · \(offer.minutesLeft) min") {
                    slimProtoCoordinator.playSavedMusicOffline()
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.horizontal, 40)
            }

            Button("Open Settings") {
                showingSettings = true
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.horizontal, 40)
        }
        .padding()
    }

    // Error message helpers for serverErrorView
    private var errorIcon: String {
        if let error = loadError, error.contains("Authentication") {
            return "lock.shield"
        }
        return "exclamationmark.triangle"
    }

    private var errorColor: Color {
        if let error = loadError, error.contains("Authentication") {
            return .red
        }
        return .orange
    }

    private var errorTitle: String {
        if let error = loadError {
            if error.contains("Authentication") {
                return "Authentication Required"
            } else if error.contains("Cannot find") {
                return "Server Not Found"
            }
        }
        return "Connection Error"
    }

    private var errorMessage: String {
        if let error = loadError {
            if error.contains("Authentication") {
                return "Please check your username and password in settings. Most LMS servers don't require authentication."
            } else if error.contains("Cannot find") {
                return "Cannot reach the server. Check your server address and network connection."
            }
        }
        return "Check your server configuration and network connection."
    }
    
    // MARK: - Loading watchdog (bd f9r0)

    private var loadingScreenVisible: Bool { isLoading && !hasConnectionError }

    /// Leave the can't-connect screen. When that brings a new web view, it loads
    /// behind the loading screen (as at launch) so the watchdog covers it; before,
    /// it loaded in the open with nothing watching (review, bd f9r0).
    private func leaveCantConnectScreen() {
        if hasConnectionError {
            isLoading = true
            Breadcrumbs.note("leaving can't-connect screen: new web view")
        }
        hasConnectionError = false
    }

    /// Once a second (offlinePoll). Counts seconds the loading screen is in front
    /// of the user; LoadingWatchdog decides. Scene state is read here, in an
    /// action, never in body (the 1.7.9 AttributeGraph hang).
    private func tickLoadingWatchdog() {
        guard loadingScreenVisible else {
            if loadingSeconds != 0 || loadingRetried || showLoadingEscape {
                loadingSeconds = 0
                loadingRetried = false
                showLoadingEscape = false
            }
            return
        }
        let phoneActive = UIApplication.shared.connectedScenes.contains {
            $0.session.role == .windowApplication && $0.activationState == .foregroundActive
        }
        // Not under Settings either (opened from the loading screen): its sheet is the screen then.
        guard phoneActive, !showingSettings else { return }
        loadingSeconds += 1
        // No web view yet = one is being built (its load starts with it). The count
        // runs on across rebuilds, so 60 s bounds the whole wait, not each try.
        let busy = webView?.isLoading ?? true
        switch LoadingWatchdog.action(seconds: loadingSeconds, webViewBusy: busy,
                                      retried: loadingRetried, escapeShown: showLoadingEscape) {
        case .none:
            break
        case .showEscape:
            showLoadingEscape = true
            Breadcrumbs.note("loading screen \(loadingSeconds)s: showing Retry/Settings")
        case .freshLoad:
            loadingRetried = true
            os_log(.error, log: logger, "⏱️ Loading screen up %ds with no load in flight - loading Material again", loadingSeconds)
            Breadcrumbs.note("loading screen \(loadingSeconds)s, web view idle: fresh load")
            loadMaterialFresh()
        case .giveUp:
            os_log(.error, log: logger, "⏱️ Loading screen up %ds - showing the can't-connect screen", loadingSeconds)
            Breadcrumbs.note("loading screen \(loadingSeconds)s: giving up")
            giveUpLoading()
        }
    }

    private func retryLoading() {
        Breadcrumbs.note("loading screen: Retry pressed")
        loadingSeconds = 0
        loadingRetried = false
        showLoadingEscape = false
        if webView == nil {
            giveUpLoading()  // nothing to load into: the can't-connect screen rebuilds it
        } else {
            loadMaterialFresh()
        }
    }

    private func loadMaterialFresh() {
        // No stopLoading(): load() replaces a navigation in flight by itself.
        guard let webView, let url = URL(string: materialWebURL) else { return }
        webView.load(WebView.materialRequest(url: url))
    }

    /// Show the can't-connect screen (its buttons, the saved-music offer). When the
    /// server answers, offlinePoll builds a new web view as for any failed load.
    private func giveUpLoading() {
        webView?.stopLoading()
        gaveUpLoadingAt = Date()
        isLoading = false
        loadError = "Material did not load. Check the connection, or open Settings."
        hasConnectionError = true
    }

    /// One line per change of the screen and connection state, kept across a
    /// force-quit (Breadcrumbs).
    private func noteStateChanges() {
        let state = "loading=\(loadingScreenVisible ? 1 : 0) cantConnect=\(hasConnectionError ? 1 : 0) "
            + "error=\(loadError == nil ? 0 : 1) offlinePlayer=\(showingOfflinePlayer ? 1 : 0) "
            + "settings=\(showingSettings ? 1 : 0) background=\(isAppInBackground ? 1 : 0) "
            + "webview=\(webView == nil ? 0 : 1) connected=\(slimProtoCoordinator.isConnected ? 1 : 0) "
            + "live=\(slimProtoCoordinator.connectionIsLive ? 1 : 0) "
            + "savedMusic=\(slimProtoCoordinator.offlinePlaybackOwnsRecovery ? 1 : 0)"
        guard state != lastCrumbState else { return }
        lastCrumbState = state
        Breadcrumbs.note(state)
    }

    // MARK: - LyrPlay Loading Screen
    private var lyrPlayLoadingScreen: some View {
        ZStack {
            // Dark background matching Material skin - fills entire screen
            LinearGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.12, green: 0.12, blue: 0.12), // Darker top
                    Color(red: 0.20, green: 0.20, blue: 0.20), // Slightly lighter middle  
                    Color(red: 0.15, green: 0.15, blue: 0.15)  // Dark bottom
                ]),
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea(.all) // Ensure it fills the entire screen including safe areas
            
            VStack(spacing: 40) {
                Spacer()
                
                // LyrPlay PNG Logo - Transparent background, inverted black to white
                Image("lyrplay-logo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 300) // Reduced from 400 to 300
                    .colorInvert() // Convert black logo to white for dark background
                    .scaleEffect(isLoading ? 1.03 : 1.0)
                    .animation(
                        .easeInOut(duration: 2.5).repeatForever(autoreverses: true),
                        value: isLoading
                    )
                
                Spacer()
                
                // Loading indicator and status
                VStack(spacing: 16) {
                    // Elegant progress indicator
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white.opacity(0.9)))
                        .scaleEffect(1.2)
                    
                    // Loading text with animation
                    HStack(spacing: 8) {
                        Text("Loading Material Interface")
                            .font(.system(size: 20, weight: .light))
                            .foregroundColor(.white.opacity(0.9))
                        
                        // Animated dots
                        HStack(spacing: 2) {
                            ForEach(0..<3) { index in
                                Circle()
                                    .fill(.white.opacity(0.6))
                                    .frame(width: 4, height: 4)
                                    .scaleEffect(isLoading ? 1.0 : 0.5)
                                    .animation(
                                        .easeInOut(duration: 0.6)
                                        .repeatForever(autoreverses: true)
                                        .delay(Double(index) * 0.2),
                                        value: isLoading
                                    )
                            }
                        }
                    }

                    // A way out when Material doesn't arrive (bd f9r0).
                    if showLoadingEscape {
                        HStack(spacing: 16) {
                            Button("Retry") { retryLoading() }
                            Button("Settings") { showingSettings = true }
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .padding(.top, 8)
                    }
                }
                
                Spacer()
                    .frame(height: 80) // Space for home indicator
            }
            .padding(.horizontal, 40)
        }
    }
    
    // MARK: - Error Overlay (Separate from loading screen)
    /// Material's top padding: the status bar, plus room for the offline banner.
    private var materialTopPad: CGFloat {
        topInset + (showsOfflineBanner ? Self.offlineBannerHeight : 0)
    }

    private var showsOfflineBanner: Bool {
        // Not over the can't-connect screen: it shows the offer itself (review L7).
        (offlineStatus != nil || savedMusicOffer != nil) && !isLoading && loadError == nil && !hasConnectionError
    }

    private var offlineBannerText: (main: String, detail: String) {
        if let offline = offlineStatus {
            let left = offline.minutesLeft < 1 ? "under 1 min" : "\(offline.minutesLeft) min"
            return (offline.isPaused ? "Offline · paused" : "Offline · playing saved music", "· \(left) left")
        }
        // Paused (or stopped) and the server unreachable: the copies can take over.
        return ("Offline · saved music ready", "· \(savedMusicOffer?.minutesLeft ?? 0) min")
    }

    /// Material can't reach the server and freezes, but the music goes on from
    /// downloaded copies: say so, and open the offline player.
    private var offlineBanner: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation { showingOfflinePlayer = true }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.slash")
                    Text(offlineBannerText.main)
                        .fontWeight(.semibold)
                    Text(offlineBannerText.detail)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .font(.footnote)
                .foregroundColor(.black)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
                .frame(height: Self.offlineBannerHeight)
                .background(Color.orange)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the offline player")
            .padding(.top, topInset)
            Spacer()
        }
        .ignoresSafeArea(.container, edges: .top)
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.25), value: offlineStatus?.isPaused)
    }

    private var errorOverlay: some View {
        VStack {
            Spacer()
            
            if let error = loadError, !hasHandledError {
                VStack(spacing: 12) {
                    HStack {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundColor(.red)
                            .font(.title2)
                        Text(error)
                            .font(.body)
                            .foregroundColor(.white)
                            .lineLimit(3)
                            .multilineTextAlignment(.center)
                    }
                    
                    Button("Check Settings") {
                        showingSettings = true
                    }
                    .buttonStyle(.bordered)
                    .foregroundColor(.blue)
                }
                .padding(.vertical, 20)
                .padding(.horizontal, 24)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(.black.opacity(0.85))
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(.white.opacity(0.2), lineWidth: 1)
                        )
                )
                .onAppear {
                    // Only handle the error ONCE
                    hasHandledError = true
                    hasConnectionError = true
                    
                    // Auto-show settings after 10 seconds, but not while the app
                    // is in the background: the user would come back to Settings
                    // instead of the error. The Check Settings button stays.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                        if self.loadError != nil && !self.showingSettings && !self.showingOfflinePlayer
                            && !self.isAppInBackground {
                            self.showingSettings = true
                        }
                    }
                }
            }
            
            Spacer()
                .frame(height: 50) // Account for home indicator
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(loadError != nil) // Allow touches only when there's an error
    }

    private func connectToLMS() {
        guard !hasConnected else { return }

        os_log(.info, log: logger, "Connecting to LMS server with Material Integration: %{public}s", settings.activeServerHost)

        audioManager.setSlimClient(slimProtoCoordinator)

        // Update coordinator with current settings
        slimProtoCoordinator.updateServerSettings(
            host: settings.activeServerHost,
            port: UInt16(settings.activeServerSlimProtoPort)
        )

        // Only connect if not already connected (e.g., when reusing coordinator from CarPlay)
        if !slimProtoCoordinator.isConnected {
            os_log(.info, log: logger, "📡 Initiating new connection to LMS")
            slimProtoCoordinator.connect()
        } else {
            os_log(.info, log: logger, "✅ Already connected - skipping reconnection")
        }
        hasConnected = true
    }
    

}


// MARK: - Shared WebView layout helpers
// Single source of truth for the two operations that keep Material correctly
// sized: topPad injection (status-bar spacing) and full layout recalculation
// (cached viewport / scrollView.contentSize). Called from load callbacks
// (didCommit/didFinish), the reactive updateUIView path (inset change),
// and willEnterForeground (warm resume). See LMS_StreamTest CarPlay mis-sizing fix.
private let webViewLayoutLog = OSLog(subsystem: "com.lmsstream", category: "WebViewLayout")

/// Tell Material to extend its toolbar background behind the iOS status bar while
/// keeping interactive elements below it, via the --top-pad CSS var + queryParams.
private func injectTopPad(into webView: WKWebView, top: Int, source: String) {
    let script = """
    (function() {
        document.documentElement.style.setProperty('--top-pad', '\(top)px');
        if (typeof queryParams !== 'undefined') { queryParams.topPad = \(top); }
        console.log('LyrPlay: Set topPad to \(top)px via \(source)');
    })();
    """
    webView.evaluateJavaScript(script, completionHandler: nil)
}

/// Diagnostic only (bd LMS_StreamTest-8a3z): log whether Material's viewport
/// matches the WKWebView. The "gray bottom half" bug shows the view's own gray
/// background below the page — i.e. innerHeight stuck shorter than bounds.
/// Mismatches log at .error so they survive into Copy Diagnostic Log.
private func logWebViewViewport(_ webView: WKWebView, source: String) {
    let bounds = webView.bounds
    let sv = webView.scrollView
    let native = String(format: "bounds=%.0fx%.0f contentSize=%.0fx%.0f adjInset(t%.0f b%.0f) window=%@",
                        bounds.width, bounds.height, sv.contentSize.width, sv.contentSize.height,
                        sv.adjustedContentInset.top, sv.adjustedContentInset.bottom,
                        webView.window == nil ? "nil" : "ok")
    let script = """
    [window.innerWidth, window.innerHeight,
     window.visualViewport ? window.visualViewport.height : -1,
     document.documentElement ? document.documentElement.clientHeight : -1,
     document.body ? document.body.scrollHeight : -1]
    """
    webView.evaluateJavaScript(script) { result, error in
        guard let v = result as? [Double], v.count == 5 else {
            os_log(.error, log: webViewLayoutLog, "📐 VIEWPORT (%{public}s): %{public}s js=unavailable (%{public}s)",
                   source, native, error?.localizedDescription ?? "no result")
            return
        }
        let page = String(format: "inner=%.0fx%.0f visual=%.0f client=%.0f body=%.0f", v[0], v[1], v[2], v[3], v[4])
        if abs(v[1] - Double(bounds.height)) > 2 {
            os_log(.error, log: webViewLayoutLog, "📐 VIEWPORT MISMATCH (%{public}s): %{public}s %{public}s",
                   source, native, page)
        } else {
            os_log(.info, log: webViewLayoutLog, "📐 Viewport OK (%{public}s): %{public}s %{public}s",
                   source, native, page)
        }
    }
}

/// Read Material's `--top-pad` back and re-inject if it doesn't match `expected`
/// (bd p2dj). Logs either way, so Copy Diagnostic Log shows the value in effect.
private func verifyTopPad(in webView: WKWebView, expected: Int, source: String) {
    let readScript = "getComputedStyle(document.documentElement).getPropertyValue('--top-pad').trim();"
    webView.evaluateJavaScript(readScript) { result, _ in
        let current = (result as? String) ?? ""
        if current != "\(expected)px" {
            os_log(.error, log: webViewLayoutLog, "📐 topPad drifted (%{public}s): was '%{public}s', expected %dpx — re-injecting",
                   source, current, expected)
            injectTopPad(into: webView, top: expected, source: "\(source)-verify")
        } else {
            os_log(.info, log: webViewLayoutLog, "📐 topPad OK (%{public}s): %{public}s", source, current)
        }
    }
}

/// Force WKWebView + Material to recalculate layout after a viewport/inset change
/// (background→foreground, cold launch, rotation). Fixes the cached
/// scrollView.contentSize "half-sized" bug and Material's CSS layout.
private func recalcWebViewLayout(_ webView: WKWebView) {
    // Step 1: native UIView layout pass.
    webView.setNeedsLayout()
    webView.layoutIfNeeded()

    // Step 2: nudge the scrollView so WKWebView recomputes contentSize
    // (it caches contentSize against the initial viewport — stale after resume).
    let scrollView = webView.scrollView
    let oldOffset = scrollView.contentOffset
    scrollView.setContentOffset(CGPoint(x: oldOffset.x + 1, y: oldOffset.y), animated: false)
    scrollView.setContentOffset(oldOffset, animated: false)

    // Step 3: let Material catch up on a size change it missed in the background.
    // Its own resize handler (main.js) re-reads the window size, updates --vh and
    // runs checkLayout(), and does nothing when the size is the one it last saw.
    // Before bd hpqx this also called checkLayout() and $forceUpdate(), set --vh,
    // sent 'orientationchange' (Material has no listener) and a second resize.
    webView.evaluateJavaScript("window.dispatchEvent(new Event('resize'));") { _, error in
        if let error = error {
            os_log(.error, log: webViewLayoutLog, "❌ Material layout recalculation failed: %{public}s", error.localizedDescription)
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    /// True top safe-area inset from ContentView. When this changes, updateUIView
    /// re-injects topPad + recalculates layout (rotation, cold-launch/CarPlay foreground).
    let topInset: CGFloat
    @Binding var isLoading: Bool
    @Binding var loadError: String?
    @Binding var hasConnectionError: Bool
    @Binding var webViewReference: WKWebView?
    let onSettingsPressed: () -> Void
    /// GH#75: Material's selected player changed (nil = unknown — reload/process kill).
    let onMaterialPlayerChanged: (MaterialPlayerMessage?) -> Void
    /// bd toz7: Material's cometd link to LMS came (true) or went (false).
    let onMaterialConnectionChanged: (Bool) -> Void

    private let logger = OSLog(subsystem: "com.lmsstream", category: "WebView")
    
    func makeUIView(context: Context) -> WKWebView {
        // Mask credentials in URL for logging (security)
        let maskedURL = url.absoluteString.maskingURLCredentials
        os_log(.info, log: logger, "Creating WKWebView with Material Integration for URL: %{public}s", maskedURL)
        
        
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        
        // Script message handlers (the lmsstream:// settings link is caught in decidePolicyFor)
        let contentController = WKUserContentController()
        // GH#75: Material's native bridge — receives MATERIAL-PLAYER messages
        // when loaded with nativePlayer=3 (lms-material utils.js emitNative dest 3)
        contentController.add(context.coordinator, name: "mskNative")
        // Tells a player the user chose from Material's own switch to its
        // default player, so only the second is undone after a reconnect.
        contentController.addUserScript(WKUserScript(source: MaterialPlayerRestore.watchScript,
                                                     injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        configuration.userContentController = contentController
        
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        // Leave edge swipes to Material. WebKit can reveal an older page behind Home.
        webView.allowsBackForwardNavigationGestures = false
        
        // Set background color to match LMS skin - CRITICAL: Set BEFORE loading
        webView.backgroundColor = UIColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1.0)
        webView.scrollView.backgroundColor = UIColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1.0)
        webView.isOpaque = false
        
        // ADD THESE CRITICAL LINES:
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        
        // Store reference for external access
        DispatchQueue.main.async {
            webViewReference = webView
        }

        // Let WKWebView use its own internal cache (WKWebsiteDataStore).
        // Previously checked URLCache.shared which is a URLSession cache — WKWebView
        // doesn't use it, so the check always returned false and forced network loads.
        // .useProtocolCachePolicy respects HTTP cache headers (ETag, Cache-Control),
        // giving instant loads when cached and fresh fetches when stale.
        os_log(.info, log: logger, "Loading Material interface with protocol cache policy")
        webView.load(Self.materialRequest(url: url))
        Breadcrumbs.note("webview created, loading Material")

        os_log(.info, log: logger, "WKWebView load request started with Material appSettings integration")
        return webView
    }

    /// Every Material page load: the 15 s timeout (a dead link fails instead of
    /// hanging) and the login header. Server switch and reload used a bare request
    /// before (60 s, no login) (bd f9r0).
    static func materialRequest(url: URL, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        request.timeoutInterval = 15.0
        if let authHeader = SettingsManager.shared.generateAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// The WebView left the screen (the can't-connect screen replaced it). Shut the
    /// old WKWebView down: it was kept alive by the stored reference and by its
    /// script handlers, and its callbacks kept writing to the loading and error
    /// state. A content-process kill hours later put the loading screen over the
    /// can't-connect screen with nothing left to take it down (bd f9r0).
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.configuration.userContentController.removeAllScriptMessageHandlers()
        Breadcrumbs.note("webview dismantled")
        let reference = coordinator.parent.$webViewReference
        DispatchQueue.main.async {
            if reference.wrappedValue === uiView { reference.wrappedValue = nil }
        }
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Callbacks use the current URL and bindings (a fresh load after a server switch).
        context.coordinator.parent = self
        // FIX (LMS_StreamTest-nzk): Force layout update on iPad after app minimize/restore
        // Without this, WebView can become horizontally compressed on iOS 26
        uiView.setNeedsLayout()
        uiView.layoutIfNeeded()

        // Reactive topPad + layout correction. SwiftUI re-invokes updateUIView (after
        // layout) whenever topInset changes — this is what fixes the CarPlay/cold-launch
        // case where the WebView first loaded with a 0 inset and willEnterForeground
        // never fired. Keyed on lastInjectedTopInset so we only re-inject on real change.
        if topInset != context.coordinator.lastInjectedTopInset {
            context.coordinator.lastInjectedTopInset = topInset
            injectTopPad(into: uiView, top: Int(topInset), source: "updateUIView(inset)")
            recalcWebViewLayout(uiView)
        }

        // The server or its login changed (switch, failover, or edited): load it.
        // Another server loads with the normal cache policy: WebKit revalidates the
        // page as its cache headers say, and Material's files carry its version in
        // their address, so an update is normally picked up. Another login on the
        // same server ignores the cache (MaterialURL.Reload).
        let coordinator = context.coordinator
        let target = MaterialURL.target(of: url)
        let reload = MaterialURL.reload(loaded: coordinator.requestedTarget, wanted: target)
        if reload != .none {
            coordinator.requestedTarget = target
            os_log(.info, log: logger, "Server or login changed - loading Material from %{public}s", target.server)
            // Behind the loading screen, as at launch: the old server's page is not
            // left in use while this one loads, and the first-render watch
            // (didCommit) has a loading screen to take down. Queued before any
            // callback of this load; not set here, inside a view update.
            DispatchQueue.main.async {
                guard !coordinator.isDismantled else { return }
                coordinator.parent.isLoading = true
            }
            uiView.load(Self.materialRequest(url: url, cachePolicy: reload == .ignoringCache
                                             ? .reloadIgnoringLocalAndRemoteCacheData : .useProtocolCachePolicy))
        }
    }
    
    
    
    func makeCoordinator() -> Coordinator {
        os_log(.info, log: logger, "Creating WebView Coordinator with Material integration")
        return Coordinator(self)
    }
    
    
    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKUIDelegate {
        var parent: WebView
        /// Last top inset we injected via updateUIView. -1 sentinel so the first real
        /// value (including 0) always injects once. Prevents redundant JS on every
        /// updateUIView call (which SwiftUI fires for many unrelated reasons).
        var lastInjectedTopInset: CGFloat = -1
        /// What Material was last asked to load (server and login). Not uiView.url:
        /// WebKit rewrites that, so deciding loads by it could load forever.
        var requestedTarget: MaterialURL.Target
        /// The server of the page WebKit last committed; nil before the first.
        /// It trails requestedTarget while a load is on its way, and stays behind
        /// when that load never commits (content process ended, load failed).
        var committedServer: String?
        /// Set by dismantleUIView: this web view is off screen for good (bd f9r0).
        var isDismantled = false
        private let logger = OSLog(subsystem: "com.lmsstream", category: "WebViewCoordinator")

        /// topPad for page-load injection: the GeometryReader inset updateUIView last
        /// applied, not UIWindow.safeAreaInsets. When CarPlay launches the app, Material
        /// loads while the phone scene is in the background and the window reports 0;
        /// injecting that put the toolbar under the Dynamic Island, and updateUIView
        /// never corrected it because topInset hadn't changed (2026-10-13, build 12).
        /// Window inset only before updateUIView has run (same fix as p2dj).
        private func expectedTopPad(_ webView: WKWebView) -> Int {
            lastInjectedTopInset >= 0 ? Int(lastInjectedTopInset) : Int(webView.window?.safeAreaInsets.top ?? 0)
        }
        
        init(_ parent: WebView) {
            self.parent = parent
            self.requestedTarget = MaterialURL.target(of: parent.url)
            super.init()
            os_log(.info, log: logger, "Coordinator initialized")
        }

        // MARK: - Material's first render (bd 92bz.35)
        /// Names the page load being watched. Every new load raises it, which ends
        /// the watch on the page before.
        private var firstRenderWatch = 0

        /// Ask the page whether Material has drawn, every pollInterval from the
        /// commit until it has (or the page is not Material, or maxWait is up),
        /// then take the loading screen down. Ends by itself when a new load
        /// starts, the web view is dismantled, or the loading screen is already
        /// down (didFinish, a failure, or a reload made with the page in view).
        private func probeFirstRender(_ webView: WKWebView, watch: Int, committedAt: Date) {
            DispatchQueue.main.async { [weak self, weak webView] in
                guard let self, let webView, watch == self.firstRenderWatch, !self.isDismantled,
                      self.parent.isLoading else { return }
                webView.evaluateJavaScript(MaterialFirstRender.probeScript) { [weak self, weak webView] result, _ in
                    guard let self, let webView, watch == self.firstRenderWatch, !self.isDismantled,
                          self.parent.isLoading else { return }
                    let state = (result as? String).flatMap(MaterialFirstRender.PageState.init(rawValue:))
                    let elapsed = Date().timeIntervalSince(committedAt)
                    guard MaterialFirstRender.decide(state: state, elapsed: elapsed) == .showPage else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + MaterialFirstRender.pollInterval) { [weak self, weak webView] in
                            guard let webView else { return }
                            self?.probeFirstRender(webView, watch: watch, committedAt: committedAt)
                        }
                        return
                    }
                    os_log(.info, log: self.logger, "WebView: showing the page %.2fs after commit (%{public}s)",
                           elapsed, state?.rawValue ?? "no answer")
                    self.parent.isLoading = false
                }
            }
        }



        // MARK: - Messages from Material (mskNative)
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            os_log(.info, log: logger, "📱 Received message from Material: %{public}s", message.name)

            // GH#75: player-switch reports from Material's native bridge
            if message.name == "mskNative" {
                if let body = message.body as? String {
                    // bd toz7: the same bridge carries Material's link status; it
                    // must not reach the player parser (nil there = player unknown).
                    if let link = MaterialConnectionMessage.parse(body) {
                        DispatchQueue.main.async {
                            self.parent.onMaterialConnectionChanged(link.connected)
                        }
                        return
                    }
                    let player = MaterialPlayerMessage.parse(body)
                    DispatchQueue.main.async {
                        self.parent.onMaterialPlayerChanged(player)
                    }
                }
                return
            }

        }
        
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            os_log(.info, log: logger, "📡 WebView: Started loading Material interface")
            firstRenderWatch += 1  // the page being watched is on its way out
            DispatchQueue.main.async {
                guard !self.isDismantled else { return }  // bd f9r0
                self.parent.loadError = nil
                // GH#75: selected player is unknown until Material re-reports it
                self.parent.onMaterialPlayerChanged(nil)
            }
        }
        
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            // didCommit fires when the first byte of content arrives (HTML received).
            // The loading screen used to go here, so a slow connection would not wait
            // for didFinish (all sub-resources). But Material draws nothing until Vue
            // has mounted, so the user got the web view's plain gray background
            // instead, for seconds on a cold web view (bd 92bz.35). It now goes at
            // Material's first render, or after MaterialFirstRender.maxWait.
            os_log(.info, log: logger, "WebView committed - waiting for Material's first render")
            committedServer = webView.url.map(MaterialURL.server(of:))
            firstRenderWatch += 1
            probeFirstRender(webView, watch: firstRenderWatch, committedAt: Date())

            // Inject topPad early — on slow connections, didFinish may be minutes away.
            // The DOM exists at didCommit, so the CSS variable is set while the page is
            // still building. This prevents overlapping icons in the status bar area.
            injectTopPad(into: webView,
                         top: expectedTopPad(webView),
                         source: "didCommit")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            os_log(.info, log: logger, "Finished loading Material interface")

            // Skip injection for about:blank and non-Material pages
            guard let url = webView.url, url.absoluteString != "about:blank" else {
                os_log(.debug, log: logger, "⏭️ Skipping JS injection for non-Material page")
                return
            }

            // First, check if this is an error page (401 auth error, etc.)
            webView.evaluateJavaScript("document.title") { title, error in
                guard !self.isDismantled else { return }  // bd f9r0
                if let title = title as? String {
                    os_log(.debug, log: self.logger, "📄 Page title: %{public}s", title)

                    // Check if page indicates auth error
                    let titleLower = title.lowercased()
                    if titleLower.contains("401") || titleLower.contains("unauthorized") || titleLower.contains("authorization required") {
                        os_log(.error, log: self.logger, "🔐 Detected 401 error page in WebView - title: %{public}s", title)
                        DispatchQueue.main.async {
                            self.parent.isLoading = false
                            self.parent.loadError = "Authentication required - Please enter credentials in Settings"
                            self.parent.hasConnectionError = true
                            SettingsManager.shared.showFallbackSettingsButton = true
                        }
                        return
                    }
                }

                // If no error detected, proceed with normal Material setup

                // Inject topPad for status bar spacing. Also sets queryParams.topPad,
                // which exists only from here on (Material's scripts have run).
                // Always inject (even when 0) to correct a stale value from the address
                // (reload() reuses the first one) or a prior orientation.
                injectTopPad(into: webView,
                             top: self.expectedTopPad(webView),
                             source: "didFinish")

                // Material writes --top-pad once, in its root created() (main.js), from
                // the address; that is before didFinish, so nothing overwrites this
                // later and the 1 s re-check that stood here is gone (bd hpqx).

                // CRITICAL: Inject JavaScript to handle Material's appSettings integration
                let settingsHandlerScript = """
                (function() {
                    console.log('LyrPlay: Injecting Material settings handler...');

                    // Material's settings row is a plain link to the appSettings URL
                    // (navdrawer.js); decidePolicyFor catches it. A window.open hook
                    // that stood here until bd hpqx was never called for it.

                    // Name Material's appSettings row "LyrPlay Settings". The row shows
                    // TB_APP_SETTINGS.stitle, which Vue watches, and Material sets it
                    // back to its own word on every language change (navdrawer.js
                    // initItems), so set it now and again after each 'langChanged'.
                    // Our listener is added after Material's, so it runs after it.
                    var nameSettingsRow = function() {
                        if (typeof TB_APP_SETTINGS !== 'undefined') {
                            TB_APP_SETTINGS.stitle = 'LyrPlay Settings';
                            TB_APP_SETTINGS.title = 'LyrPlay Settings';
                        }
                    };
                    nameSettingsRow();
                    if (typeof bus !== 'undefined' && bus.$on) {
                        bus.$on('langChanged', nameSettingsRow);
                    }

                    console.log('LyrPlay: Material settings handler injected successfully');
                })();
                """

                webView.evaluateJavaScript(settingsHandlerScript) { result, error in
                    // An off-screen web view must not clear the can't-connect state (bd f9r0).
                    guard !self.isDismantled else { return }
                    if let error = error {
                        os_log(.error, log: self.logger, "❌ Failed to inject settings handler: %{public}s", error.localizedDescription)
                        // Enable fallback settings button and ensure loading is hidden
                        DispatchQueue.main.async {
                            SettingsManager.shared.showFallbackSettingsButton = true
                            self.parent.isLoading = false
                            os_log(.debug, log: self.logger, "❌ WebView: Setting isLoading = false (JS injection failed)")
                        }
                    } else {
                        os_log(.info, log: self.logger, "✅ Material settings handler injected successfully")
                        // Disable fallback settings button and ensure loading is hidden
                        DispatchQueue.main.async {
                            SettingsManager.shared.showFallbackSettingsButton = false
                            self.parent.isLoading = false
                            // Clear connection error state - WebView loaded successfully
                            self.parent.hasConnectionError = false
                            self.parent.loadError = nil
                            os_log(.debug, log: self.logger, "✅ WebView: Setting isLoading = false (JS injection success)")
                        }
                    }
                }
            }

        }
        
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // bd f9r0: reload() does nothing for a view that never committed a page
            // (it returns nil), and an off-screen view must not raise the loading
            // screen at all: either left it up with nothing to take it down.
            // The page it has may be the old server's: a switch's load that had not
            // committed died with the process, and reload() would bring the old
            // server's page back under a coordinator that thinks the new one is up.
            let recovery = ContentProcessRecovery.decide(dismantled: isDismantled,
                                                         hasPage: webView.backForwardList.currentItem != nil,
                                                         pageIsCurrentServer: committedServer == MaterialURL.server(of: parent.url))
            os_log(.error, log: logger, "WebView content process terminated by iOS - %{public}s",
                   String(describing: recovery))
            Breadcrumbs.note("webview content process ended -> \(recovery)")
            guard recovery != .ignore else { return }
            DispatchQueue.main.async {
                self.parent.isLoading = true
                // GH#75: JS state is gone — disengage the rocker until reload re-reports
                self.parent.onMaterialPlayerChanged(nil)
            }
            if recovery == .freshLoad || webView.reload() == nil {
                webView.load(WebView.materialRequest(url: parent.url))
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            os_log(.error, log: logger, "Failed to load Material interface: %{public}s", error.localizedDescription)
            // A load replaced by a newer one (Retry, server switch) is not a failure.
            if (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled { return }
            DispatchQueue.main.async {
                guard !self.isDismantled else { return }  // bd f9r0
                os_log(.debug, log: self.logger, "❌ WebView: Setting isLoading = false (didFail)")
                self.parent.isLoading = false
                self.parent.loadError = "Failed to load Material: \(error.localizedDescription)"
                // Enable fallback settings button on error
                SettingsManager.shared.showFallbackSettingsButton = true
            }
        }
        
        // MARK: - HTTP error responses (main frame)
        /// Set when we cancel a main-frame load for an HTTP error status, so the
        /// "frame load interrupted" failure WebKit reports next doesn't overwrite our message.
        private var cancelledForHTTPError = false

        // A 4xx/5xx main-frame response (e.g. a reverse proxy's "Client sent an HTTP request
        // to an HTTPS server") otherwise commits like a normal page: the loading screen clears
        // onto an error page with no Material UI and no route to Settings. Treat it as a
        // failed connection so the error overlay + Check Settings appear.
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard navigationResponse.isForMainFrame,
                  let httpResponse = navigationResponse.response as? HTTPURLResponse,
                  httpResponse.statusCode >= 400 else {
                decisionHandler(.allow)
                return
            }

            let status = httpResponse.statusCode
            os_log(.error, log: logger, "❌ Main frame HTTP %d - treating as connection failure", status)
            cancelledForHTTPError = true
            decisionHandler(.cancel)

            let message: String
            if status == 401 {
                message = "Authentication failed - Wrong username or password"
            } else if status == 400 && !SettingsManager.shared.activeServerWebUseHTTPS {
                message = "Server rejected the request (HTTP 400). If it requires HTTPS, turn on \"Use HTTPS\" in Server Config."
            } else {
                message = "Server returned HTTP \(status)"
            }

            DispatchQueue.main.async {
                guard !self.isDismantled else { return }  // bd f9r0
                self.parent.isLoading = false
                self.parent.loadError = message
                self.parent.hasConnectionError = true
                SettingsManager.shared.showFallbackSettingsButton = true
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            os_log(.error, log: logger, "Failed provisional navigation: %{public}s", error.localizedDescription)

            if cancelledForHTTPError {
                cancelledForHTTPError = false
                return
            }
            // A load replaced by a newer one (Retry, the watchdog, a server switch)
            // ends with "cancelled": not a connection failure (review, bd f9r0).
            if (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled {
                os_log(.info, log: logger, "Provisional navigation cancelled (replaced by a newer load)")
                return
            }

            // Detect HTTP authentication errors (401) and other HTTP failures
            var isAuthError = false
            var httpStatusCode: Int = 0

            if let urlError = error as? URLError {
                // Check for HTTP errors via underlying NSError
                if let underlyingError = urlError.userInfo[NSUnderlyingErrorKey] as? NSError {
                    if let httpResponse = underlyingError.userInfo["_kCFStreamErrorCodeKey"] as? Int {
                        httpStatusCode = httpResponse
                    }
                }
            }

            // NSURLErrorDomain with code -1012 is HTTP authentication failure
            // NSURLErrorDomain with code -1003 is cannot find host
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain {
                if nsError.code == -1012 {
                    isAuthError = true
                    os_log(.error, log: logger, "🔐 HTTP 401 Unauthorized - Authentication required")
                } else if nsError.code == -1003 {
                    os_log(.error, log: logger, "🌐 Cannot find host")
                }
            }

            DispatchQueue.main.async {
                guard !self.isDismantled else { return }  // bd f9r0
                os_log(.debug, log: self.logger, "❌ WebView: Setting isLoading = false (didFailProvisionalNavigation)")
                self.parent.isLoading = false

                // Set specific error messages based on error type
                if isAuthError {
                    self.parent.loadError = "Authentication failed - Wrong username or password"
                    self.parent.hasConnectionError = true
                } else {
                    self.parent.loadError = "Connection failed: \(error.localizedDescription)"
                    self.parent.hasConnectionError = true
                }

                // Enable fallback settings button on error
                SettingsManager.shared.showFallbackSettingsButton = true
            }
        }
        
        func webView(
            _ webView: WKWebView,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            LMSConnections.handleWebViewChallenge(
                settings: SettingsManager.shared,
                challenge: challenge,
                completionHandler: completionHandler
            )
        }

        // MARK: - Handle Direct URL Navigation (Alternative Method)
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            
            if let url = navigationAction.request.url {
                let urlString = url.absoluteString
                
                os_log(.info, log: logger, "🔍 Navigation decision for URL: %{public}s", urlString.maskingURLCredentials)
                
                // ONLY intercept our custom settings URL scheme
                if urlString.hasPrefix("lmsstream://settings") {
                    os_log(.info, log: logger, "✅ Intercepted Material settings URL: %{public}s", urlString.maskingURLCredentials)
                    
                    // Handle the settings navigation
                    DispatchQueue.main.async {
                        self.parent.onSettingsPressed()
                    }
                    
                    // Cancel the navigation
                    decisionHandler(.cancel)
                    return
                }
                
                // Check if this is a link to the same server (allow these to load in WebView)
                if let host = url.host {
                    let serverHost = SettingsManager.shared.serverHost
                    
                    // Allow navigation within the same LMS server
                    if host == serverHost || host.hasSuffix(".\(serverHost)") {
                        os_log(.info, log: logger, "✅ Allowing navigation within LMS server: %{public}s", urlString.maskingURLCredentials)
                        decisionHandler(.allow)
                        return
                    }
                    
                    // Allow localhost and local network addresses
                    if host.hasPrefix("192.168.") || host.hasPrefix("10.") || host.hasPrefix("172.") ||
                       host == "localhost" || host.hasSuffix(".local") {
                        os_log(.info, log: logger, "✅ Allowing local network navigation: %{public}s", urlString.maskingURLCredentials)
                        decisionHandler(.allow)
                        return
                    }
                }
                
                // For external links, open in an in-app Safari sheet on a user-initiated link click
                if navigationAction.navigationType == .linkActivated {
                    os_log(.info, log: logger, "🌐 Opening external link in in-app Safari sheet: %{public}s", urlString.maskingURLCredentials)

                    // In-app Safari sheet (keeps player controls one Done-tap away)
                    presentInAppBrowser(url, from: webView)

                    // Cancel the navigation in WebView
                    decisionHandler(.cancel)
                    return
                }
            }
            
            // Allow all other navigation (page loads, redirects, etc.)
            decisionHandler(.allow)
        }
        
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            
            if let url = navigationAction.request.url {
                let urlString = url.absoluteString
                os_log(.info, log: logger, "📄 Material requesting iframe/popup for: %{public}s", urlString.maskingURLCredentials)
                
                // Check if this is a server administration page (like server.log)
                if let host = url.host {
                    let serverHost = SettingsManager.shared.serverHost
                    
                    // If it's from our LMS server, load it in the main WebView
                    if host == serverHost || host.hasSuffix(".\(serverHost)") {
                        os_log(.info, log: logger, "✅ Loading LMS admin page in main WebView: %{public}s", urlString.maskingURLCredentials)
                        
                        // Load the URL in the main WebView instead of creating a new one
                        webView.load(navigationAction.request)
                        return nil
                    }
                }
                
                // For external URLs (Material weblinks open via window.open, which routes here),
                // present an in-app Safari sheet instead of ejecting to the system Safari app.
                os_log(.info, log: logger, "🌐 Opening external URL in in-app Safari sheet: %{public}s", urlString.maskingURLCredentials)
                presentInAppBrowser(url, from: webView)
            }

            // Return nil to prevent creating a new WebView
            return nil
        }

        /// Present an external URL in an in-app Safari sheet (`SFSafariViewController`) rather than
        /// bouncing to the system Safari app. The Done button always returns to the Material UI with
        /// playback and screen state intact, so the user can't get stranded on a web page with no way
        /// back to player controls. This whole file is iOS-only (it uses WKWebView); the
        /// `canImport(SafariServices)` guard just keeps the new dependency honestly conditional.
        private func presentInAppBrowser(_ url: URL, from webView: WKWebView) {
            #if canImport(SafariServices)
            // SFSafariViewController only supports http/https; anything else falls through to the system.
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                // Walk to the top-most presented controller so we don't present on one already presenting.
                var top = webView.window?.rootViewController
                while let presented = top?.presentedViewController {
                    top = presented
                }
                if let presenter = top {
                    presenter.present(SFSafariViewController(url: url), animated: true, completion: nil)
                    return
                }
                os_log(.error, log: logger, "⚠️ No presenter for in-app Safari sheet; falling back to system Safari")
            }
            #endif
            // Non-web scheme, no SafariServices, or no presenter → hand off to the system.
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}


/// Which foregrounding counts as "the user opened LyrPlay on the phone": only
/// that runs the silent app-open recovery. LyrPlay has several scenes (the phone
/// window, CarPlay, iPad windows), and the app leaves the background when the
/// first of them comes forward, so the app-wide foreground event also fires for
/// a CarPlay launch with the phone in a pocket (device log 2026-10-25).
enum PhoneOpenPolicy {
    static func isForeground(_ state: UIScene.ActivationState) -> Bool {
        state == .foregroundActive || state == .foregroundInactive
    }

    /// A scene came forward: a phone open when it is a phone/iPad window and
    /// nothing else was showing. Unlocking the phone while CarPlay shows was
    /// never one (the app never left the foreground) and must not become one:
    /// app-open recovery in the car can jump and play.
    static func isPhoneOpen(sceneRole: UISceneSession.Role, anotherSceneInForeground: Bool) -> Bool {
        sceneRole == .windowApplication && !anotherSceneInForeground
    }

    /// The first appear of the phone window on a cold launch.
    static func isColdPhoneOpen(phoneSceneInForeground: Bool, anotherSceneInForeground: Bool) -> Bool {
        phoneSceneInForeground && !anotherSceneInForeground
    }

    static func anotherSceneInForeground(than scene: UIScene) -> Bool {
        UIApplication.shared.connectedScenes.contains { $0 !== scene && isForeground($0.activationState) }
    }
}
