// File: SettingsViews.swift
import SwiftUI
import os.log
import OSLog
import WebKit
import UniformTypeIdentifiers
import StoreKit


// MARK: - Main Settings View
struct SettingsView: View {
    @State private var offlineStorageText = String(localized: "None", comment: "Storage used: nothing saved")
    @StateObject private var settings = SettingsManager.shared
    @ObservedObject private var audioPlayer = AudioManager.shared.audioPlayer
    @EnvironmentObject private var coordinator: SlimProtoCoordinator
    @Environment(\.presentationMode) var presentationMode
    @State private var showingResetAlert = false
    //cache clear
    @State private var showingCacheClearAlert = false
    @State private var isClearingCache = false

    // Status card (bd x19i)
    @State private var isConnectedNow = false
    @State private var offlineStatus: SlimProtoCoordinator.OfflinePlaybackStatus?
    @State private var downloadStatus: OfflineDownloadStatus?
    @State private var savedMusicOffer: SlimProtoCoordinator.SavedMusicOffer?
    @State private var connectionStateText = ""
    @State private var playbackSource: String?   // "streaming" / "playing saved copy" while audio plays, translated
    private let connectionPoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    // Server-side Fixed Output + ReplayGain prefs (bd x19i)
    @StateObject private var audioPrefs = PlayerAudioPrefsModel(
        runner: AudioManager.shared.slimClient,
        playerID: SettingsManager.shared.playerMACAddress
    )

    // Diagnostic log export (bd 34l field debugging)
    @State private var diagnosticLogStatus: LocalizedStringKey? = nil

    // App Icon state
    @ObservedObject private var purchaseManager = PurchaseManager.shared
    @ObservedObject private var appIconManager = AppIconManager.shared
    @State private var showingPurchaseError = false
    @State private var purchaseErrorMessage = ""
    @State private var isRestoringPurchases = false
    @State private var showRestoreAlert = false
    @State private var restoreAlertTitle = ""
    @State private var restoreAlertMessage = ""
    private var appVersionDisplay: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

    // MARK: - Diagnostic Log Export (bd 34l)
    // Reads the app's own os_log entries back from the unified log (iOS 15+),
    // so field issues can be captured without a tethered Mac. Note: OSLogStore
    // with .currentProcessIdentifier only sees entries from THIS process launch,
    // which is exactly the warm-resume window recovery debugging needs.

    private func copyDiagnosticLog() {
        diagnosticLogStatus = "Collecting…"
        DispatchQueue.global(qos: .userInitiated).async {
            let text = Self.collectDiagnosticLog()
            DispatchQueue.main.async {
                UIPasteboard.general.string = text
                diagnosticLogStatus = "Copied!"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    diagnosticLogStatus = nil
                }
            }
        }
    }

    private static func collectDiagnosticLog() -> String {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let position = store.position(date: Date().addingTimeInterval(-30 * 60))
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            let lines = try store.getEntries(at: position)
                .compactMap { $0 as? OSLogEntryLog }
                .filter { $0.subsystem == "com.lmsstream" }
                .map { "\(formatter.string(from: $0.date)) [\($0.category)] \($0.composedMessage)" }
            // bd f9r0: state changes kept in a file, so a force-quit run is not lost.
            var crumbs = ""
            if let previous = Breadcrumbs.previousLaunch() {
                crumbs += "\n\n--- Previous launch: state changes ---\n" + previous
            }
            if let current = Breadcrumbs.currentLaunch() {
                crumbs += "\n--- This launch: state changes ---\n" + current
            }
            guard !lines.isEmpty else {
                return ("No LyrPlay log entries found in the last 30 minutes of this app session." + crumbs).scrubbingCredentials
            }
            let header = "LyrPlay diagnostic log — \(appDiagnosticVersion()) — exported \(Date())\n"
            // bd 92bz.2: this text gets posted on GitHub; take logins out whatever the log lines did.
            return (header + lines.joined(separator: "\n") + crumbs).scrubbingCredentials
        } catch {
            return "Log collection failed: \(error.localizedDescription)"
        }
    }

    private static func appDiagnosticVersion() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "v\(version) (\(build))"
    }


    var body: some View {
        NavigationView {
            Form {
                // Status card — tap for server, backup and player identity
                Section {
                    NavigationLink(destination: ServerSettingsView()) {
                        statusCard
                    }
                    if let offer = savedMusicOffer {
                        Button {
                            coordinator.playSavedMusicOffline()
                            refreshConnectionStatus()
                        } label: {
                            Label("Play Saved Music · \(offer.minutesLeft) min", systemImage: "play.circle.fill")
                        }
                    }
                }

                audioSection

                Section {
                    Toggle("Resume on App Open", isOn: $settings.enableAppOpenRecovery)
                        .onChange(of: settings.enableAppOpenRecovery) { _ in
                            settings.saveSettings()
                        }

                    Toggle("Keep Screen Awake", isOn: $settings.keepScreenAwake)
                        .onChange(of: settings.keepScreenAwake) { _ in
                            settings.saveSettings()
                            PlaybackSessionController.shared.applyIdleTimerSetting()
                        }

                    #if os(iOS)
                    Toggle("Volume Buttons Control Player", isOn: $settings.hardwareVolumeButtonsEnabled)
                        .onChange(of: settings.hardwareVolumeButtonsEnabled) { _ in
                            settings.saveSettings()
                        }
                    #endif
                } header: {
                    Text("Playback")
                } footer: {
                    Text("Resume on App Open returns the player to your place when you open the app after it lost its connection to the server. Volume Buttons (experimental) sends the phone's buttons to the selected player when it isn't this device; fixed-volume players are skipped.")
                }

                offlineSection

                Section {
                    Toggle("Show Only This Player", isOn: $settings.iOSPlayerFocus)
                        .onChange(of: settings.iOSPlayerFocus) { _ in
                            settings.saveSettings()
                            // Trigger WebView reload when setting changes
                            settings.shouldReloadWebView = true
                        }

                    appIconRow

                    Button(isClearingCache ? "Clearing Material Cache…" : "Clear Material Cache") {
                        showingCacheClearAlert = true
                    }
                    .disabled(isClearingCache)
                } header: {
                    Text("Interface")
                } footer: {
                    Text("Show Only This Player hides other Squeezebox players in the Material interface.")
                }

                Section {
                    valueRow("Version", appVersionDisplay)

                    Button(action: copyDiagnosticLog) {
                        HStack {
                            Text("Copy Diagnostic Log")
                            Spacer()
                            Text(diagnosticLogStatus ?? "Last 30 min")
                                .foregroundColor(diagnosticLogStatus == "Copied!" ? .green : .secondary)
                        }
                    }
                    .disabled(diagnosticLogStatus == "Collecting…")

                    Button(isRestoringPurchases ? "Restoring…" : "Restore Purchases", action: restorePurchases)
                        .disabled(isRestoringPurchases)

                    NavigationLink(destination: AdvancedConfigView()) {
                        valueRow("Advanced", String(localized: "Ports, Timeouts"))
                    }
                } header: {
                    Text("About")
                }

                Section {
                    Button(role: .destructive) {
                        showingResetAlert = true
                    } label: {
                        Text("Reset All Settings")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        .onAppear {
            // Refresh output device info when settings view appears
            audioPlayer.updateOutputDeviceInfo()
            refreshConnectionStatus()
            audioPrefs.load()
        }
        // Connection state isn't @Published on the coordinator; poll it while
        // Settings is open rather than touching the connection manager.
        .onReceive(connectionPoll) { _ in
            refreshConnectionStatus()
        }
        // Keep the local mirror (re-applied on every connect) in step with the
        // server, so a change made in Material isn't undone on reconnect.
        .onChange(of: audioPrefs.fixedOutput) { serverValue in
            guard let serverValue, serverValue != settings.fixOutputAt100Percent else { return }
            settings.fixOutputAt100Percent = serverValue
            settings.saveSettings()
        }
        .alert("Reset All Settings?", isPresented: $showingResetAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Reset", role: .destructive) {
                // End the session before the settings go: playback stops,
                // the connection closes without saving a position, the saved
                // copies are removed, and late replies from the old server
                // write nothing (bd 92bz.11). Then this screen closes.
                coordinator.endSessionForReset()
                settings.resetConfiguration()
                coordinator.savedMusicSettingChanged()
                PlaybackSessionController.shared.applyIdleTimerSetting()
                presentationMode.wrappedValue.dismiss()
            }
        } message: {
            Text("This will reset all settings to defaults, remove music saved for offline, and mark the app as unconfigured. You'll need to go through setup again.")
        }
        .alert("Clear Material Cache?", isPresented: $showingCacheClearAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Clear Cache") {
                clearMaterialCache()
            }
        } message: {
            Text("This will clear Material's web cache and reload the interface. This often fixes UI display issues.")
        }
        .alert("Purchase Error", isPresented: $showingPurchaseError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(purchaseErrorMessage)
        }
        .alert(restoreAlertTitle, isPresented: $showRestoreAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(restoreAlertMessage)
        }
    }

    private func restorePurchases() {
        isRestoringPurchases = true
        Task {
            defer { isRestoringPurchases = false }
            switch await purchaseManager.restorePurchases() {
            case .restored:
                restoreAlertTitle = String(localized: "Restore Complete")
                restoreAlertMessage = String(localized: "Your previous purchases have been restored.")
            case .nothingToRestore:
                restoreAlertTitle = String(localized: "Nothing to Restore")
                restoreAlertMessage = String(localized: "No purchases were found for this Apple Account.")
            case .failed(let error):
                restoreAlertTitle = String(localized: "Restore Failed")
                restoreAlertMessage = error.localizedDescription
            case .cancelled:
                return
            }
            showRestoreAlert = true
        }
    }

    // MARK: - Status Card

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(settings.playerName.isEmpty ? String(localized: "Player name not set") : settings.playerName)
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .foregroundColor(statusColor)
                if offlineStatus == nil {
                    Text(verbatim: "· \(settings.activeServerHost.isEmpty ? String(localized: "No server set") : settings.activeServerHost)")
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .font(.footnote)
            if let offline = offlineStatus {
                Text(offline.artist.isEmpty ? offline.title : "\(offline.title) · \(offline.artist)")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        if let offline = offlineStatus {
            // The server can't be reached, but the downloaded copies keep the music going.
            let left = offline.minutesLeft < 1 ? String(localized: "under 1 min left") : String(localized: "\(offline.minutesLeft) min left")
            let state = offline.isPaused ? String(localized: "Offline · paused") : String(localized: "Offline · playing saved music")
            return "\(state) · \(left)"
        }
        if isConnectedNow {
            let server = settings.currentActiveServer == .backup ? String(localized: "Connected to backup") : String(localized: "Connected")
            // Online, a song can come from its saved copy instead of the stream (bd 5syr).
            return playbackSource.map { "\(server) · \($0)" } ?? server
        }
        switch connectionStateText {
        case "Connecting": return String(localized: "Connecting…")
        case "Reconnecting": return String(localized: "Reconnecting…")
        case "Disconnected": return String(localized: "Disconnected")
        case "Failed": return String(localized: "Failed", comment: "Connection or check failed")
        case "No Network": return String(localized: "No Network")
        default: return connectionStateText
        }
    }

    private var statusColor: Color {
        if offlineStatus != nil { return .orange }
        if isConnectedNow {
            return settings.currentActiveServer == .backup ? .orange : .green
        }
        switch connectionStateText {
        case "Connecting", "Reconnecting": return .secondary
        default: return .red
        }
    }

    private func refreshConnectionStatus() {
        isConnectedNow = coordinator.isConnected
        offlineStatus = coordinator.offlinePlaybackStatus
        let savedBefore = downloadStatus?.savedCount
        downloadStatus = coordinator.offlineDownloadStatus
        if let status = downloadStatus, status.savedCount != savedBefore {
            offlineStorageText = Self.formatStorage(LifeboatCache.storageUsed())  // a copy landed or left
        }
        savedMusicOffer = coordinator.savedMusicOffer
        connectionStateText = coordinator.connectionState
        switch audioPlayer.getPlayerState() {
        case "Playing", "Buffering":
            playbackSource = audioPlayer.currentStreamInfo?.isSavedCopy == true ? String(localized: "playing saved copy") : String(localized: "streaming", comment: "After \"Connected ·\": the song comes from the server")
        default:
            playbackSource = nil
        }
    }

    // MARK: - Audio

    /// Offline playback (ride out network loss, phase 2).
    private var offlineSection: some View {
        Section {
            Picker("Keep Playing Offline", selection: lifeboatModeBinding) {
                Text("Off").tag(0)
                Text("On Wi-Fi").tag(1)
                Text("Always").tag(2)
            }
            .pickerStyle(.menu)

            if settings.lifeboatMode != 0 {
                Picker("Download Ahead", selection: $settings.lifeboatMinutes) {
                    ForEach(SettingsManager.lifeboatMinuteChoices, id: \.self) { minutes in
                        Text("\(minutes) min").tag(minutes)
                    }
                }
                .pickerStyle(.menu)

                // Live while the screen is open (the 1 s poll): what the plan
                // holds, what's downloading, or why nothing is.
                HStack(spacing: 12) {
                    Text("Saved for Offline")
                        .foregroundColor(.primary)
                    Spacer()
                    if let status = downloadStatus {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(status.numbersText)
                                .foregroundColor(.secondary)
                            if !status.stateText.isEmpty {
                                Text(status.stateText)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        OfflineDownloadRing(status: status)
                    } else {
                        Text("—").foregroundColor(.secondary)
                    }
                }
                valueRow("Storage Used", offlineStorageText)
            }
        } header: {
            Text("Offline")
        } footer: {
            Text("Saves the next songs in your queue on the phone. Saved songs play from the phone instead of streaming, so music keeps playing through dead spots, and the server picks up where you are. \"On Wi-Fi\" only downloads on Wi-Fi; \"Always\" also uses cellular data. Library music only, not radio.")
        }
        .onAppear { offlineStorageText = Self.formatStorage(LifeboatCache.storageUsed()) }
        .onChange(of: settings.lifeboatMinutes) { _ in coordinator.savedMusicSettingChanged() }
    }

    private var lifeboatModeBinding: Binding<Int> {
        Binding(
            get: { settings.lifeboatMode },
            set: { mode in
                settings.lifeboatMode = mode
                if mode == 0 {
                    coordinator.clearSavedMusic()  // off: drop the downloads and the live plan (review M8)
                    offlineStorageText = Self.formatStorage(0)
                }
                coordinator.savedMusicSettingChanged()
            }
        )
    }

    static func formatStorage(_ bytes: Int64) -> String {
        bytes <= 0 ? String(localized: "None", comment: "Storage used: nothing saved") : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var audioSection: some View {
        Section {
            NavigationLink(destination: AudioFormatConfigView()) {
                valueRow("Format", settings.audioFormat.displayName)
            }

            Picker("Max Sample Rate", selection: $settings.maxSampleRate) {
                Text("44.1 kHz").tag(44100)
                Text("48 kHz").tag(48000)
                Text("96 kHz").tag(96000)
                Text("192 kHz").tag(192000)
            }
            .pickerStyle(.menu)
            .onChange(of: settings.maxSampleRate) { _ in
                settings.saveSettings()
                // Restart connection to apply new capabilities
                if coordinator.isConnected {
                    Task {
                        await coordinator.restartConnection()
                    }
                }
            }

            Picker("DSD Gain", selection: $settings.dsdGainDB) {
                Text("0 dB").tag(0)
                Text("+6 dB").tag(6)
            }
            .pickerStyle(.menu)
            .onChange(of: settings.dsdGainDB) { _ in
                settings.saveSettings()
            }

            Toggle("Fixed Output (100%)", isOn: fixedOutputBinding)

            if audioPrefs.replayGainMode != nil {
                Picker("ReplayGain", selection: replayGainBinding) {
                    ForEach(ReplayGainMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            } else {
                valueRow("ReplayGain", "—")
            }

            if let stream = audioPlayer.currentStreamInfo,
               let output = audioPlayer.currentOutputInfo {
                signalPathRow(stream: stream, output: output)
            }
        } header: {
            Text("Audio")
        } footer: {
            Text("DSD Gain +6 dB plays most SACD music at the level of a CD, but loud discs can then distort.\n\nFixed Output turns off software volume, for a DAC or amp with its own volume control. With ReplayGain also Off, audio is sent unaltered.")
        }
    }

    private var fixedOutputBinding: Binding<Bool> {
        Binding(
            get: { audioPrefs.fixedOutput ?? settings.fixOutputAt100Percent },
            set: { newValue in
                settings.fixOutputAt100Percent = newValue
                settings.saveSettings()
                if newValue {
                    coordinator.applyFixedOutputPolicy()
                } else {
                    coordinator.restoreSoftwareVolumeControl()
                }
                audioPrefs.noteFixedOutputChanged(newValue)
            }
        )
    }

    private var replayGainBinding: Binding<ReplayGainMode> {
        Binding(
            get: { audioPrefs.replayGainMode ?? .off },
            set: { audioPrefs.setReplayGainMode($0) }
        )
    }

    private func signalPathRow(stream: AudioPlayer.StreamInfo, output: AudioPlayer.OutputDeviceInfo) -> some View {
        let status = SignalPathStatus.evaluate(
            rateMatches: abs(stream.sampleRate - output.outputSampleRate) < 100,
            fixedOutput: audioPrefs.fixedOutput ?? settings.fixOutputAt100Percent,
            replayGain: audioPrefs.replayGainMode
        )
        let alterations: [String]
        switch status {
        case .native: alterations = []
        case .nativeRate(let a), .resampled(let a): alterations = a
        }
        let source = stream.isSavedCopy ? "\(String(localized: "Saved copy")) · " : ""
        let path = "\(source)\(stream.signalPathSource) → \(output.deviceName) \(AudioPlayer.localizedSampleRateKHz(output.outputSampleRate)) kHz"
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("Signal Path")
                Spacer()
                switch status {
                case .native where stream.isConvertedDSD, .nativeRate where stream.isConvertedDSD:
                    // DSD reaches the output as PCM, so it is never "Native".
                    signalBadge(Text("Converted"), color: .secondary)
                case .native:
                    signalBadge(Label("Native", systemImage: "checkmark"), color: .green)
                case .nativeRate:
                    signalBadge(Text("Native rate"), color: .secondary)
                case .resampled:
                    signalBadge(Text("Resampled"), color: .secondary)
                }
            }
            Text(([path] + alterations).joined(separator: " · "))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func signalBadge<Content: View>(_ content: Content, color: Color) -> some View {
        content
            .font(.caption.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    // MARK: - Interface

    @ViewBuilder
    private var appIconRow: some View {
        if purchaseManager.hasIconPack {
            NavigationLink(destination: IconPickerView()) {
                valueRow("App Icon", appIconManager.currentIcon.displayName)
            }
        } else {
            NavigationLink(destination: IconPreviewView(
                onPurchaseError: { error in
                    purchaseErrorMessage = error.localizedDescription
                    showingPurchaseError = true
                }
            )) {
                valueRow("App Icon", purchaseManager.iconPackPrice)
            }
        }
    }

    private func valueRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundColor(.primary)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
    
    // REMOVED: formatsSummary - no longer used since capabilities are hardcoded
    
    private func clearMaterialCache() {
        print("🗑️ Starting cache clear...")
        isClearingCache = true
        
        let websiteDataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let date = Date(timeIntervalSince1970: 0)
        
        WKWebsiteDataStore.default().removeData(ofTypes: websiteDataTypes, modifiedSince: date) {
            DispatchQueue.main.async {
                print("🗑️ Cache cleared, setting reload trigger...")
                self.isClearingCache = false
                
                // Trigger WebView reload
                self.settings.shouldReloadWebView = true
                print("🗑️ shouldReloadWebView set to true")
                
                // Dismiss settings - WebView will reload when we return
                self.presentationMode.wrappedValue.dismiss()
            }
        }
    }
}

// MARK: - Server Settings View
// Server, backup/failover and player identity — reached from the status card.
/// The "Saved for Offline" ring: minutes saved over minutes planned. A dot
/// rides the arc while a copy downloads; otherwise a glyph in the centre says
/// why not (check when up to date), grey when waiting. Determinate rings
/// need a trimmed circle on iOS 15 (ProgressView's circular style spins).
private struct OfflineDownloadRing: View {
    let status: OfflineDownloadStatus
    @State private var orbit = false

    private var active: Bool { status.isDownloading || status.idle == .upToDate }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.25), lineWidth: 3)
            Circle()
                .trim(from: 0, to: status.fraction)
                .stroke(active ? Color.accentColor : Color.secondary,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.4), value: status.fraction)
            if status.isDownloading {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 5, height: 5)
                    .offset(y: -11)
                    .rotationEffect(.degrees(orbit ? 360 : 0))
                    .animation(.linear(duration: 2).repeatForever(autoreverses: false), value: orbit)
                    .onAppear { orbit = true }
            } else if let glyph = status.glyph {
                Image(systemName: glyph)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(active ? .accentColor : .secondary)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityLabel(Text(status.text))
    }
}

struct ServerSettingsView: View {
    @EnvironmentObject private var coordinator: SlimProtoCoordinator
    @StateObject private var settings = SettingsManager.shared
    @State private var showingConnectionTest = false
    @State private var showingMACInfo = false

    var body: some View {
        Form {
            Section {
                NavigationLink(destination: ServerConfigView()) {
                    valueRow("Server Address", settings.serverHost.isEmpty ? String(localized: "Not Set") : settings.serverHost,
                             valueColor: settings.serverHost.isEmpty ? .red : .secondary)
                }

                NavigationLink(destination: ServerDiscoverySettingsView()) {
                    Text("Discover Servers")
                }

                Button("Test Connection") {
                    showingConnectionTest = true
                }
            } header: {
                Text("Server")
            }

            Section {
                Toggle("Use Backup Server", isOn: $settings.isBackupServerEnabled)
                    .onChange(of: settings.isBackupServerEnabled) { _ in
                        settings.saveSettings()
                    }

                if settings.isBackupServerEnabled {
                    NavigationLink(destination: BackupServerConfigView()) {
                        valueRow("Backup Address", settings.backupServerHost.isEmpty ? String(localized: "Not Set") : settings.backupServerHost,
                                 valueColor: settings.backupServerHost.isEmpty ? .red : .secondary)
                    }

                    Toggle("Automatic Failover", isOn: $settings.automaticFailoverEnabled)
                        .disabled(settings.backupServerHost.isEmpty)
                        .onChange(of: settings.automaticFailoverEnabled) { _ in
                            settings.saveSettings()
                        }

                    HStack {
                        Text("Active Server")
                        Spacer()
                        Text(settings.currentActiveServer == .primary ? "Primary" : "Backup")
                            .foregroundColor(.secondary)
                        Button("Switch") {
                            coordinator.switchToOtherServer()
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                        .disabled(settings.backupServerHost.isEmpty)
                    }
                }
            } header: {
                Text("Backup Server")
            } footer: {
                if settings.isBackupServerEnabled {
                    Text("When Automatic Failover is off, the app won't switch servers for you. If your active server goes unreachable, playback stops until you tap Switch or connectivity returns.")
                }
            }

            Section {
                NavigationLink(destination: PlayerConfigView()) {
                    valueRow("Player Name", settings.playerName.isEmpty ? String(localized: "Not Set") : settings.playerName,
                             valueColor: settings.playerName.isEmpty ? .red : .secondary)
                }

                Button {
                    showingMACInfo = true
                } label: {
                    valueRow("Player ID", settings.formattedMACAddress)
                }
            } header: {
                Text("Player")
            }
        }
        .navigationTitle("Server")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingConnectionTest) {
            ConnectionTestSheet(
                testPrimary: {
                    let auth = SettingsManager.generateAuthHeader(username: settings.serverUsername, password: settings.serverPassword)
                    let r = await settings.testConnection(
                        host: settings.serverHost,
                        webPort: settings.serverWebPort,
                        slimProtoPort: settings.serverSlimProtoPort,
                        webUseHTTPS: settings.serverWebUseHTTPS,
                        allowSelfSignedCert: settings.serverAllowSelfSignedCert,
                        authHeader: auth
                    )
                    return (settings.serverHost, settings.serverWebPort, settings.serverSlimProtoPort, r)
                },
                testBackup: settings.shouldTestBackup ? {
                    let auth = SettingsManager.generateAuthHeader(username: settings.backupServerUsername, password: settings.backupServerPassword)
                    let r = await settings.testConnection(
                        host: settings.backupServerHost,
                        webPort: settings.backupServerWebPort,
                        slimProtoPort: settings.backupServerSlimProtoPort,
                        webUseHTTPS: settings.backupServerWebUseHTTPS,
                        allowSelfSignedCert: settings.backupServerAllowSelfSignedCert,
                        authHeader: auth
                    )
                    return (settings.backupServerHost, settings.backupServerWebPort, settings.backupServerSlimProtoPort, r)
                } : nil,
                primaryIsActive: settings.currentActiveServer == .primary,
                automaticFailover: settings.automaticFailoverEnabled,
                backupLabel: settings.shouldTestBackup ? settings.backupServerHost
                           : settings.isBackupConfiguredButEmpty ? "Not configured" : nil
            )
        }
        .sheet(isPresented: $showingMACInfo) {
            MACInfoSheet()
        }
    }

    private func valueRow(_ title: LocalizedStringKey, _ value: String, valueColor: Color = .secondary) -> some View {
        HStack {
            Text(title)
                .foregroundColor(.primary)
            Spacer()
            Text(value)
                .foregroundColor(valueColor)
                .lineLimit(1)
        }
    }
}

// MARK: - Login fields of a server editor

/// The username and password fields of a server editor (Server Config,
/// Backup Server, onboarding). A login belongs to one host + web port
/// (bd 92bz.13): when the form's address becomes a different server than the
/// saved one, the fields are emptied, so Save and Test Connection only ever
/// send what the user typed for the address shown.
struct ServerLoginFields: Equatable {
    var username = ""
    var password = ""

    var isEmpty: Bool { username.isEmpty && password.isEmpty }

    /// What an editor shows when it opens: the slot's saved login, or
    /// nothing when the slot has no saved server (a login without a server
    /// belongs to nothing the form shows).
    static func prefill(savedHost: String, username: String, password: String) -> ServerLoginFields {
        savedHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ServerLoginFields() : ServerLoginFields(username: username, password: password)
    }

    /// Call when the form's host or web port changes. `stash` is nil while
    /// the form shows the saved server, and holds the fields set aside while
    /// it shows a different one. Going back to the saved server brings them
    /// back, unless the user typed a login meanwhile. With no saved server
    /// there is no old login to protect, and nothing is touched.
    static func endpointChanged(fields: ServerLoginFields, stash: ServerLoginFields?,
                                savedHost: String, savedWebPort: Int,
                                host: String, webPort: Int) -> (fields: ServerLoginFields, stash: ServerLoginFields?) {
        guard !savedHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (fields, stash) }
        let different = SettingsManager.loginCarry(savedHost: savedHost, savedWebPort: savedWebPort,
                                                   newHost: host, newWebPort: webPort) == .forget
        if different, stash == nil {
            return (ServerLoginFields(), fields)
        }
        if !different, let stash {
            return (fields.isEmpty ? stash : fields, nil)
        }
        return (fields, stash)
    }
}

/// The login and HTTPS part of a server editor, with the saved server it
/// was filled from. The three editors (Server Config, Backup Server,
/// onboarding) keep one of these, so the rules are in one place:
/// - the login and the HTTPS settings belong to the saved server and leave
///   and come back together when the form's address moves away from it and
///   back, whatever moved it (typing or a discovery tap). Typing another
///   address leaves the HTTPS toggles as they are; picking a discovered
///   server turns them off (discovery reports the plain HTTP port);
/// - Test Connection and Save ask `login(forHost:webPort:)`, which gives no
///   login when the destination is not the server the fields were filled
///   for (the saved server changed elsewhere while the editor was open);
/// - `savedChanged` brings an open editor up to date with such a change.
struct ServerEditorLogin: Equatable {
    struct Transport: Equatable {
        var useHTTPS = false
        var allowSelfSignedCert = false
    }

    /// A slot's saved server as the editor saw it.
    struct Saved: Equatable {
        var host = ""
        var webPort = 9000
        var login = ServerLoginFields()
        var transport = Transport()

        var hasServer: Bool { !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private struct Kept: Equatable {
        var login: ServerLoginFields
        var transport: Transport
        /// The toggles as the form showed them right after leaving, to
        /// tell a later change by the user.
        var shown: Transport
    }

    var fields = ServerLoginFields()
    var transport = Transport()
    /// What the editor was filled from.
    private(set) var saved = Saved()
    /// Set while the form shows a different server than the saved one:
    /// what was in the form when it left.
    private var kept: Kept?

    init() {}

    init(saved: Saved) {
        var saved = saved
        saved.login = ServerLoginFields.prefill(savedHost: saved.host, username: saved.login.username,
                                                password: saved.login.password)
        self.saved = saved
        fields = saved.login
        transport = saved.transport
    }

    /// True while the saved server's login is set aside for a different address.
    var savedLoginIsSetAside: Bool { !(kept?.login.username.isEmpty ?? true) }

    private func isSaved(host: String, webPort: Int) -> Bool {
        SettingsManager.isSameServer(host: host, webPort: webPort, asHost: saved.host, webPort: saved.webPort)
    }

    /// Call when the form's host or web port changes.
    /// Away from the saved server: the login and the HTTPS settings are set
    /// aside and the login fields are emptied; the toggles stay as they are
    /// (the server may only have a new name, and HTTPS left on fails
    /// safe). Back to it: a set-aside login returns with the HTTPS settings
    /// it left with, so it never goes out over a weaker transport than it
    /// was saved with; a login typed meanwhile stays, also with those
    /// settings unless the user changed the toggles meanwhile.
    mutating func endpointChanged(host: String, webPort: Int) {
        guard saved.hasServer else { return }
        let different = !isSaved(host: host, webPort: webPort)
        if different, kept == nil {
            kept = Kept(login: fields, transport: transport, shown: transport)
            fields = ServerLoginFields()
        } else if !different, let kept {
            if fields.isEmpty {
                fields = kept.login
                transport = kept.transport
            } else if transport == kept.shown {
                transport = kept.transport
            }
            self.kept = nil
        }
    }

    /// Call when a server found by discovery is picked, before its address
    /// goes into the form. Discovery reports the plain HTTP port, so a
    /// server that is not the saved one starts with HTTPS off.
    mutating func discoveredServerPicked(host: String, webPort: Int) {
        endpointChanged(host: host, webPort: webPort)
        guard saved.hasServer ? !isSaved(host: host, webPort: webPort) : true else { return }
        transport = Transport()
        kept?.shown = transport
    }

    /// The login Test Connection and Save use for `host` + `webPort`, the
    /// destination the request or the save will really use. Fields still
    /// holding the saved server's login are not used for another
    /// destination.
    func login(forHost host: String, webPort: Int) -> ServerLoginFields {
        guard saved.hasServer, kept == nil, fields == saved.login, !isSaved(host: host, webPort: webPort) else { return fields }
        return ServerLoginFields()
    }

    /// The slot's saved server or login changed while the editor is open
    /// (another window, Advanced, discovery, the read after unlock). Login
    /// fields and toggles the user has not changed follow the new saved
    /// state for the address the form shows; what the user typed stays.
    mutating func savedChanged(to newSaved: Saved, formHost: String, formWebPort: Int?) {
        var fresh = ServerEditorLogin(saved: newSaved)
        guard fresh.saved != saved else { return }
        let loginUntouched = kept == nil ? fields == saved.login : fields.isEmpty
        let transportUntouched = transport == (kept?.shown ?? saved.transport)
        if let formWebPort { fresh.endpointChanged(host: formHost, webPort: formWebPort) }
        if !loginUntouched { fresh.fields = fields }
        if !transportUntouched { fresh.transport = transport }
        self = fresh
    }
}

extension ServerEditorLogin.Saved {
    static func primary(_ settings: SettingsManager) -> Self {
        Self(host: settings.serverHost, webPort: settings.serverWebPort,
             login: ServerLoginFields(username: settings.serverUsername, password: settings.serverPassword),
             transport: .init(useHTTPS: settings.serverWebUseHTTPS, allowSelfSignedCert: settings.serverAllowSelfSignedCert))
    }

    static func backup(_ settings: SettingsManager) -> Self {
        Self(host: settings.backupServerHost, webPort: settings.backupServerWebPort,
             login: ServerLoginFields(username: settings.backupServerUsername, password: settings.backupServerPassword),
             transport: .init(useHTTPS: settings.backupServerWebUseHTTPS,
                              allowSelfSignedCert: settings.backupServerAllowSelfSignedCert))
    }
}

// MARK: - Server Configuration View
struct ServerConfigView: View {
    @StateObject private var settings = SettingsManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var serverHost: String = ""
    /// Login fields and HTTPS toggles, with the saved server they are for.
    @State private var login = ServerEditorLogin()
    @State private var validationErrors: [String] = []
    @State private var showingConnectionTest = false
    @State private var hasChanges = false
    
    var body: some View {
        Form {
            Section(header: Text("Server Address")) {
                TextField("192.168.1.100 or myserver.local", text: $serverHost)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .onChange(of: serverHost) { _ in
                        hasChanges = true
                        updateLoginForAddress()
                    }

                Text("Enter the IP address or hostname of your LMS server. You can find this in your LMS web interface under Settings → Information.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(header: Text("Authentication (Optional)")) {
                TextField("Username", text: $login.fields.username)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textContentType(.username)
                    .onChange(of: login.fields.username) { _ in hasChanges = true }

                SecureField("Password", text: $login.fields.password)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .textContentType(.password)
                    .onChange(of: login.fields.password) { _ in hasChanges = true }

                Text("Leave blank if your server doesn't require authentication. Most LMS servers don't use passwords.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if login.savedLoginIsSetAside {
                    Text("Different server: enter its login. The login saved for \(login.saved.host) is not used for it.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                if !login.fields.username.isEmpty {
                    Button("Clear Credentials") {
                        login.fields = ServerLoginFields()
                        hasChanges = true
                    }
                    .foregroundColor(.red)
                }
            }

            Section(header: Text("Web Security")) {
                Toggle("Use HTTPS for web interface", isOn: $login.transport.useHTTPS)
                    .onChange(of: login.transport.useHTTPS) { _ in hasChanges = true }

                Toggle("Allow self-signed certificate", isOn: $login.transport.allowSelfSignedCert)
                    .disabled(!login.transport.useHTTPS)
                    .onChange(of: login.transport.allowSelfSignedCert) { _ in hasChanges = true }

                Text("Warning: SlimProto stream/control port remains unencrypted even when HTTPS is enabled.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if !validationErrors.isEmpty {
                Section(header: Text("Validation Errors")) {
                    ForEach(validationErrors, id: \.self) { error in
                        Text(error)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                }
            }
            
            Section {
                Button("Test Connection") {
                    testConnection()
                }
                .disabled(serverHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .navigationTitle("Server Config")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Save") {
                    saveSettings()
                }
                .disabled(!hasChanges)
            }
        }
        .onAppear {
            serverHost = settings.serverHost
            login = ServerEditorLogin(saved: .primary(settings))
            // Loading the form is not an edit: Save stays off until the
            // user changes something.
            DispatchQueue.main.async { hasChanges = false }
        }
        .onReceive(settings.objectWillChange) { _ in
            // After the change is in: the saved server or its login may have
            // changed under this editor (another window, Advanced, the read
            // after a locked launch, GH #146).
            DispatchQueue.main.async { syncWithSavedServer() }
        }
        .sheet(isPresented: $showingConnectionTest) {
            ConnectionTestSheet(
                testPrimary: {
                    let typed = serverHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    // The port the request goes to, read once: the login is
                    // only sent to the server it was filled in for.
                    let webPort = settings.serverWebPort
                    let slimPort = settings.serverSlimProtoPort
                    let fields = login.login(forHost: typed, webPort: webPort)
                    let auth = SettingsManager.generateAuthHeader(username: fields.username, password: fields.password)
                    let r = await settings.testConnection(
                        host: typed,
                        webPort: webPort,
                        slimProtoPort: slimPort,
                        webUseHTTPS: login.transport.useHTTPS,
                        allowSelfSignedCert: login.transport.useHTTPS ? login.transport.allowSelfSignedCert : false,
                        authHeader: auth
                    )
                    return (typed, webPort, slimPort, r)
                },
                testBackup: nil,
                primaryIsActive: true,
                backupLabel: nil
            )
        }
    }

    private func testConnection() {
        showingConnectionTest = true
    }

    /// Empties the login fields when the typed address is a different
    /// server than the saved one (bd 92bz.13). This screen edits the host
    /// only; the web port is the saved one.
    private func updateLoginForAddress() {
        login.endpointChanged(host: serverHost, webPort: settings.serverWebPort)
    }

    private func syncWithSavedServer() {
        var next = login
        next.savedChanged(to: .primary(settings), formHost: serverHost, formWebPort: settings.serverWebPort)
        guard next != login else { return }
        let hadChanges = hasChanges
        login = next
        // Not an edit by the user: Save stays as it was.
        if !hadChanges { DispatchQueue.main.async { hasChanges = false } }
    }

    private func saveSettings() {
        validateAndSave()
    }
    
    private func validateAndSave() {
        validationErrors.removeAll()

        let trimmedHost = serverHost.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedHost.isEmpty {
            validationErrors.append(String(localized: "Server address is required"))
            return
        }
        guard let newHost = LMSConnections.host(fromTyped: trimmedHost) else {
            validationErrors.append(LMSConnections.invalidHostMessage)
            return
        }

        // ServerConfigView always edits the primary server. Backup is edited
        // via BackupServerConfigView — keeps the mapping one row → one field.
        // For a different server the fields hold only what the user typed
        // for it (updateLoginForAddress); the old login is forgotten.
        let fields = login.login(forHost: trimmedHost, webPort: settings.serverWebPort)
        settings.applyLoginCarry(for: .primary, newHost: newHost, newWebPort: settings.serverWebPort)
        settings.serverHost = newHost
        settings.serverUsername = fields.username.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.serverPassword = fields.password
        settings.serverWebUseHTTPS = login.transport.useHTTPS
        settings.serverAllowSelfSignedCert = login.transport.useHTTPS ? login.transport.allowSelfSignedCert : false

        settings.saveSettings()
        hasChanges = false

        presentationMode.wrappedValue.dismiss()
    }
}

// MARK: - Player Configuration View
struct PlayerConfigView: View {
    @StateObject private var settings = SettingsManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var playerName: String = ""
    @State private var hasChanges = false
    @State private var showingMACInfo = false
    
    var body: some View {
        Form {
            Section(header: Text("Player Name")) {
                TextField("Enter player name", text: $playerName)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .onChange(of: playerName) { _ in hasChanges = true }
                
                Text("This name will appear in your LMS interface to identify this device.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Section(header: Text("Player ID")) {
                HStack {
                    Text("Current ID:")
                    Spacer()
                    Text(settings.formattedMACAddress)
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                
                Button("Player ID Information") {
                    showingMACInfo = true
                }
                .foregroundColor(.blue)
            }
        }
        .navigationTitle("Player Config")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Save") {
                    saveSettings()
                }
                .disabled(!hasChanges)
            }
        }
        .onAppear {
            playerName = settings.playerName
        }
        .sheet(isPresented: $showingMACInfo) {
            MACInfoSheet()
        }
    }
    
    private func saveSettings() {
        settings.playerName = playerName.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.saveSettings()
        hasChanges = false
        
        presentationMode.wrappedValue.dismiss()
    }
}

// REMOVED: Legacy AudioConfigView - capabilities are now hardcoded in SlimProtoClient

// MARK: - Advanced Configuration View
struct AdvancedConfigView: View {
    @StateObject private var settings = SettingsManager.shared
    @EnvironmentObject private var coordinator: SlimProtoCoordinator
    @Environment(\.presentationMode) var presentationMode

    @State private var webPort: String = "9000"
    @State private var slimProtoPort: String = "3483"
    @State private var connectionTimeout: Double = 10.0
    @State private var hasChanges = false
    @State private var validationErrors: [String] = []
    
    var body: some View {
        Form {
            Section(header: Text("Port Configuration")) {
                HStack {
                    Text("Web Port:")
                    Spacer()
                    TextField("9000", text: $webPort)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.numberPad)
                        .frame(width: 80)
                        .onChange(of: webPort) { _ in hasChanges = true }
                }
                
                HStack {
                    Text("Stream Port:")
                    Spacer()
                    TextField("3483", text: $slimProtoPort)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.numberPad)
                        .frame(width: 80)
                        .onChange(of: slimProtoPort) { _ in hasChanges = true }
                }
                
                Text("Only change these if your LMS server uses non-standard ports. These are the primary server's ports. A different web port is a different server: changing it forgets the saved username and password.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Section(header: Text("Connection Settings")) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Connection Timeout:")
                        Spacer()
                        Text("\(Int(connectionTimeout))s")
                            .foregroundColor(.secondary)
                    }
                    
                    Slider(
                        value: $connectionTimeout,
                        in: 5...30,
                        step: 5
                    ) {
                        Text("Timeout")
                    }
                    .onChange(of: connectionTimeout) { _ in hasChanges = true }
                }
                
                Text("How long to wait when testing connections. Increase for slower networks.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if !validationErrors.isEmpty {
                Section(header: Text("Validation Errors")) {
                    ForEach(validationErrors, id: \.self) { error in
                        Text(error)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                }
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Save") {
                    saveSettings()
                }
                .disabled(!hasChanges)
            }
        }
        .onAppear {
            loadCurrentSettings()
        }
    }
    
    private func loadCurrentSettings() {
        let ports = settings.advancedPorts
        webPort = String(ports.webPort)
        slimProtoPort = String(ports.slimProtoPort)
        connectionTimeout = settings.connectionTimeout
    }
    
    private func saveSettings() {
        validationErrors.removeAll()
        
        guard let webPortInt = Int(webPort), webPortInt > 0, webPortInt < 65536 else {
            validationErrors.append(String(localized: "Web port must be between 1 and 65535"))
            return
        }
        
        guard let slimPortInt = Int(slimProtoPort), slimPortInt > 0, slimPortInt < 65536 else {
            validationErrors.append(String(localized: "Stream port must be between 1 and 65535"))
            return
        }
        
        if webPortInt == slimPortInt {
            validationErrors.append(String(localized: "Web port and stream port cannot be the same"))
            return
        }
        
        settings.saveAdvancedSettings(webPort: webPortInt, slimProtoPort: slimPortInt, connectionTimeout: connectionTimeout)
        hasChanges = false
        
        presentationMode.wrappedValue.dismiss()
    }
}

// MARK: - Connection Test Sheet
struct ConnectionTestSheet: View {
    typealias TestOutcome = (host: String, webPort: Int, slimPort: Int, result: SettingsManager.ConnectionTestResult)

    let testPrimary: () async -> TestOutcome
    let testBackup: (() async -> TestOutcome)?
    let primaryIsActive: Bool
    var automaticFailover = false
    let backupLabel: String?  // nil = no backup card; "Not configured" = empty-placeholder
    var primaryIsBackup = false  // The primary slot holds the backup server (BackupServerConfigView)

    @Environment(\.presentationMode) var presentationMode

    @State private var primary: TestOutcome?
    @State private var backup: TestOutcome?
    @State private var testState: TestState = .idle
    @State private var testTask: Task<Void, Never>?

    enum TestState { case idle, testing, completed }

    private var hasBackup: Bool { testBackup != nil }
    private var isBackupPlaceholder: Bool {
        testBackup == nil && backupLabel == "Not configured"
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 24) {
                    headerView

                    serverCard(
                        isBackup: primaryIsBackup,
                        outcome: primary,
                        isActive: primaryIsActive && hasBackup
                    )

                    if isBackupPlaceholder {
                        backupPlaceholderCard
                    } else if hasBackup {
                        serverCard(
                            isBackup: true,
                            outcome: backup,
                            isActive: !primaryIsActive && hasBackup
                        )
                    }

                    if testState == .completed {
                        Text(summaryMessage)
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }

                    VStack(spacing: 12) {
                        Button("Test Connection") { runTest() }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(testState == .testing)

                        Button("Close") { presentationMode.wrappedValue.dismiss() }
                            .buttonStyle(SecondaryButtonStyle())
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                }
                .padding(.horizontal)
                .padding(.top, 24)
            }
            .navigationTitle("Connection Test")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(trailing: Button("Done") {
                presentationMode.wrappedValue.dismiss()
            })
        }
        .onAppear {
            if testState == .idle { runTest() }
        }
        .onDisappear {
            testTask?.cancel()
        }
    }

    // MARK: - Header

    private var headerView: some View {
        VStack(spacing: 12) {
            Image(systemName: headerIcon)
                .font(.largeTitle)
                .foregroundColor(headerColor)
            Text(headerTitle)
                .font(.title2)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
        }
    }

    private var headerIcon: String {
        switch overallStatus {
        case .idle, .testing: return "network"
        case .allGreen: return "checkmark.circle.fill"
        case .mixed: return "exclamationmark.triangle.fill"
        case .allRed: return "xmark.circle.fill"
        }
    }

    private var headerColor: Color {
        switch overallStatus {
        case .idle, .testing: return .blue
        case .allGreen: return .green
        case .mixed: return .orange
        case .allRed: return .red
        }
    }

    private var headerTitle: String {
        switch overallStatus {
        case .idle: return String(localized: "Ready to Test")
        case .testing: return String(localized: "Testing Connection")
        case .allGreen:
            return hasBackup ? String(localized: "Both servers reachable") : String(localized: "Connection Successful")
        case .mixed:
            return isPrimaryFail ? String(localized: "Primary failed") : String(localized: "Backup failed")
        case .allRed:
            return hasBackup ? String(localized: "Both servers failed") : String(localized: "Connection Failed")
        }
    }

    // MARK: - Status Aggregation

    private enum OverallStatus { case idle, testing, allGreen, mixed, allRed }

    private var overallStatus: OverallStatus {
        switch testState {
        case .idle: return .idle
        case .testing: return .testing
        case .completed:
            let p = isSuccess(primary?.result)
            if hasBackup {
                let b = isSuccess(backup?.result)
                if p && b { return .allGreen }
                if !p && !b { return .allRed }
                return .mixed
            }
            return p ? .allGreen : .allRed
        }
    }

    private var isPrimaryFail: Bool { !isSuccess(primary?.result) }

    private func isSuccess(_ r: SettingsManager.ConnectionTestResult?) -> Bool {
        if case .success = r { return true }
        return false
    }

    // MARK: - Server Card

    @ViewBuilder
    private func serverCard(isBackup: Bool, outcome: TestOutcome?, isActive: Bool) -> some View {
        let webPort = outcome?.webPort
        let slimPort = outcome?.slimPort
        let host = outcome?.host

        let webDetail = rowDetail(
            label: webPort.map { String(localized: "Web Interface (Port \(String($0)))") } ?? String(localized: "Web Interface"),
            kind: .web,
            result: outcome?.result
        )
        let slimDetail = rowDetail(
            label: slimPort.map { String(localized: "Stream Protocol (Port \(String($0)))") } ?? String(localized: "Stream Protocol"),
            kind: .slim,
            result: outcome?.result
        )

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(isBackup ? "Backup" : "Primary")
                    .font(.headline)
                if isActive {
                    Text("ACTIVE")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.2))
                        .foregroundColor(.green)
                        .cornerRadius(4)
                }
                Spacer()
                if let host = host {
                    Text(host)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            VStack(spacing: 0) {
                TestDetailRow(detail: webDetail)
                TestDetailRow(detail: slimDetail)
            }
        }
        .padding()
        .background(Color(.systemGray6))
        .cornerRadius(12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(cardA11yLabel(isBackup: isBackup, host: host, isActive: isActive, web: webDetail, slim: slimDetail))
    }

    private var backupPlaceholderCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Backup")
                    .font(.headline)
                Spacer()
                Text("Not configured")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Text("Tap Backup Address in the Server settings to configure.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.systemGray6))
        .cornerRadius(12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Backup server is enabled but no address is set. Open Settings to configure.")
    }

    // MARK: - Row Detail Mapping

    private enum RowKind { case web, slim }

    private func rowDetail(label: String, kind: RowKind, result: SettingsManager.ConnectionTestResult?) -> ConnectionTestView.TestDetail {
        if testState == .testing {
            return .init(name: label, status: .testing, message: String(localized: "Testing..."))
        }
        guard let result = result else {
            return .init(name: label, status: .testing, message: String(localized: "Waiting..."))
        }
        switch (kind, result) {
        case (_, .success):
            return .init(name: label, status: .success, message: String(localized: "Connected"))
        case (.web, .webPortFailure):
            return .init(name: label, status: .failure, message: String(localized: "Failed"))
        case (.web, .unreachable(let e)):
            return .init(name: label, status: .failure, message: e)
        case (.slim, .webPortFailure), (.slim, .unreachable):
            return .init(name: label, status: .skipped, message: String(localized: "Skipped"))
        case (.web, .slimProtoPortFailure):
            return .init(name: label, status: .success, message: String(localized: "Connected"))
        case (.slim, .slimProtoPortFailure(let e)):
            return .init(name: label, status: .failure, message: e)
        case (_, .invalidHost(let e)):
            return .init(name: label, status: .failure, message: e)
        case (_, .networkError(let e)):
            return .init(name: label, status: .failure, message: e)
        }
    }

    // MARK: - Accessibility

    private func cardA11yLabel(isBackup: Bool, host: String?, isActive: Bool, web: ConnectionTestView.TestDetail, slim: ConnectionTestView.TestDetail) -> String {
        let hostStr = host ?? String(localized: "address unknown")
        let activeStr = isActive ? " " + String(localized: "Active server.") : ""
        let server = isBackup
            ? String(localized: "Backup server \(hostStr)", comment: "VoiceOver. The address of the server")
            : String(localized: "Primary server \(hostStr)", comment: "VoiceOver. The address of the server")
        return "\(server).\(activeStr) \(web.name): \(statusWord(web.status)). \(slim.name): \(statusWord(slim.status))."
    }

    private func statusWord(_ s: ConnectionTestView.TestDetail.Status) -> String {
        switch s {
        case .testing: return String(localized: "testing", comment: "VoiceOver: state of a connection check")
        case .skipped: return String(localized: "skipped", comment: "VoiceOver: state of a connection check")
        case .success: return String(localized: "connected", comment: "VoiceOver: state of a connection check")
        case .failure: return String(localized: "failed", comment: "VoiceOver: state of a connection check")
        }
    }

    // MARK: - Summary Message

    private var summaryMessage: String {
        switch overallStatus {
        case .idle, .testing:
            return ""
        case .allGreen where !hasBackup:
            return String(localized: "Connection successful. Your LMS server is reachable and ready for streaming.")
        case .allGreen:
            return Self.bothReachable(automaticFailover: automaticFailover)
        case .mixed where isPrimaryFail:
            return "\(String(localized: "Primary: \(fallbackErrorMessage(primary?.result))"))\n\n\(Self.backupStatus(primaryIsActive: primaryIsActive, automaticFailover: automaticFailover))"
        case .mixed:
            return String(localized: "Your primary is working. Backup: \(fallbackErrorMessage(backup?.result))")
        case .allRed where !hasBackup:
            return fallbackErrorMessage(primary?.result)
        case .allRed:
            if case .networkError(let message) = primary?.result {
                return message
            }
            if case .unreachable = primary?.result, case .unreachable = backup?.result {
                return String(localized: "Neither server is reachable. Check your network, VPN, or server addresses. If using a 10.x network, verify Local Network permission in iOS Settings.")
            }
            return "\(String(localized: "Primary: \(fallbackErrorMessage(primary?.result))"))\n\n\(String(localized: "Backup: \(fallbackErrorMessage(backup?.result))"))"
        }
    }

    static func bothReachable(automaticFailover: Bool) -> String {
        automaticFailover
            ? String(localized: "Both servers reachable. LyrPlay switches to the other one if yours becomes unavailable.")
            : String(localized: "Both servers reachable. Automatic Failover is off: use Switch to change servers.")
    }

    /// What the app does now that the primary failed the test and the backup
    /// passed it. The test itself switches nothing.
    static func backupStatus(primaryIsActive: Bool, automaticFailover: Bool) -> String {
        if !primaryIsActive {
            return String(localized: "The backup works, and LyrPlay is set to it. Tap Switch to go back to the primary.")
        }
        if automaticFailover {
            return String(localized: "The backup works. LyrPlay still uses the primary, and switches to the backup if it cannot connect.")
        }
        return String(localized: "The backup works, but LyrPlay still uses the primary and Automatic Failover is off. Tap Switch to use the backup.")
    }

    private func fallbackErrorMessage(_ result: SettingsManager.ConnectionTestResult?) -> String {
        guard let result = result else { return "" }
        switch result {
        case .success:
            return ""
        case .webPortFailure(let failure):
            return failure.message
        case .slimProtoPortFailure:
            return String(localized: "Web interface is accessible but streaming protocol failed. Check if SlimProto is enabled in LMS.")
        case .invalidHost:
            return String(localized: "Check the address and ports.")
        case .unreachable:
            return String(localized: "The server could not be reached. Check that it is running and that the address and web port are right.")
        case .networkError(let msg):
            return msg
        }
    }

    // MARK: - Run Test

    private func runTest() {
        testState = .testing
        primary = nil
        backup = nil

        testTask = Task {
            async let p = testPrimary()
            async let b: TestOutcome? = testBackup?()
            let (primaryOutcome, backupOutcome) = await (p, b)

            if Task.isCancelled { return }

            await MainActor.run {
                primary = primaryOutcome
                backup = backupOutcome
                testState = .completed
            }
        }
    }
}

// MARK: - Preview
struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView()
    }
}

// MARK: - Backup Server Configuration View
struct BackupServerConfigView: View {
    @StateObject private var settings = SettingsManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var backupHost: String = ""
    @State private var backupWebPort: String = "9000"
    @State private var backupSlimPort: String = "3483"
    /// Login fields and HTTPS toggles, with the saved server they are for.
    @State private var login = ServerEditorLogin()
    @State private var hasChanges = false
    @State private var validationErrors: [String] = []
    @State private var showingConnectionTest = false

    private var webPortInt: Int? { Int(backupWebPort) }
    private var slimPortInt: Int? { Int(backupSlimPort) }
    private var trimmedHost: String { backupHost.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canTestConnection: Bool {
        !trimmedHost.isEmpty && webPortInt != nil && slimPortInt != nil
    }
    
    var body: some View {
        Form {
            Section(header: Text("Backup Server Address")) {
                TextField("192.168.1.101 or backup.local", text: $backupHost)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .onChange(of: backupHost) { _ in
                        hasChanges = true
                        updateLoginForAddress()
                    }
                
                Text("Enter the IP address or hostname of your backup LMS server.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Section(header: Text("Backup Server Ports")) {
                HStack {
                    Text("Web Port:")
                    Spacer()
                    TextField("9000", text: $backupWebPort)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.numberPad)
                        .frame(width: 80)
                        .onChange(of: backupWebPort) { _ in
                            hasChanges = true
                            updateLoginForAddress()
                        }
                }

                HStack {
                    Text("Stream Port:")
                    Spacer()
                    TextField("3483", text: $backupSlimPort)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.numberPad)
                        .frame(width: 80)
                        .onChange(of: backupSlimPort) { _ in hasChanges = true }
                }
            }

            Section(header: Text("Authentication (Optional)")) {
                TextField("Username", text: $login.fields.username)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textContentType(.username)
                    .onChange(of: login.fields.username) { _ in hasChanges = true }

                SecureField("Password", text: $login.fields.password)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .textContentType(.password)
                    .onChange(of: login.fields.password) { _ in hasChanges = true }

                Text("Leave blank if your backup server doesn't require authentication.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if login.savedLoginIsSetAside {
                    Text("Different server: enter its login. The login saved for \(login.saved.host) is not used for it.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                if !login.fields.username.isEmpty {
                    Button("Clear Credentials") {
                        login.fields = ServerLoginFields()
                        hasChanges = true
                    }
                    .foregroundColor(.red)
                }
            }

            Section(header: Text("Web Security")) {
                Toggle("Use HTTPS for web interface", isOn: $login.transport.useHTTPS)
                    .onChange(of: login.transport.useHTTPS) { _ in hasChanges = true }

                Toggle("Allow self-signed certificate", isOn: $login.transport.allowSelfSignedCert)
                    .disabled(!login.transport.useHTTPS)
                    .onChange(of: login.transport.allowSelfSignedCert) { _ in hasChanges = true }

                Text("Warning: SlimProto stream/control port remains unencrypted even when HTTPS is enabled.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if !validationErrors.isEmpty {
                Section(header: Text("Validation Errors")) {
                    ForEach(validationErrors, id: \.self) { error in
                        Text(error)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                }
            }

            Section {
                Button("Test Connection") {
                    showingConnectionTest = true
                }
                .disabled(!canTestConnection)
            }
        }
        .navigationTitle("Backup Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Save") {
                    saveSettings()
                }
                .disabled(!hasChanges)
            }
        }
        .onAppear {
            loadCurrentSettings()
        }
        .onReceive(settings.objectWillChange) { _ in
            // As in ServerConfigView.
            DispatchQueue.main.async { syncWithSavedServer() }
        }
        // Unlike ServerConfigView (typed host + saved ports), this tests typed host
        // AND typed ports — backup ports are editable on this screen.
        .sheet(isPresented: $showingConnectionTest) {
            ConnectionTestSheet(
                testPrimary: {
                    let host = trimmedHost
                    let web = webPortInt ?? settings.backupServerWebPort
                    let slim = slimPortInt ?? settings.backupServerSlimProtoPort
                    let fields = login.login(forHost: host, webPort: web)
                    let auth = SettingsManager.generateAuthHeader(username: fields.username, password: fields.password)
                    let r = await settings.testConnection(
                        host: host,
                        webPort: web,
                        slimProtoPort: slim,
                        webUseHTTPS: login.transport.useHTTPS,
                        allowSelfSignedCert: login.transport.allowSelfSignedCert,
                        authHeader: auth
                    )
                    return (host, web, slim, r)
                },
                testBackup: nil,
                primaryIsActive: true,
                backupLabel: nil,
                primaryIsBackup: true
            )
        }
    }

    private func loadCurrentSettings() {
        backupHost = settings.backupServerHost
        backupWebPort = String(settings.backupServerWebPort)
        backupSlimPort = String(settings.backupServerSlimProtoPort)
        login = ServerEditorLogin(saved: .backup(settings))
        // As in ServerConfigView: loading the form is not an edit.
        DispatchQueue.main.async { hasChanges = false }
    }

    /// As ServerConfigView.updateLoginForAddress, for host and web port. A
    /// web port that is not a number yet leaves the fields as they are.
    private func updateLoginForAddress() {
        guard let webPortInt else { return }
        login.endpointChanged(host: backupHost, webPort: webPortInt)
    }

    private func syncWithSavedServer() {
        var next = login
        next.savedChanged(to: .backup(settings), formHost: backupHost, formWebPort: webPortInt)
        guard next != login else { return }
        let hadChanges = hasChanges
        login = next
        if !hadChanges { DispatchQueue.main.async { hasChanges = false } }
    }

    private func saveSettings() {
        validationErrors.removeAll()
        
        let trimmedHost = backupHost.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if trimmedHost.isEmpty {
            validationErrors.append(String(localized: "Backup server address is required"))
            return
        }
        guard let newHost = LMSConnections.host(fromTyped: trimmedHost) else {
            validationErrors.append(LMSConnections.invalidHostMessage)
            return
        }
        
        guard let webPortInt = Int(backupWebPort), webPortInt > 0, webPortInt < 65536 else {
            validationErrors.append(String(localized: "Web port must be between 1 and 65535"))
            return
        }
        
        guard let slimPortInt = Int(backupSlimPort), slimPortInt > 0, slimPortInt < 65536 else {
            validationErrors.append(String(localized: "Stream port must be between 1 and 65535"))
            return
        }
        
        // See ServerConfigView.validateAndSave (bd 92bz.13).
        let fields = login.login(forHost: trimmedHost, webPort: webPortInt)
        settings.applyLoginCarry(for: .backup, newHost: newHost, newWebPort: webPortInt)
        settings.backupServerHost = newHost
        settings.backupServerWebPort = webPortInt
        settings.backupServerSlimProtoPort = slimPortInt
        settings.backupServerUsername = fields.username.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.backupServerPassword = fields.password
        settings.backupServerWebUseHTTPS = login.transport.useHTTPS
        settings.backupServerAllowSelfSignedCert = login.transport.allowSelfSignedCert
        settings.saveSettings()
        hasChanges = false
        
        presentationMode.wrappedValue.dismiss()
    }
}



// MARK: - Server Discovery Settings View
struct ServerDiscoverySettingsView: View {
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var discoveryManager = ServerDiscoveryManager()
    @Environment(\.presentationMode) var presentationMode
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var signInAfterAlert = false
    @State private var showingSignIn = false
    
    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                // Title and description
                VStack(spacing: 16) {
                    Text("Discover LMS Servers")
                        .font(.title2)
                        .fontWeight(.semibold)
                    
                    Text("Search for Lyrion Music Servers on your local network using UDP broadcast discovery.")
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top)
                
                // Discovery button
                Button(action: startDiscovery) {
                    HStack {
                        if discoveryManager.isDiscovering {
                            ProgressView()
                                .scaleEffect(0.8)
                                .progressViewStyle(CircularProgressViewStyle())
                            Text("Searching...")
                        } else {
                            Image(systemName: "magnifyingglass")
                            Text("Find Servers")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.blue)
                    .foregroundColor(.white)
                    .cornerRadius(10)
                }
                .disabled(discoveryManager.isDiscovering)
                .padding(.horizontal)
                
                // Discovered servers
                if !discoveryManager.discoveredServers.isEmpty {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Found Servers")
                            .font(.headline)
                            .padding(.horizontal)
                        
                        ForEach(discoveryManager.discoveredServers) { server in
                            ServerDiscoveryRow(server: server) {
                                selectServer(server)
                            }
                            // One selection at a time: a slow reply for an
                            // earlier tap must not overwrite a newer one.
                            .disabled(discoveryManager.validatingServerID != nil)
                        }
                    }
                    .padding(.top)
                }
                
                if discoveryManager.discoveredServers.isEmpty && !discoveryManager.isDiscovering {
                    Text("No servers found. Make sure your LMS server is running and on the same network.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                
                Spacer()
            }
            .background(
                // Opened after picking a password-protected server.
                NavigationLink(destination: ServerConfigView(), isActive: $showingSignIn) { EmptyView() }
                    .hidden()
            )
            .navigationTitle("Server Discovery")
            .navigationBarItems(trailing: Button("Done") {
                presentationMode.wrappedValue.dismiss()
            })
        }
        .alert("Server Selected", isPresented: $showingAlert) {
            Button("OK") {
                if signInAfterAlert {
                    signInAfterAlert = false
                    showingSignIn = true
                }
            }
        } message: {
            Text(alertMessage)
        }
        .onAppear {
            startDiscovery()
        }
        .onDisappear {
            discoveryManager.stopDiscovery()
        }
    }
    
    private func startDiscovery() {
        discoveryManager.startDiscovery()
    }
    
    private func selectServer(_ server: DiscoveredServer) {
        // Validate server first
        discoveryManager.validateServer(server) { validation in
            guard validation != .notLMS else {
                alertMessage = String(localized: "Unable to connect to server '\(server.name)' at \(server.host). Please try another server.")
                showingAlert = true
                return
            }

            // Save to settings. The stored login and HTTPS settings stay only
            // when this is the server they were saved for (bd 92bz.13).
            settings.selectDiscoveredServer(host: server.host, webPort: server.port)

            if validation == .needsSignIn && settings.serverUsername.isEmpty {
                // Password-protected server and no login for it: lead the
                // user to the login fields instead of closing.
                signInAfterAlert = true
                alertMessage = String(localized: "Server '\(server.name)' at \(server.host) has been selected. It has password protection on: enter its username and password on the next screen.")
                showingAlert = true
            } else {
                alertMessage = String(localized: "Server '\(server.name)' at \(server.host) has been selected and saved to your settings.")
                showingAlert = true

                // Auto-dismiss after selection
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    presentationMode.wrappedValue.dismiss()
                }
            }
        }
    }
}

// MARK: - Server Discovery Row
struct ServerDiscoveryRow: View {
    let server: DiscoveredServer
    let onSelect: () -> Void
    
    var body: some View {
        Button(action: onSelect) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(server.name)
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text(verbatim: "\(server.host):\(server.port)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                Image(systemName: "chevron.right")
                    .foregroundColor(.blue)
            }
            .padding()
            .background(Color(.systemGray6))
            .cornerRadius(8)
        }
        .buttonStyle(PlainButtonStyle())
        .padding(.horizontal)
    }
}

// MARK: - Audio Format Configuration View
struct AudioFormatConfigView: View {
    @StateObject private var settings = SettingsManager.shared
    @EnvironmentObject private var coordinator: SlimProtoCoordinator
    @Environment(\.presentationMode) var presentationMode
    @State private var isReconnecting = false
    @State private var editedFormatCodes: String = ""

    var body: some View {
        Form {
            Section(header: Text("Audio Format Selection"),
                   footer: Text("Changes require reconnection to take effect. Higher quality formats may use more bandwidth.\n\nWith a Lossless format, DSD files (DSF, DFF) come from the server as they are and are converted to PCM on this device. They are large: about 40 MB a minute, more for DSD128.")) {

                ForEach(SettingsManager.AudioFormat.allCases, id: \.self) { format in
                    Button(action: {
                        selectFormat(format)
                    }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(format.displayName)
                                        .font(.body)
                                        .foregroundColor(.primary)

                                    if settings.audioFormat == format {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                    }
                                }

                                Text(format.description)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.leading)
                            }

                            if settings.audioFormat != format {
                                Spacer()
                            }
                        }
                    }
                    .disabled(isReconnecting)
                    .buttonStyle(PlainButtonStyle())
                }
            }

            // Custom Format Codes Editor (only shown when Custom is selected)
            if settings.audioFormat == .custom {
                Section(header: Text("Custom Format Codes"),
                       footer: Text("Common codes: flc (FLAC), wav, pcm, mp3, aac, ogg, ops (Opus), alc (ALAC)")) {

                    VStack(alignment: .leading, spacing: 12) {
                        TextField("flc,wav,mp3,aac", text: $editedFormatCodes)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .font(.system(.body, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)

                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Active codes:")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text(settings.activeFormatCodes)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.blue)
                            }

                            Spacer()

                            Button(action: applyCustomFormatCodes) {
                                HStack {
                                    if isReconnecting {
                                        ProgressView()
                                            .scaleEffect(0.7)
                                    }
                                    Text("Apply")
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(editedFormatCodes != settings.customFormatCodes ? Color.blue : Color.gray)
                                .foregroundColor(.white)
                                .cornerRadius(8)
                            }
                            .disabled(isReconnecting || editedFormatCodes == settings.customFormatCodes)
                        }
                    }
                }
            }

            Section(header: Text("Server Setup")) {
                // Easy Setup: MobileTranscode Plugin
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "wrench.and.screwdriver.fill")
                            .foregroundColor(.orange)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Easy Setup: MobileTranscode Plugin")
                                .font(.body)
                                .fontWeight(.semibold)

                            Text("Install from: Server Settings → Manage Plugins → 3rd Party → MobileTranscode Plugin")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Text("Automatically configures FLAC, Opus & OGG Vorbis")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Text("Note: Opus format requires opus-tools installed on your server")
                                .font(.caption2)
                                .foregroundColor(.orange)
                                .padding(.top, 2)
                        }
                    }
                }
                .padding(.vertical, 4)

                // Manual setup fallback
                Link(destination: URL(string: "https://github.com/mtxmiller/LyrPlay")!) {
                    HStack {
                        Image(systemName: "book")
                            .foregroundColor(.blue)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Manual Setup Instructions")
                                .font(.body)
                                .foregroundColor(.blue)

                            Text("Advanced: Configure transcoding manually")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                            .foregroundColor(.blue)
                    }
                }
                .padding(.top, 4)
            }
            
            if isReconnecting {
                Section {
                    HStack {
                        ProgressView()
                            .scaleEffect(0.8)
                        Text("Reconnecting with new format...")
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Audio Format")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Initialize editor with current custom format codes
            editedFormatCodes = settings.customFormatCodes
        }
    }

    private func selectFormat(_ format: SettingsManager.AudioFormat) {
        guard settings.audioFormat != format else { return }

        // Capture previous format BEFORE changing
        let previousFormat = settings.audioFormat

        settings.audioFormat = format

        // If switching to custom, copy previous format's codes as starting point
        if format == .custom && settings.customFormatCodes.isEmpty {
            let defaultCodes = previousFormat.capabilities.isEmpty ? "mp3,aac" : previousFormat.capabilities
            settings.customFormatCodes = defaultCodes
            editedFormatCodes = defaultCodes
        }

        settings.saveSettings()
        coordinator.audioFormatSettingChanged()

        // Restart connection if currently connected
        if coordinator.isConnected {
            Task {
                await MainActor.run {
                    isReconnecting = true
                }

                await coordinator.restartConnection()

                await MainActor.run {
                    isReconnecting = false
                }
            }
        }
    }

    private func applyCustomFormatCodes() {
        guard !editedFormatCodes.isEmpty else { return }

        settings.customFormatCodes = editedFormatCodes
        settings.saveSettings()
        coordinator.audioFormatSettingChanged()  // the first code is the copies' guess

        // Restart connection if connected
        if coordinator.isConnected {
            Task {
                await MainActor.run {
                    isReconnecting = true
                }

                await coordinator.restartConnection()

                await MainActor.run {
                    isReconnecting = false
                }
            }
        }
    }
}

// MARK: - Icon Preview View (Pre-purchase)
struct IconPreviewView: View {
    @ObservedObject private var purchaseManager = PurchaseManager.shared
    @Environment(\.presentationMode) var presentationMode
    var onPurchaseError: ((Error) -> Void)?

    let columns = [
        GridItem(.flexible(), alignment: .top),
        GridItem(.flexible(), alignment: .top),
        GridItem(.flexible(), alignment: .top)
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Header text
                    Text("Preview all 11 premium icon designs. Purchase to customize your home screen.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.horizontal)
                        .padding(.top, 8)

                    // Icon grid preview
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(AppIconManager.AppIcon.allCases) { icon in
                            IconPreviewButton(icon: icon)
                        }
                    }
                    .padding()
                }
            }

            // Purchase footer
            VStack(spacing: 12) {
                Divider()

                if purchaseManager.isPurchasing {
                    ProgressView("Processing...")
                        .padding()
                } else {
                    Button(action: {
                        Task {
                            let success = await purchaseManager.purchase(.iconPack)
                            if success {
                                // Dismiss and go to picker
                                presentationMode.wrappedValue.dismiss()
                            } else if let error = purchaseManager.purchaseError {
                                onPurchaseError?(error)
                            }
                        }
                    }) {
                        HStack {
                            Image(systemName: "sparkles")
                            Text("Get Icon Pack - \(purchaseManager.iconPackPrice)")
                                .fontWeight(.medium)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.purple.opacity(0.1))
                        .foregroundColor(.purple)
                        .cornerRadius(12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.purple.opacity(0.3), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal)

                    Text("Support LyrPlay development")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.bottom)
            .background(Color(UIColor.systemGroupedBackground))
        }
        .task {
            // The first load failed (offline): the price is only a guess until this one.
            if purchaseManager.iconPackProduct == nil { await purchaseManager.loadProducts() }
        }
        .navigationTitle("Premium Icons")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Icon Preview Button (Non-interactive preview)
struct IconPreviewButton: View {
    let icon: AppIconManager.AppIcon

    var body: some View {
        VStack(spacing: 8) {
            // Icon preview
            if let uiImage = loadIconImage(for: icon) {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                // Fallback placeholder
                RoundedRectangle(cornerRadius: 16)
                    .fill(LinearGradient(
                        colors: icon == .default ? [.blue, .purple] : [.purple, .pink],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .aspectRatio(1, contentMode: .fit)
                    .overlay(
                        Text(String(icon.displayName.prefix(1)))
                            .font(.system(size: 40, weight: .bold))
                            .foregroundColor(.white)
                    )
            }

            // Icon name
            VStack(spacing: 2) {
                Text(icon.displayName)
                    .font(.caption)
                    .foregroundColor(.primary)

                Text(icon.description)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(minHeight: 48, alignment: .top)
        }
    }

    private func loadIconImage(for icon: AppIconManager.AppIcon) -> UIImage? {
        if icon == .default {
            if let iconsDictionary = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
               let primaryIconDict = iconsDictionary["CFBundlePrimaryIcon"] as? [String: Any],
               let iconFiles = primaryIconDict["CFBundleIconFiles"] as? [String],
               let lastIcon = iconFiles.last {
                return UIImage(named: lastIcon)
            }
        }
        let assetName = icon.previewImageName
        return UIImage(named: assetName)
    }
}

// MARK: - Icon Picker View (Post-purchase)
struct IconPickerView: View {
    @ObservedObject private var appIconManager = AppIconManager.shared
    @State private var showingError = false
    @State private var errorMessage = ""
    @Environment(\.presentationMode) var presentationMode

    let columns = [
        GridItem(.flexible(), alignment: .top),
        GridItem(.flexible(), alignment: .top),
        GridItem(.flexible(), alignment: .top)
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(AppIconManager.AppIcon.allCases) { icon in
                    IconButton(
                        icon: icon,
                        isSelected: icon == appIconManager.currentIcon
                    ) {
                        Task {
                            do {
                                try await appIconManager.setIcon(icon)
                            } catch {
                                errorMessage = error.localizedDescription
                                showingError = true
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("Choose Icon")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Error", isPresented: $showingError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorMessage)
        }
    }
}

// MARK: - Icon Button
struct IconButton: View {
    let icon: AppIconManager.AppIcon
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                // Icon preview
                ZStack(alignment: .topTrailing) {
                    // Try to load the actual app icon image
                    if let uiImage = loadIconImage(for: icon) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                    } else {
                        // Fallback to placeholder
                        RoundedRectangle(cornerRadius: 16)
                            .fill(LinearGradient(
                                colors: icon == .default ? [.blue, .purple] : [.purple, .pink],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ))
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(
                                Text(String(icon.displayName.prefix(1)))
                                    .font(.system(size: 40, weight: .bold))
                                    .foregroundColor(.white)
                            )
                    }

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .background(Circle().fill(Color.white))
                            .font(.title2)
                            .offset(x: 8, y: -8)
                    }
                }

                // Icon name
                VStack(spacing: 2) {
                    Text(icon.displayName)
                        .font(.caption)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .foregroundColor(.primary)

                    Text(icon.description)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                .frame(minHeight: 48, alignment: .top)
            }
        }
        .buttonStyle(.plain)
    }

    // Try to load the actual icon from the asset catalog
    private func loadIconImage(for icon: AppIconManager.AppIcon) -> UIImage? {
        // For default icon, try to get the current app icon
        if icon == .default {
            if let iconsDictionary = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
               let primaryIconDict = iconsDictionary["CFBundlePrimaryIcon"] as? [String: Any],
               let iconFiles = primaryIconDict["CFBundleIconFiles"] as? [String],
               let lastIcon = iconFiles.last {
                return UIImage(named: lastIcon)
            }
        }

        // Try loading from asset catalog using the icon name
        let assetName = icon.previewImageName
        if let image = UIImage(named: assetName) {
            return image
        }

        // Try loading from the alternate icon bundle location
        // Alternate icons are typically in the app bundle root, not asset catalogs
        return nil
    }
}
