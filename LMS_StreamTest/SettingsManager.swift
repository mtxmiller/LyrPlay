// File: SettingsManager.swift
// UPDATED: Native FLAC support with StreamingKit
import Foundation
import Combine
import Network
import os.log
import UIKit

class SettingsManager: ObservableObject {
    private let logger = OSLog(subsystem: "com.lmsstream", category: "SettingsManager")
    
    // MARK: - Published Properties
    @Published var serverHost: String = ""
    @Published var serverWebPort: Int = 9000
    @Published var serverWebUseHTTPS: Bool = false
    @Published var serverAllowSelfSignedCert: Bool = false
    @Published var serverSlimProtoPort: Int = 3483
    @Published var playerName: String = ""
    @Published var connectionTimeout: TimeInterval = 8.0
    // CBass-specific buffer settings for FLAC stability tuning
    @Published var flacBufferSeconds: Int = 15  // FLAC playback buffer duration (was 20s hardcoded)
    @Published var networkBufferKB: Int = 512   // Network buffer size in KB (was 512KB hardcoded)
    @Published var isConfigured: Bool = false
    @Published var iOSPlayerFocus: Bool = false
    @Published var showFallbackSettingsButton: Bool = true
    @Published var shouldReloadWebView: Bool = false
    @Published var backupServerHost: String = ""
    @Published var backupServerWebPort: Int = 9000
    @Published var backupServerWebUseHTTPS: Bool = false
    @Published var backupServerAllowSelfSignedCert: Bool = false
    @Published var backupServerSlimProtoPort: Int = 3483
    @Published var isBackupServerEnabled: Bool = false
    @Published var automaticFailoverEnabled: Bool = true
    @Published var currentActiveServer: ServerType = .primary
    @Published var audioFormat: AudioFormat = SettingsManager.defaultAudioFormat
    @Published var enableAppOpenRecovery: Bool = true  // Resume position when app returns from background

    /// Hidden developer switch (no UI): reconnect with squeezelite's HELO
    /// reconnect bit, so LMS keeps the session through a network drop. Off =
    /// the old fresh HELO (LMS restarts or stops the stream on reconnect).
    /// Set with `defaults write elm.LMS-StreamTest SeamlessReconnect -bool NO`
    /// or the launch argument `-SeamlessReconnect NO`.
    var seamlessReconnect: Bool {
        // integer/bool(forKey:) also parse launch arguments, which arrive as strings.
        UserDefaults.standard.object(forKey: "SeamlessReconnect") == nil
            ? true : UserDefaults.standard.bool(forKey: "SeamlessReconnect")
    }

    /// The hidden switches given as launch arguments (Xcode scheme, devicectl,
    /// simctl) are kept, so a later launch from the home screen still has them.
    /// `-Lifeboat 0` / `-SeamlessReconnect YES` turn them back.
    private func persistDeveloperSwitchesFromLaunchArguments() {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let value = args["Lifeboat"] {
            let mode = Int("\(value)") ?? 0
            UserDefaults.standard.set(mode, forKey: "Lifeboat")
            os_log(.info, log: logger, "🛠️ Lifeboat mode %d saved from launch arguments", mode)
        }
        if let value = args["SeamlessReconnect"] {
            let on = ["1", "yes", "true"].contains("\(value)".lowercased())
            UserDefaults.standard.set(on, forKey: "SeamlessReconnect")
            os_log(.info, log: logger, "🛠️ Seamless reconnect %{public}s saved from launch arguments", on ? "ON" : "OFF")
        }
    }

    /// Offline playback ("Keep Playing Offline"): download the queue ahead
    /// to play through a dead spot. 0 = off, 1 = download on Wi-Fi only,
    /// 2 = always. Launch argument `-Lifeboat 2`.
    var lifeboatMode: Int {
        get { UserDefaults.standard.integer(forKey: "Lifeboat") }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "Lifeboat")
        }
    }

    static let lifeboatMinuteChoices = [15, 30, 60, 120]

    /// How much music ahead to keep downloaded, in minutes.
    var lifeboatMinutes: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: "LifeboatMinutes")
            return Self.lifeboatMinuteChoices.contains(value) ? value : 30
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "LifeboatMinutes")
        }
    }
    @Published var keepScreenAwake: Bool = SettingsManager.keepScreenAwakeDefault  // Prevent screen sleep during playback
    @Published var fixOutputAt100Percent: Bool = SettingsManager.fixOutputAt100PercentDefault  // Lock LMS player at 100% — TV/AVR owns volume
    /// tvOS: switch the HDMI output to each track's sample rate (GH #150). Off
    /// keeps the fixed 48 kHz: every switch makes the TV/receiver renegotiate
    /// (a second or more of silence, a cut first note). iOS always matches.
    @Published var matchOutputSampleRate: Bool = false
    @Published var experimentalRateMatching: Bool = true  // Multi-room sync drift via BASS_ATTRIB_FREQ rate matching (kill switch)
    @Published var hardwareVolumeButtonsEnabled: Bool = false  // iOS: forward hardware volume buttons to the selected external player (GH#75) — default OFF, opt-in while hardened
    /// tvOS Library tab: set of `LibraryShelf` rawValues that the user has
    /// enabled. Defaults to `LibraryShelf.defaultEnabled` on first run.
    /// Persisted as a sorted comma-separated rawValue list in UserDefaults
    /// so the on-disk shape stays human-readable.
    @Published var enabledLibraryShelves: Set<String> = SettingsManager.defaultEnabledLibraryShelves
    /// tvOS Library tab: show the Browse row (Albums / Artists / Genres /
    /// New Music / Playlists) above the shelves (bd zxy7, GH #104). Its own
    /// Bool, not an `enabledLibraryShelves` key, so it defaults ON for users
    /// who already have a saved shelf selection.
    @Published var showBrowseShelf: Bool = true
    /// tvOS Library tab: plugin-contributed shelf registry from the LMS
    /// server's `home-extra-3rdparty` call. In-memory only — re-fetched per
    /// server. `pluginExtraRegistryToken` records which server-token it
    /// belongs to so a server change invalidates it without an explicit clear.
    @Published var pluginExtraRegistry: [PluginExtraRegistration] = []
    /// Server-token the current `pluginExtraRegistry` was fetched under.
    /// nil = never fetched. Mismatch with `serverToken` = stale, refetch.
    var pluginExtraRegistryToken: String? = nil
    /// tvOS Library tab: last `serverstatus.lastscan` value observed per
    /// server-token. Drives the refresh-on-rescan check — unchanged lastscan
    /// means the library hasn't been rescanned, so the cached shelves stand.
    /// In-memory only (app restart re-fetches once, same as today).
    var lastSeenLastScan: [String: Int64] = [:]
    /// tvOS Library tab: timestamp of the last shelf fetch per server-token.
    /// Plugin shelves (home-extra-3rdparty — 1001 Albums, Spotty rows) change
    /// server-side without a rescan, so an unchanged lastscan alone must not
    /// keep the cache alive forever (bd 3xn). In-memory only.
    var lastShelfFetchDate: [String: Date] = [:]
    /// Plugin shelf keys (`plugin:<id>`) the app has discovered before.
    /// Used to apply first-run enable defaults only to genuinely-new plugin
    /// shelves. Persisted alongside `enabledLibraryShelves`.
    @Published var seenPluginShelfKeys: Set<String> = []
    @Published var maxSampleRate: Int = 192000  // Max sample rate for server transcoding (192000 = no limit)
    /// Gain BASSDSD applies when it converts DSD to PCM, in dB: 0 or 6.
    /// +6 dB puts a disc mastered to the SACD reference level at full scale
    /// (BASSDSD's own default), but a hotter disc then clips. 0 dB cannot
    /// clip and is 6 dB quieter. iOS only (bd xysc).
    @Published var dsdGainDB: Int = 0
    @Published var customFormatCodes: String = ""  // User-defined format codes (e.g., "flc,wav,mp3") - used when audioFormat == .custom

    // MARK: - Authentication Properties
    @Published var serverUsername: String = ""
    @Published var serverPassword: String = ""
    @Published var backupServerUsername: String = ""
    @Published var backupServerPassword: String = ""
    /// The Keychain had something for this server but couldn't be read (a
    /// launch on a locked phone, GH #146). Until it is read, a save must not
    /// write or delete it: the empty fields mean "unknown", not "none".
    private var primaryCredentialsUnreadable = false
    private var backupCredentialsUnreadable = false
    /// Slots whose item couldn't be read while the slot had no saved host:
    /// an orphan, deleted at the next read whatever host is saved by then.
    private var unreadOrphans: Set<KeychainManager.ServerKey> = []
    /// Where the server logins are stored. Tests put in a Keychain with its
    /// own service name.
    var keychain = KeychainManager.shared
    private var protectedDataObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    // MARK: - Read-only Properties
    private(set) var playerMACAddress: String = ""
    private(set) var deviceModel: String = "squeezelite"
    private(set) var deviceModelName: String = "LyrPlay"
    
    
    // MARK: - Server Type Enum
    enum ServerType {
        case primary
        case backup
        
        var displayName: String {
            switch self {
            case .primary: return "Primary"
            case .backup: return "Backup"
            }
        }
    }
    
    // MARK: - Audio Format Enum
    enum AudioFormat: Int {
        case compressed = 0
        case oggVorbis = 1
        case opus = 2
        case flac = 3
        case aacPreferred = 4
        case wavSeekable = 5  // FLAC→WAV transcode for seeking support
        case custom = 6       // User-defined format codes

        // Show all supported formats to users
        static var allCases: [AudioFormat] {
            return [.compressed, .aacPreferred, .oggVorbis, .opus, .flac, .wavSeekable, .custom]
        }

        var displayName: String {
            switch self {
            case .compressed: return String(localized: "Compressed (MP3 preferred)")
            case .aacPreferred: return String(localized: "Compressed (AAC preferred)")
            case .wavSeekable: return String(localized: "Lossless (WAV)")
            case .oggVorbis: return String(localized: "High Quality (OGG Vorbis)")
            case .opus: return String(localized: "Premium Quality (Opus)")
            case .flac: return String(localized: "Lossless (FLAC)")
            case .custom: return String(localized: "Custom Format Codes")
            }
        }

        var description: String {
            switch self {
            case .compressed: return String(localized: "Compressed formats: mp3, aac")
            case .aacPreferred: return String(localized: "Compressed formats: aac, mp3")
            case .wavSeekable: return String(localized: "Lossless (higher data usage): wav, ops, ogg, aac, mp3\(Self.dsdCodes.replacingOccurrences(of: ",", with: ", "))")
            case .oggVorbis: return String(localized: "High quality: ogg, aac, mp3")
            case .opus: return String(localized: "Premium quality: ops, ogg, aac, mp3")
            case .flac: return String(localized: "Lossless: flc, ops, ogg, aac, mp3\(Self.dsdCodes.replacingOccurrences(of: ",", with: ", "))")
            case .custom: return String(localized: "User-defined format codes")
            }
        }

        /// The DSD file types, listed by the lossless presets. LMS sends
        /// a dsf or dff file as it is only to a player that lists that type
        /// (stock LMS has no other rule for DSD), and BASSDSD converts it to
        /// PCM in the app.
        /// Last in the list, so a server rule that makes DSD out of PCM (the
        /// DSDPlayer plugin has such rules) is never picked before FLAC or WAV.
        ///
        /// No preset lists `alc`: an ALAC file streamed as it is plays from
        /// the start, but after a seek LMS sends a rebuilt MP4 that the
        /// decoder ends early (simulator, 2026-12-05). Without `alc` LMS
        /// converts ALAC to the preset's first format it has a rule for.
        static let dsdCodes = ",dsf,dff"

        var capabilities: String {
            switch self {
            case .compressed: return "mp3,aac"
            case .aacPreferred: return "aac,mp3"
            case .wavSeekable: return "wav,ops,ogg,aac,mp3\(Self.dsdCodes)"
            case .oggVorbis: return "ogg,aac,mp3"
            case .opus: return "ops,ogg,aac,mp3"
            case .flac: return "flc,ops,ogg,aac,mp3\(Self.dsdCodes)"
            case .custom: return ""  // Will use customFormatCodes instead
            }
        }
    }
    
    // MARK: - UserDefaults Keys
    private enum Keys {
        static let serverHost = "ServerHost"
        /// A Keychain login that must go but couldn't be deleted yet: it is
        /// not loaded and the delete is tried again at the next read.
        static let serverLoginDiscardPending = "ServerLoginDiscardPending"
        static let backupServerLoginDiscardPending = "BackupServerLoginDiscardPending"
        static let serverWebPort = "ServerWebPort"
        static let serverWebUseHTTPS = "ServerWebUseHTTPS"
        static let serverAllowSelfSignedCert = "ServerAllowSelfSignedCert"
        static let serverSlimProtoPort = "ServerSlimProtoPort"
        static let playerName = "PlayerName"
        static let playerMACAddress = "PlayerMACAddress"
        static let connectionTimeout = "ConnectionTimeout"
        // CBass-specific buffer keys
        static let flacBufferSeconds = "FlacBufferSeconds"
        static let networkBufferKB = "NetworkBufferKB"
        static let isConfigured = "IsConfigured"
        static let settingsVersion = "SettingsVersion"
        static let showFallbackSettingsButton = "ShowFallbackSettingsButton"
        static let backupServerHost = "BackupServerHost"
        static let backupServerWebPort = "BackupServerWebPort"
        static let backupServerWebUseHTTPS = "BackupServerWebUseHTTPS"
        static let backupServerAllowSelfSignedCert = "BackupServerAllowSelfSignedCert"
        static let backupServerSlimProtoPort = "BackupServerSlimProtoPort"
        static let isBackupServerEnabled = "IsBackupServerEnabled"
        static let automaticFailoverEnabled = "AutomaticFailoverEnabled"
        static let currentActiveServer = "CurrentActiveServer"
        static let audioFormat = "AudioFormat"
        static let dsdGainDB = "DSDGainDB"
        static let enableAppOpenRecovery = "EnableAppOpenRecovery"
        static let keepScreenAwake = "KeepScreenAwake"
        static let fixOutputAt100Percent = "FixOutputAt100Percent"
        static let matchOutputSampleRate = "MatchOutputSampleRate"
        static let maxSampleRate = "MaxSampleRate"
        static let customFormatCodes = "CustomFormatCodes"
        static let iOSPlayerFocus = "lyrplay_iOS_Player_Focus"
        static let syncGroupID = "SyncGroupID"  // PHASE 5: Multi-room audio sync group
        static let experimentalRateMatching = "ExperimentalRateMatching"
        static let hardwareVolumeButtonsEnabled = "HardwareVolumeButtonsEnabled"
        static let enabledLibraryShelves = "EnabledLibraryShelves"
        static let showBrowseShelf = "ShowBrowseShelf"
        static let seenPluginShelfKeys = "SeenPluginShelfKeys"
    }
    
    private let currentSettingsVersion = 3 // UPDATED: Increment for AudioFormat enum

    // MARK: - Platform-specific defaults

    /// Default player name shown to LMS when the user hasn't set one. Differentiates
    /// the iOS and tvOS apps so users with both can tell them apart in Material UI.
    private static let defaultPlayerName: String = {
        #if os(tvOS)
        return "tvOS Player"
        #else
        return "iOS Player"
        #endif
    }()

    /// Firmware token in the SlimProto HELO capabilities string. Tells LMS which
    /// LyrPlay platform variant is connecting (useful in server logs / per-player
    /// diagnostics). Same major.minor.patch on both platforms.
    private var firmwareToken: String {
        #if os(tvOS)
        return "v1.0.0-tvOS"
        #else
        return "v1.0.0-iOS"
        #endif
    }

    /// Default audio format for first-run users: lossless-first (FLAC →
    /// flc,ops,ogg,aac,mp3,dsf,dff) on both platforms. FLAC advertises native lossless
    /// with lossy fallbacks, so the server only transcodes when it actually needs
    /// to — a fresh install plays lossless instead of silently transcoding
    /// everything to MP3. Users who want the bandwidth-conservative path can still
    /// pick `.compressed` (mp3,aac) in Settings → Audio Format.
    private static let defaultAudioFormat: AudioFormat = .flac

    /// Default for `keepScreenAwake`. tvOS defaults to ON because the Apple TV
    /// is a plugged-in living-room display where users expect album art to stay
    /// visible during playback (the 2-minute system screensaver is too aggressive
    /// for a music app). iOS defaults to OFF — phones in pockets shouldn't burn
    /// battery keeping the screen awake.
    private static let keepScreenAwakeDefault: Bool = {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }()

    /// Default for `fixOutputAt100Percent`. tvOS defaults to ON: the TV / AVR /
    /// soundbar owns the volume axis, so the LMS player should run at fixed
    /// 100% output (disables software volume attenuation via the
    /// `digitalVolumeControl` per-client preference). iOS defaults to OFF —
    /// phones expect software volume to match the hardware buttons.
    private static let fixOutputAt100PercentDefault: Bool = {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }()

    /// First-run default for `enabledLibraryShelves`. Pulled from the
    /// `LibraryShelf.defaultEnabled` catalog so the catalog stays single-
    /// source-of-truth. iOS reads this too but doesn't render shelves —
    /// harmless.
    private static let defaultEnabledLibraryShelves: Set<String> = {
        Set(LibraryShelf.allCases.filter { $0.defaultEnabled }.map { $0.rawValue })
    }()

    // MARK: - Singleton
    static let shared = SettingsManager()

    private init() {
        loadAtLaunch()
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.reloadUnreadableCredentials()
        }
        // The unlock notification may not reach an app suspended at the time:
        // read again whenever the app comes to the front (review of GH #146).
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.reloadUnreadableCredentials()
        }
    }

    /// Whether files protected until the first unlock can be read. A
    /// property so tests can imitate a launch before the first unlock.
    var isProtectedDataAvailable: () -> Bool = { UIApplication.shared.isProtectedDataAvailable }

    /// True from a launch before the first unlock until the settings are
    /// read again: UserDefaults read as empty then, like the Keychain. While
    /// true nothing is saved (it would replace the stored server addresses
    /// with the empty ones in memory) and no stored login is judged.
    private(set) var settingsStoreUnreadable = false

    /// `SettingsVersion` and the player ID are written by `saveSettings()` at
    /// the end of every launch (since before 1.6.2), so a store without them
    /// has never been read by this app: a fresh install, or not readable yet.
    /// The two differ by whether protected data is available. A locked launch
    /// after the first unlock (GH #146, CarPlay) reads its defaults fine and
    /// has the markers, so it is never in this state.
    static func settingsStoreLooksUnreadable(protectedDataAvailable: Bool, hasHost: Bool, hasLaunchMarkers: Bool) -> Bool {
        !protectedDataAvailable && !hasHost && !hasLaunchMarkers
    }

    /// What a launch reads and writes. Runs again when a store that couldn't
    /// be read at launch becomes readable.
    func loadAtLaunch() {
        loadSettings()
        reloadUnreadableCredentials()   // unlocked between the read and the observer
        if playerMACAddress.isEmpty {
            generateMACAddress()
        }
        if playerName.isEmpty {
            playerName = Self.defaultPlayerName
        }

        // UPDATED: Set FLAC-first priority order with StreamingKit
        // REMOVED: preferredFormats initialization - capabilities hardcoded
        saveSettings()
    }
    
    // MARK: - User-Agent for Web Requests
    /// User-Agent sent on JSON-RPC / CometD HTTP requests. LMS stores this as the player's
    /// `controllerUA` and uses it to decide capability: the "Safari" token matches the server's
    /// `WEBBROWSER_UA_RE` (Slim/Utils/Misc.pm), which makes `canFollowWeblinks()` true and gates
    /// `weblink`-bearing menu items (e.g. the 1001 Albums shelf).
    ///
    /// iOS keeps "Safari": it renders web (its UI is a WebView) and follows weblinks via an in-app
    /// Safari sheet. tvOS drops it: Apple TV has no web browser, so advertising web capability only
    /// makes the server offer weblinks the tvOS client can't open.
    var customUserAgent: String {
        #if os(tvOS)
        return "LyrPlay"
        #else
        return "LyrPlay Safari"
        #endif
    }
    
    // MARK: - Dynamic Capabilities String

    /// The base capabilities (everything except format codes)
    private var baseCapabilities: String {
        return "Model=LyrPlay,AccuratePlayPoints=1,HasDigitalOut=1,HasPolarityInversion=1,Balance=1,Firmware=\(firmwareToken),ModelName=LyrPlay,MaxSampleRate=\(maxSampleRate)"
    }

    /// The format codes portion of capabilities (e.g., "flc,wav,mp3")
    var activeFormatCodes: String {
        if audioFormat == .custom && !customFormatCodes.isEmpty {
            return customFormatCodes
        }
        return audioFormat.capabilities.isEmpty ? "mp3,aac" : audioFormat.capabilities
    }

    /// A stored DSD gain limited to the two values the setting offers.
    static func dsdGain(stored: Int?) -> Int { stored == 6 ? 6 : 0 }

    /// The PCM rate BASSDSD converts DSD to: 88.2 kHz, or 44.1 kHz when
    /// Max Sample Rate is below that.
    static func dsdConversionRate(maxSampleRate: Int) -> Int {
        maxSampleRate >= 88200 ? 88200 : 44100
    }

    /// The full capabilities string sent to the server
    var capabilitiesString: String {
        return "\(baseCapabilities),\(activeFormatCodes)"
    }
    
    // MARK: - Settings Persistence
    private func loadSettings() {
        os_log(.info, log: logger, "Loading settings from UserDefaults")

        settingsStoreUnreadable = Self.settingsStoreLooksUnreadable(
            protectedDataAvailable: isProtectedDataAvailable(),
            hasHost: !(UserDefaults.standard.string(forKey: Keys.serverHost) ?? "").isEmpty,
            hasLaunchMarkers: UserDefaults.standard.object(forKey: Keys.settingsVersion) != nil
                || !(UserDefaults.standard.string(forKey: Keys.playerMACAddress) ?? "").isEmpty)
        if settingsStoreUnreadable {
            os_log(.default, log: logger, "🔒 Settings can't be read yet (before the first unlock) - nothing is saved until they are read again")
        }

        if !settingsStoreUnreadable { migrateSettingsIfNeeded() }
        persistDeveloperSwitchesFromLaunchArguments()
        
        serverHost = UserDefaults.standard.string(forKey: Keys.serverHost) ?? ""
        serverWebPort = UserDefaults.standard.object(forKey: Keys.serverWebPort) as? Int ?? 9000
        serverWebUseHTTPS = UserDefaults.standard.object(forKey: Keys.serverWebUseHTTPS) as? Bool ?? false
        serverAllowSelfSignedCert = UserDefaults.standard.object(forKey: Keys.serverAllowSelfSignedCert) as? Bool ?? false
        serverSlimProtoPort = UserDefaults.standard.object(forKey: Keys.serverSlimProtoPort) as? Int ?? 3483
        playerName = Self.cleanPlayerName(UserDefaults.standard.string(forKey: Keys.playerName) ?? "")
        playerMACAddress = UserDefaults.standard.string(forKey: Keys.playerMACAddress) ?? ""
        connectionTimeout = UserDefaults.standard.object(forKey: Keys.connectionTimeout) as? TimeInterval ?? 10.0
        // Load CBass-specific buffer settings
        flacBufferSeconds = UserDefaults.standard.object(forKey: Keys.flacBufferSeconds) as? Int ?? 15
        networkBufferKB = UserDefaults.standard.object(forKey: Keys.networkBufferKB) as? Int ?? 512
        showFallbackSettingsButton = UserDefaults.standard.object(forKey: Keys.showFallbackSettingsButton) as? Bool ?? true
        backupServerHost = UserDefaults.standard.string(forKey: Keys.backupServerHost) ?? ""
        backupServerWebPort = UserDefaults.standard.object(forKey: Keys.backupServerWebPort) as? Int ?? 9000
        backupServerWebUseHTTPS = UserDefaults.standard.object(forKey: Keys.backupServerWebUseHTTPS) as? Bool ?? false
        backupServerAllowSelfSignedCert = UserDefaults.standard.object(forKey: Keys.backupServerAllowSelfSignedCert) as? Bool ?? false
        backupServerSlimProtoPort = UserDefaults.standard.object(forKey: Keys.backupServerSlimProtoPort) as? Int ?? 3483
        isBackupServerEnabled = UserDefaults.standard.bool(forKey: Keys.isBackupServerEnabled)
        automaticFailoverEnabled = UserDefaults.standard.object(forKey: Keys.automaticFailoverEnabled) as? Bool ?? true
        let activeServerRaw = UserDefaults.standard.integer(forKey: Keys.currentActiveServer)
        currentActiveServer = activeServerRaw == 1 ? .backup : .primary
        // First-run users get the platform default (tvOS: .flac lossless,
        // iOS: .compressed). Existing users keep whatever they had stored.
        if let storedRaw = UserDefaults.standard.object(forKey: Keys.audioFormat) as? Int,
           let stored = AudioFormat(rawValue: storedRaw) {
            audioFormat = stored
        } else {
            audioFormat = Self.defaultAudioFormat
        }
        dsdGainDB = Self.dsdGain(stored: UserDefaults.standard.object(forKey: Keys.dsdGainDB) as? Int)
        enableAppOpenRecovery = UserDefaults.standard.object(forKey: Keys.enableAppOpenRecovery) as? Bool ?? true
        keepScreenAwake = UserDefaults.standard.object(forKey: Keys.keepScreenAwake) as? Bool ?? Self.keepScreenAwakeDefault
        fixOutputAt100Percent = UserDefaults.standard.object(forKey: Keys.fixOutputAt100Percent) as? Bool ?? Self.fixOutputAt100PercentDefault
        matchOutputSampleRate = UserDefaults.standard.bool(forKey: Keys.matchOutputSampleRate)
        maxSampleRate = UserDefaults.standard.object(forKey: Keys.maxSampleRate) as? Int ?? 192000
        customFormatCodes = UserDefaults.standard.string(forKey: Keys.customFormatCodes) ?? ""
        iOSPlayerFocus = UserDefaults.standard.object(forKey: Keys.iOSPlayerFocus) as? Bool ?? false
        experimentalRateMatching = UserDefaults.standard.object(forKey: Keys.experimentalRateMatching) as? Bool ?? true
        hardwareVolumeButtonsEnabled = UserDefaults.standard.object(forKey: Keys.hardwareVolumeButtonsEnabled) as? Bool ?? false
        showBrowseShelf = UserDefaults.standard.object(forKey: Keys.showBrowseShelf) as? Bool ?? true

        // Library shelves: stored as comma-separated rawValues so the on-disk
        // value is greppable. Missing/empty → first-run defaults from the
        // LibraryShelf catalog.
        if let raw = UserDefaults.standard.string(forKey: Keys.enabledLibraryShelves), !raw.isEmpty {
            enabledLibraryShelves = Set(raw.split(separator: ",").map(String.init))
        } else {
            enabledLibraryShelves = Self.defaultEnabledLibraryShelves
        }
        if let raw = UserDefaults.standard.string(forKey: Keys.seenPluginShelfKeys), !raw.isEmpty {
            seenPluginShelfKeys = Set(raw.split(separator: ",").map(String.init))
        } else {
            seenPluginShelfKeys = []
        }

        loadStoredLogins()

        // Published last: ContentView connects when this turns true, and
        // must find the servers and logins already loaded (this load runs
        // again when a store unreadable at launch becomes readable).
        isConfigured = UserDefaults.standard.bool(forKey: Keys.isConfigured)

        os_log(.info, log: logger, "Settings loaded - Host: %{public}s, Player: %{public}s, Configured: %{public}s, Format: %{public}s, AppOpenRecovery: %{public}s",
               serverHost, playerName, isConfigured ? "YES" : "NO", String(describing: audioFormat), enableAppOpenRecovery ? "ON" : "OFF")
    }
    
    /// The launch-time read of both server logins (after the addresses are
    /// loaded: a login is only used for the server it was saved for).
    func loadStoredLogins() {
        serverUsername = ""
        serverPassword = ""
        backupServerUsername = ""
        backupServerPassword = ""
        primaryCredentialsUnreadable = false
        backupCredentialsUnreadable = false
        unreadOrphans = []

        // Load credentials from Keychain
        switch storedLogin(for: .primary) {
        case let .found(username, password, _):
            serverUsername = username
            serverPassword = password
            os_log(.info, log: logger, "✅ Loaded primary server credentials from Keychain (username: %{public}s)", username)
        case .unavailable:
            primaryCredentialsUnreadable = true
            os_log(.default, log: logger, "🔒 Primary server credentials can't be read yet (phone locked?) - kept, read again on unlock")
        case .notFound:
            break
        }

        // Rig seed: credentials written to the defaults domain (`defaults write …
        // ServerUsername/ServerPassword`, like the other settings the smoke
        // harness seeds) are adopted once, moved to the Keychain and removed
        // from the defaults so they never stay there in plain text.
        if serverUsername.isEmpty, !primaryCredentialsUnreadable,
           let seededUser = UserDefaults.standard.string(forKey: "ServerUsername"), !seededUser.isEmpty {
            serverUsername = seededUser
            serverPassword = UserDefaults.standard.string(forKey: "ServerPassword") ?? ""
            if keychain.save(username: serverUsername, password: serverPassword, for: .primary,
                             endpoint: currentLoginEndpoint(for: .primary)) {
                setDiscardPending(false, for: .primary)
            }
            UserDefaults.standard.removeObject(forKey: "ServerUsername")
            UserDefaults.standard.removeObject(forKey: "ServerPassword")
            os_log(.info, log: logger, "🛠️ Primary server credentials seeded from defaults (user: %{public}s)", seededUser)
        }

        switch storedLogin(for: .backup) {
        case let .found(username, password, _):
            backupServerUsername = username
            backupServerPassword = password
            os_log(.info, log: logger, "✅ Loaded backup server credentials from Keychain (username: %{public}s)", username)
        case .unavailable:
            backupCredentialsUnreadable = true
            os_log(.default, log: logger, "🔒 Backup server credentials can't be read yet (phone locked?) - kept, read again on unlock")
        case .notFound:
            break
        }
    }

    enum CredentialWrite: Equatable { case save, delete, keep }

    /// What a settings save does with one server's Keychain item. An empty
    /// username normally means "no login" and deletes it; after a load that
    /// couldn't read the item it only means "not read yet" (GH #146).
    static func credentialWrite(username: String, unreadable: Bool) -> CredentialWrite {
        if !username.isEmpty { return .save }
        return unreadable ? .keep : .delete
    }

    enum LoginCarry: Equatable { case keep, forget }

    /// One LMS server as the login sees it: host (case, surrounding spaces
    /// and IPv6 brackets ignored) and web port. Two servers can share one host (lms +
    /// lms-demo on one machine), so the port counts.
    static func loginEndpoint(host: String, webPort: Int) -> String {
        let host = LMSConnections.host(fromTyped: host) ?? host.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(host.lowercased()):\(webPort)"
    }

    static func isSameServer(host: String, webPort: Int, asHost otherHost: String, webPort otherWebPort: Int) -> Bool {
        loginEndpoint(host: host, webPort: webPort) == loginEndpoint(host: otherHost, webPort: otherWebPort)
    }

    /// What happens to a server's stored login when its address is saved
    /// (bd 92bz.13). A login belongs to one host + web port: it stays for the
    /// same server and is forgotten for a different one. The editor forms
    /// empty their login fields for a different server (`ServerLoginFields`),
    /// so what they save is what the user typed for it.
    static func loginCarry(savedHost: String, savedWebPort: Int, newHost: String, newWebPort: Int) -> LoginCarry {
        isSameServer(host: savedHost, webPort: savedWebPort, asHost: newHost, webPort: newWebPort) ? .keep : .forget
    }

    /// Call before writing a new host or web port for `server`. Forgets the
    /// slot's login when the address is a different server, so the next
    /// saveSettings() removes it from the Keychain. Also when the item
    /// couldn't be read at launch (GH #146): it belongs to the old server,
    /// and must not be adopted for the new one after unlock. The stored
    /// item is marked as not to be used until that save replaces or deletes
    /// it, so it is not picked up later if the Keychain refuses the write.
    @discardableResult
    func applyLoginCarry(for server: ServerType, newHost: String, newWebPort: Int) -> LoginCarry {
        let carry: LoginCarry
        switch server {
        case .primary:
            carry = Self.loginCarry(savedHost: serverHost, savedWebPort: serverWebPort,
                                    newHost: newHost, newWebPort: newWebPort)
            if carry == .forget {
                serverUsername = ""
                serverPassword = ""
                primaryCredentialsUnreadable = false
            }
        case .backup:
            carry = Self.loginCarry(savedHost: backupServerHost, savedWebPort: backupServerWebPort,
                                    newHost: newHost, newWebPort: newWebPort)
            if carry == .forget {
                backupServerUsername = ""
                backupServerPassword = ""
                backupCredentialsUnreadable = false
            }
        }
        if carry == .forget {
            setDiscardPending(true, for: server)
            os_log(.default, log: logger, "🔐 Server address changed - stored login for the old server forgotten")
        }
        return carry
    }

    /// iOS Settings › Discover Servers: use a server found on the network as
    /// the primary. Discovery reports the plain HTTP port, so a different
    /// server also starts without the old server's HTTPS settings.
    func selectDiscoveredServer(host: String, webPort: Int) {
        if applyLoginCarry(for: .primary, newHost: host, newWebPort: webPort) == .forget {
            serverWebUseHTTPS = false
            serverAllowSelfSignedCert = false
        }
        serverHost = host
        serverWebPort = webPort
        serverSlimProtoPort = 3483
        saveSettings()
    }

    /// The ports iOS Settings › Advanced shows and edits: the primary
    /// server's, also while the backup is the active one (bd 92bz.13).
    var advancedPorts: (webPort: Int, slimProtoPort: Int) {
        (serverWebPort, serverSlimProtoPort)
    }

    /// Saves what iOS Settings › Advanced edits (see `advancedPorts`).
    func saveAdvancedSettings(webPort: Int, slimProtoPort: Int, connectionTimeout: TimeInterval) {
        // Another web port on the same host is another server (bd 92bz.13).
        applyLoginCarry(for: .primary, newHost: serverHost, newWebPort: webPort)
        serverWebPort = webPort
        serverSlimProtoPort = slimProtoPort
        self.connectionTimeout = connectionTimeout
        saveSettings()
    }

    // MARK: - Stored login ↔ server binding

    enum StoredLoginUse: Equatable { case use, adopt, discard }

    /// What to do with a Keychain login that was read. The server it was
    /// saved for is stored on the item itself (`itemEndpoint`).
    /// - A slot without a saved host has no login: an item for it is an
    ///   orphan (the Keychain outlives a reinstall) and is never used.
    /// - An item whose delete failed earlier (`discardPending`) is not used.
    /// - An item saved for another server is not used.
    /// - An item with no endpoint was written by a version that did not
    ///   record it: it is adopted for the current server, so an upgrade (or
    ///   a downgrade and back) loses no login.
    static func storedLoginUse(itemEndpoint: String?, host: String, webPort: Int, discardPending: Bool) -> StoredLoginUse {
        if discardPending || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .discard }
        guard let itemEndpoint else { return .adopt }
        return itemEndpoint == loginEndpoint(host: host, webPort: webPort) ? .use : .discard
    }

    private func currentLoginEndpoint(for server: ServerType) -> String {
        server == .primary
            ? Self.loginEndpoint(host: serverHost, webPort: serverWebPort)
            : Self.loginEndpoint(host: backupServerHost, webPort: backupServerWebPort)
    }

    private func setDiscardPending(_ pending: Bool, for server: ServerType) {
        guard !settingsStoreUnreadable else { return }
        let key = server == .primary ? Keys.serverLoginDiscardPending : Keys.backupServerLoginDiscardPending
        if pending {
            UserDefaults.standard.set(true, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
            unreadOrphans.remove(server == .primary ? .primary : .backup)
        }
    }

    /// Reads one slot's login from the Keychain. Returns `.notFound` for an
    /// item that is not this slot's current server's login (see
    /// `storedLoginUse`) and tries to delete it. Used at launch and at the
    /// read after unlock, so neither can bring such an item into memory.
    private func storedLogin(for server: ServerType) -> KeychainManager.LoadResult {
        // The saved addresses aren't known yet, so no item can be judged.
        if settingsStoreUnreadable { return .unavailable(errSecInteractionNotAllowed) }
        let slot: KeychainManager.ServerKey = server == .primary ? .primary : .backup
        let host = server == .primary ? serverHost : backupServerHost
        let webPort = server == .primary ? serverWebPort : backupServerWebPort
        let pending = unreadOrphans.contains(slot) || UserDefaults.standard.bool(
            forKey: server == .primary ? Keys.serverLoginDiscardPending : Keys.backupServerLoginDiscardPending)

        let result = keychain.loadResult(for: slot)
        let use: StoredLoginUse
        switch result {
        case .notFound:
            setDiscardPending(false, for: server)
            return result
        case let .found(_, _, endpoint):
            use = Self.storedLoginUse(itemEndpoint: endpoint, host: host, webPort: webPort, discardPending: pending)
        case .unavailable:
            // Can't see which server it belongs to yet. With a saved host it
            // is "not known yet" (GH #146) and checked when it can be read.
            // Without one it is an orphan whatever it holds: left alone
            // while unreadable, deleted at the next read.
            use = Self.storedLoginUse(itemEndpoint: currentLoginEndpoint(for: server), host: host, webPort: webPort,
                                      discardPending: pending)
        }

        switch use {
        case .use:
            return result
        case .adopt:
            keychain.setEndpoint(currentLoginEndpoint(for: server), for: slot)
            return result
        case .discard:
            os_log(.default, log: logger, "🔐 Stored %{public}s login is not for this server - not loaded", slot.rawValue)
            if case .unavailable = result {
                unreadOrphans.insert(slot)
                return result
            }
            if unreadOrphans.contains(slot), host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Unreadable at launch and still no host: before the first
                // unlock the saved address can't be read either, so this may
                // be a valid login. Not loaded, not deleted: the next launch
                // decides, with the address it reads then.
                return .unavailable(errSecInteractionNotAllowed)
            }
            // Remembered until the delete works, so a later host can't adopt it.
            setDiscardPending(!keychain.delete(for: slot), for: server)
            return .notFound
        }
    }

    /// The phone unlocked: read credentials a locked launch couldn't. Values
    /// the user typed meanwhile (non-empty) win and were already saved.
    func reloadUnreadableCredentials() {
        if settingsStoreUnreadable {
            guard isProtectedDataAvailable() else { return }
            // Read the settings first, then the logins for the real addresses.
            os_log(.default, log: logger, "🔓 Settings readable now - loading them again")
            loadAtLaunch()
            shouldReloadWebView = true
            // A login may be there now: whoever waited for one asks the server again.
            NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
            return
        }
        if primaryCredentialsUnreadable && serverUsername.isEmpty {
            switch storedLogin(for: .primary) {
            case let .found(username, password, _):
                serverUsername = username
                serverPassword = password
                primaryCredentialsUnreadable = false
                os_log(.default, log: logger, "🔓 Primary server credentials read after unlock (username: %{public}s)", username)
                shouldReloadWebView = true   // Material may have loaded without them
                NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
            case .notFound:
                primaryCredentialsUnreadable = false
            case .unavailable:
                break
            }
        }
        if backupCredentialsUnreadable && backupServerUsername.isEmpty {
            switch storedLogin(for: .backup) {
            case let .found(username, password, _):
                backupServerUsername = username
                backupServerPassword = password
                backupCredentialsUnreadable = false
                os_log(.default, log: logger, "🔓 Backup server credentials read after unlock (username: %{public}s)", username)
                shouldReloadWebView = true   // Material may have loaded without them
                NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
            case .notFound:
                backupCredentialsUnreadable = false
            case .unavailable:
                break
            }
        }
    }

    func saveSettings() {
        guard !settingsStoreUnreadable else {
            os_log(.default, log: logger, "🔒 Settings not read yet - not saved")
            return
        }
        os_log(.info, log: logger, "Saving settings to UserDefaults")

        // Self-signed trust is meaningless without HTTPS; normalize here so no
        // save path can persist a dormant cert bypass.
        if !serverWebUseHTTPS { serverAllowSelfSignedCert = false }
        if !backupServerWebUseHTTPS { backupServerAllowSelfSignedCert = false }

        UserDefaults.standard.set(serverHost, forKey: Keys.serverHost)
        UserDefaults.standard.set(serverWebPort, forKey: Keys.serverWebPort)
        UserDefaults.standard.set(serverWebUseHTTPS, forKey: Keys.serverWebUseHTTPS)
        UserDefaults.standard.set(serverAllowSelfSignedCert, forKey: Keys.serverAllowSelfSignedCert)
        UserDefaults.standard.set(serverSlimProtoPort, forKey: Keys.serverSlimProtoPort)
        UserDefaults.standard.set(playerName, forKey: Keys.playerName)
        UserDefaults.standard.set(playerMACAddress, forKey: Keys.playerMACAddress)
        UserDefaults.standard.set(connectionTimeout, forKey: Keys.connectionTimeout)
        // Save CBass-specific buffer settings
        UserDefaults.standard.set(flacBufferSeconds, forKey: Keys.flacBufferSeconds)
        UserDefaults.standard.set(networkBufferKB, forKey: Keys.networkBufferKB)
        UserDefaults.standard.set(isConfigured, forKey: Keys.isConfigured)
        UserDefaults.standard.set(currentSettingsVersion, forKey: Keys.settingsVersion)
        UserDefaults.standard.set(showFallbackSettingsButton, forKey: Keys.showFallbackSettingsButton)
        UserDefaults.standard.set(backupServerHost, forKey: Keys.backupServerHost)
        UserDefaults.standard.set(backupServerWebPort, forKey: Keys.backupServerWebPort)
        UserDefaults.standard.set(backupServerWebUseHTTPS, forKey: Keys.backupServerWebUseHTTPS)
        UserDefaults.standard.set(backupServerAllowSelfSignedCert, forKey: Keys.backupServerAllowSelfSignedCert)
        UserDefaults.standard.set(backupServerSlimProtoPort, forKey: Keys.backupServerSlimProtoPort)
        UserDefaults.standard.set(isBackupServerEnabled, forKey: Keys.isBackupServerEnabled)
        UserDefaults.standard.set(automaticFailoverEnabled, forKey: Keys.automaticFailoverEnabled)
        // currentActiveServer is persisted explicitly via persistActiveServer() (user-initiated
        // switches + full reset only), NOT here — so an automatic failover that changes it
        // in-session is never written to disk and can't overwrite the saved preference. (bd 9iu)
        UserDefaults.standard.set(audioFormat.rawValue, forKey: Keys.audioFormat)
        UserDefaults.standard.set(dsdGainDB, forKey: Keys.dsdGainDB)
        UserDefaults.standard.set(enableAppOpenRecovery, forKey: Keys.enableAppOpenRecovery)
        UserDefaults.standard.set(keepScreenAwake, forKey: Keys.keepScreenAwake)
        UserDefaults.standard.set(fixOutputAt100Percent, forKey: Keys.fixOutputAt100Percent)
        UserDefaults.standard.set(matchOutputSampleRate, forKey: Keys.matchOutputSampleRate)
        UserDefaults.standard.set(maxSampleRate, forKey: Keys.maxSampleRate)
        UserDefaults.standard.set(customFormatCodes, forKey: Keys.customFormatCodes)
        UserDefaults.standard.set(iOSPlayerFocus, forKey: Keys.iOSPlayerFocus)
        UserDefaults.standard.set(experimentalRateMatching, forKey: Keys.experimentalRateMatching)
        UserDefaults.standard.set(hardwareVolumeButtonsEnabled, forKey: Keys.hardwareVolumeButtonsEnabled)
        UserDefaults.standard.set(showBrowseShelf, forKey: Keys.showBrowseShelf)
        // Sorted to keep the on-disk value diff-stable when the set order changes.
        UserDefaults.standard.set(enabledLibraryShelves.sorted().joined(separator: ","), forKey: Keys.enabledLibraryShelves)
        UserDefaults.standard.set(seenPluginShelfKeys.sorted().joined(separator: ","), forKey: Keys.seenPluginShelfKeys)

        // Save credentials to Keychain. Empty fields after an unreadable load
        // mean "not known yet": leave the stored item alone (GH #146).
        switch Self.credentialWrite(username: serverUsername, unreadable: primaryCredentialsUnreadable) {
        case .save:
            // The login and the server it belongs to go in one Keychain write.
            if keychain.save(username: serverUsername, password: serverPassword, for: .primary,
                             endpoint: currentLoginEndpoint(for: .primary)) {
                primaryCredentialsUnreadable = false
                setDiscardPending(false, for: .primary)
                NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
            }
        case .delete:
            let deleted = keychain.delete(for: .primary)
            setDiscardPending(!deleted, for: .primary)
            if deleted {
                os_log(.debug, log: logger, "Deleted primary server credentials (empty username)")
            } else {
                os_log(.error, log: logger, "❌ Primary server credentials couldn't be deleted - not loaded again, delete retried at the next launch")
            }
        case .keep:
            os_log(.default, log: logger, "🔒 Primary server credentials not read yet - left as stored")
        }

        switch Self.credentialWrite(username: backupServerUsername, unreadable: backupCredentialsUnreadable) {
        case .save:
            if keychain.save(username: backupServerUsername, password: backupServerPassword, for: .backup,
                             endpoint: currentLoginEndpoint(for: .backup)) {
                backupCredentialsUnreadable = false
                setDiscardPending(false, for: .backup)
                NotificationCenter.default.post(name: .serverLoginChanged, object: nil)
            }
        case .delete:
            let deleted = keychain.delete(for: .backup)
            setDiscardPending(!deleted, for: .backup)
            if deleted {
                os_log(.debug, log: logger, "Deleted backup server credentials (empty username)")
            } else {
                os_log(.error, log: logger, "❌ Backup server credentials couldn't be deleted - not loaded again, delete retried at the next launch")
            }
        case .keep:
            os_log(.default, log: logger, "🔒 Backup server credentials not read yet - left as stored")
        }

        // Update BASS auth header when credentials change
        // Defer to next run loop to avoid initialization order issues
        #if os(iOS)
        DispatchQueue.main.async {
            AudioManager.shared.audioPlayer.updateAuthHeader()
        }
        #endif

        UserDefaults.standard.synchronize()

        os_log(.info, log: logger, "Settings saved successfully")
    }

    // MARK: - PHASE 5: Sync Group Persistence

    /// Save sync group ID (10 ASCII digits from the serv packet) for reconnection persistence
    func saveSyncGroupID(_ syncGroupID: String) {
        UserDefaults.standard.set(syncGroupID, forKey: Keys.syncGroupID)
        UserDefaults.standard.synchronize()
        os_log(.info, log: logger, "🔗 Sync group ID saved to UserDefaults")
    }

    /// Load saved sync group ID from UserDefaults.
    /// string(forKey:) returns nil for the old (broken) raw-Data storage, so
    /// stale pre-fix values are silently ignored rather than migrated.
    func loadSyncGroupID() -> String? {
        return UserDefaults.standard.string(forKey: Keys.syncGroupID)
    }

    /// Clear sync group ID (when player leaves sync group)
    func clearSyncGroupID() {
        UserDefaults.standard.removeObject(forKey: Keys.syncGroupID)
        UserDefaults.standard.synchronize()
        os_log(.info, log: logger, "🔗 Sync group ID cleared from UserDefaults")
    }

    private func migrateSettingsIfNeeded() {
        let savedVersion = UserDefaults.standard.integer(forKey: Keys.settingsVersion)
        
        if savedVersion == 0 {
            os_log(.info, log: logger, "First launch or no previous settings version")
        } else if savedVersion < currentSettingsVersion {
            os_log(.info, log: logger, "Migrating settings from version %d to %d", savedVersion, currentSettingsVersion)
            
            // MIGRATION: Update format preferences to AudioFormat enum
            if savedVersion < 3 {
                os_log(.info, log: logger, "🎵 Migrating to AudioFormat enum from legacy flacEnabled")
                
                // Migrate from old flacEnabled boolean to new AudioFormat enum
                let legacyFlacEnabled = UserDefaults.standard.object(forKey: "FLACEnabled") as? Bool ?? false
                if legacyFlacEnabled {
                    UserDefaults.standard.set(AudioFormat.flac.rawValue, forKey: Keys.audioFormat)
                    os_log(.info, log: logger, "🎵 Migrated legacy FLAC setting to new format enum")
                } else {
                    UserDefaults.standard.set(AudioFormat.compressed.rawValue, forKey: Keys.audioFormat) 
                }
                
                // Clean up old key
                UserDefaults.standard.removeObject(forKey: "FLACEnabled")
            }
        }
    }
    
    // MARK: - MAC Address Management
    private func generateMACAddress() {
        var macBytes: [UInt8] = []
        macBytes.append(0x02) // Locally administered
        
        for _ in 1..<6 {
            macBytes.append(UInt8.random(in: 0...255))
        }
        
        playerMACAddress = macBytes.map { String(format: "%02x", $0) }.joined(separator: ":")
        
        os_log(.info, log: logger, "Generated new MAC address: %{public}s", playerMACAddress)
        saveSettings()
    }
    
    func regenerateMACAddress() {
        os_log(.info, log: logger, "Regenerating MAC address (will create new player in LMS)")
        generateMACAddress()
    }
    
    // MARK: - Connection Testing
    /// The web port answered, but not as LMS does.
    enum WebFailure: Equatable {
        case status(Int)
        case certificate
        case tls
        case notLMS

        init(_ code: URLError.Code) {
            switch code {
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot:
                self = .certificate
            case .secureConnectionFailed, .clientCertificateRequired, .clientCertificateRejected:
                self = .tls
            default:
                self = .notLMS
            }
        }

        var message: String {
            switch self {
            case .status(401):
                return String(localized: "The server asked for a password. Check the username and password.")
            case .status(let code) where code >= 500:
                return String(localized: "The server answered with error \(String(code)). Try again in a moment.")
            case .status(let code):
                return String(localized: "The server answered with error \(String(code)). Check the address, the web port and the HTTPS setting.")
            case .certificate:
                return String(localized: "The server's certificate is not trusted.")
            case .tls:
                return String(localized: "The secure connection failed. Check the web port and the HTTPS setting.")
            case .notLMS:
                return String(localized: "Something answered, but it does not look like LMS. Check the address, the web port and the HTTPS setting.")
            }
        }
    }

    /// iOS reports both the same way.
    static let offlineMessage = String(localized: "iPhone is offline, or iOS blocks LyrPlay from your network. Check Wi-Fi, and Local Network in iOS Settings › Privacy & Security.")

    enum ConnectionTestResult {
        case success
        case webPortFailure(WebFailure)
        case slimProtoPortFailure(String)
        case invalidHost(String)
        /// Nothing answered at the address and web port.
        case unreachable(String)
        case networkError(String)
    }
    
    func testConnection(
        host: String,
        webPort: Int,
        slimProtoPort: Int,
        webUseHTTPS: Bool,
        allowSelfSignedCert: Bool,
        authHeader: String?
    ) async -> ConnectionTestResult {
        os_log(.info, log: logger, "Testing connection to %{public}s", host)

        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidHost(String(localized: "Host address cannot be empty"))
        }
        guard let cleanHost = LMSConnections.host(fromTyped: host) else {
            return .invalidHost(LMSConnections.invalidHostMessage)
        }
        guard (1...65535).contains(webPort), (1...65535).contains(slimProtoPort) else {
            return .invalidHost(String(localized: "Ports must be between 1 and 65535"))
        }

        // Note: Local network permission is triggered by server discovery UDP broadcasts

        let webTestResult = await testHTTPConnection(
            host: cleanHost,
            port: webPort,
            useHTTPS: webUseHTTPS,
            allowSelfSignedCert: allowSelfSignedCert,
            authHeader: authHeader
        )
        switch webTestResult {
        case .offline(let msg):
            return .networkError(msg)
        case .unreachable(let error):
            return .unreachable(error)
        case .badAnswer(let failure):
            return .webPortFailure(failure)
        case .success:
            break
        }

        let slimProtoTestResult = await testTCPConnection(host: cleanHost, port: slimProtoPort)
        switch slimProtoTestResult {
        case .failure(let error):
            return .slimProtoPortFailure(error)
        case .success:
            break
        }

        os_log(.info, log: logger, "Connection test successful")
        return .success
    }

    private enum WebTestResult {
        case success
        case badAnswer(WebFailure)
        case unreachable(String)
        case offline(String)
    }

    private enum PortTestResult {
        case success
        case failure(String)
    }

    private func testHTTPConnection(
        host: String,
        port: Int,
        useHTTPS: Bool,
        allowSelfSignedCert: Bool,
        authHeader: String?
    ) async -> WebTestResult {
        let urlString = LMSConnections.buildURLString(
            useHTTPS: useHTTPS,
            host: host,
            port: port,
            path: "/")
        guard let url = URL(string: urlString) else {
            return .badAnswer(.notLMS)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue(customUserAgent, forHTTPHeaderField: "User-Agent")

        if let authHeader = authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            os_log(.debug, log: logger, "🔐 Added auth to connection test")
        }

        request.timeoutInterval = connectionTimeout

        do {
            let (_, response) = try await URLSession.lms(host: host, allowSelfSignedCert: allowSelfSignedCert).data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode < 400 {
                    os_log(.info, log: logger, "HTTP test successful - Status: %d", httpResponse.statusCode)
                    return .success
                } else {
                    return .badAnswer(.status(httpResponse.statusCode))
                }
            } else {
                return .badAnswer(.notLMS)
            }
        } catch {
            os_log(.error, log: logger, "HTTP test failed: %{public}s", error.localizedDescription)
            if let urlError = error as? URLError {
                switch urlError.code {
                case .notConnectedToInternet, .dataNotAllowed, .networkConnectionLost:
                    return .offline(Self.offlineMessage)
                case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                    return .unreachable(error.localizedDescription)
                default:
                    return .badAnswer(WebFailure(urlError.code))
                }
            }
            return .badAnswer(.notLMS)
        }
    }

    private func testTCPConnection(host: String, port: Int) async -> PortTestResult {
        let queue = DispatchQueue(label: "com.lmsstream.connectiontest")
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: UInt16(port)),
            using: .tcp
        )

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var hasResumed = false

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if !hasResumed {
                            hasResumed = true
                            os_log(.info, log: self.logger, "TCP connection test successful")
                            connection.cancel()
                            continuation.resume(returning: .success)
                        }
                    case .failed(let error):
                        if !hasResumed {
                            hasResumed = true
                            os_log(.error, log: self.logger, "TCP connection test failed: %{public}s", error.localizedDescription)
                            continuation.resume(returning: .failure(String(localized: "TCP connection failed: \(error.localizedDescription)")))
                        }
                    case .cancelled:
                        if !hasResumed {
                            hasResumed = true
                            continuation.resume(returning: .failure(String(localized: "Connection cancelled")))
                        }
                    default:
                        break
                    }
                }

                connection.start(queue: queue)

                queue.asyncAfter(deadline: .now() + connectionTimeout) {
                    if !hasResumed {
                        hasResumed = true
                        connection.cancel()
                        continuation.resume(returning: .failure(String(localized: "Connection timeout")))
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }
    
    // MARK: - Configuration Management
    func markAsConfigured() {
        isConfigured = true
        saveSettings()
        os_log(.info, log: logger, "App marked as configured")
    }
    
    // MARK: - Reset All Settings (bd 92bz.11)

    /// Every UserDefaults key the app writes is in one of these two lists;
    /// `ResetAllSettingsTests` fails for a key that is in neither, and for a
    /// key listed here that a reset leaves changed.
    ///
    /// Put back to a fresh install's value by Reset All Settings: the servers,
    /// every preference, and what the app remembers about the old server.
    static let keysResetByResetAll: Set<String> = Set([
        // Servers and connection
        Keys.serverHost, Keys.serverWebPort, Keys.serverWebUseHTTPS, Keys.serverAllowSelfSignedCert,
        Keys.serverSlimProtoPort, Keys.connectionTimeout, Keys.isConfigured,
        Keys.backupServerHost, Keys.backupServerWebPort, Keys.backupServerWebUseHTTPS,
        Keys.backupServerAllowSelfSignedCert, Keys.backupServerSlimProtoPort,
        Keys.isBackupServerEnabled, Keys.automaticFailoverEnabled, Keys.currentActiveServer,
        // The name is a preference; the player ID is kept (see below)
        Keys.playerName,
        // Audio
        Keys.audioFormat, Keys.customFormatCodes, Keys.maxSampleRate, Keys.dsdGainDB,
        Keys.flacBufferSeconds, Keys.networkBufferKB, Keys.matchOutputSampleRate,
        Keys.fixOutputAt100Percent, Keys.experimentalRateMatching,
        // Playback and interface
        Keys.enableAppOpenRecovery, Keys.keepScreenAwake, Keys.hardwareVolumeButtonsEnabled,
        Keys.iOSPlayerFocus, Keys.showFallbackSettingsButton,
        Keys.enabledLibraryShelves, Keys.showBrowseShelf, Keys.seenPluginShelfKeys,
        "lyrplay_visualizer_preset", "lyrplay_visualizer_seen_swap_hint",   // tvOS visualizer
        "tvos.search.history", "tvos_controlled_player_id", "tvos_controlled_player_name",
        // Offline playback ("Keep Playing Offline"); the view also drops the saved copies
        "Lifeboat", "LifeboatMinutes", "LifeboatFlacVariants",
        // What the app remembers about the old server's queue and sync group
        Keys.syncGroupID,
    ]).union(ServerIdentityStore.allDefaultsKeys)   // which LMS answers at which address
     .union(RecoveryStore.allDefaultsKeys)       // the saved positions and the servers they were saved for

    /// Left as they are by Reset All Settings.
    static let keysKeptByResetAll: Set<String> = [
        // The player's identity on the server: a new ID would leave the old
        // player (and its server-side settings) behind as an orphan.
        Keys.playerMACAddress,
        // Launch markers (see `settingsStoreLooksUnreadable`)
        Keys.settingsVersion,
        // Owned by the login rules: set while a Keychain delete is still owed,
        // cleared by the save that deletes the item (bd 92bz.13).
        Keys.serverLoginDiscardPending, Keys.backupServerLoginDiscardPending,
        // Developer / rig switches with no UI
        "SeamlessReconnect", "LayoutProbeFile",
        "ServerUsername", "ServerPassword",   // rig seed, moved to the Keychain at launch
        "FLACEnabled",                        // pre-v3 setting, removed by the migration
        // The icon itself is system state (and may be a purchase): the key only mirrors it
        "lyrplay_selected_app_icon",
        // The phone's own volume, owed back to the user while the volume buttons are forwarded
        "VolumeRockerSavedSystemVolume",
    ]

    func resetConfiguration() {
        os_log(.info, log: logger, "Resetting all configuration")

        // Everything in `keysResetByResetAll` goes; saveSettings() below
        // writes the defaults for the ones held in memory. Nothing is written
        // while the store can't be read (before the first unlock).
        if !settingsStoreUnreadable {
            for key in Self.keysResetByResetAll {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        // Reset primary server
        serverHost = ""
        playerName = Self.defaultPlayerName
        isConfigured = false
        serverWebPort = 9000
        serverWebUseHTTPS = false
        serverAllowSelfSignedCert = false
        serverSlimProtoPort = 3483
        connectionTimeout = 10.0

        // CRITICAL FIX: Reset backup server settings
        backupServerHost = ""
        backupServerWebPort = 9000
        backupServerWebUseHTTPS = false
        backupServerAllowSelfSignedCert = false
        backupServerSlimProtoPort = 3483
        isBackupServerEnabled = false
        automaticFailoverEnabled = true
        currentActiveServer = .primary  // Reset to primary server

        // Forget both logins. saveSettings() deletes a Keychain item whose
        // username is empty, unless the item couldn't be read at launch (phone
        // locked); a reset is explicit, so delete it either way.
        serverUsername = ""
        serverPassword = ""
        backupServerUsername = ""
        backupServerPassword = ""
        primaryCredentialsUnreadable = false
        backupCredentialsUnreadable = false

        // Reset CBass buffer settings to conservative defaults
        flacBufferSeconds = 15
        networkBufferKB = 512

        // Audio, playback and interface preferences: the first-launch values
        // (the same ones loadSettings() falls back to).
        audioFormat = Self.defaultAudioFormat
        customFormatCodes = ""
        maxSampleRate = 192000
        dsdGainDB = 0
        matchOutputSampleRate = false
        fixOutputAt100Percent = Self.fixOutputAt100PercentDefault
        experimentalRateMatching = true
        enableAppOpenRecovery = true
        keepScreenAwake = Self.keepScreenAwakeDefault
        hardwareVolumeButtonsEnabled = false
        iOSPlayerFocus = false
        showFallbackSettingsButton = true
        enabledLibraryShelves = Self.defaultEnabledLibraryShelves
        showBrowseShelf = true
        seenPluginShelfKeys = []
        // tvOS Library: what was fetched from the old server. Kept, the same
        // server set up again would skip the plugin shelf discovery that
        // turns a fresh install's plugin shelves on.
        pluginExtraRegistry = []
        pluginExtraRegistryToken = nil
        lastSeenLastScan = [:]
        lastShelfFetchDate = [:]

        os_log(.info, log: logger, "✅ Reset complete: servers, logins and preferences back to defaults, active server reset to primary")
        saveSettings()
        persistActiveServer()  // saveSettings no longer writes this key — persist the reset explicitly
    }
    
    // MARK: - Computed Properties
    var webURL: String {
        let baseURL = buildURLString(path: "/material/")
        // Inject credentials for authenticated servers (Material's AJAX calls need them)
        return injectCredentialsIntoURL(baseURL)
    }

    var formattedMACAddress: String {
        playerMACAddress.uppercased()
    }
    
    // REMOVED: Legacy capabilities string building - now hardcoded in SlimProtoClient

    /// LMS ends the names it sends with a NUL; older versions stored it.
    static func cleanPlayerName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
    }

    var effectivePlayerName: String {
        if !playerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return playerName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        
        #if os(iOS)
        let deviceName = UIDevice.current.name
        let cleanName = deviceName
            .replacingOccurrences(of: "'s iPhone", with: "")
            .replacingOccurrences(of: "'s iPad", with: "")
            .replacingOccurrences(of: " iPhone", with: "")
            .replacingOccurrences(of: " iPad", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return cleanName.isEmpty ? "iOS Player" : cleanName
        #elseif os(tvOS)
        return ProcessInfo.processInfo.hostName.isEmpty ? "Apple TV" : "Apple TV"
        #else
        return "LyrPlay Player"
        #endif
    }
    
    // MARK: - Active Server Properties
    var activeServerHost: String {
        return currentActiveServer == .primary ? serverHost : backupServerHost
    }

    var activeServerWebUseHTTPS: Bool {
        return currentActiveServer == .primary ? serverWebUseHTTPS : backupServerWebUseHTTPS
    }

    var activeServerAllowSelfSignedCert: Bool {
        return currentActiveServer == .primary ? serverAllowSelfSignedCert : backupServerAllowSelfSignedCert
    }

    var activeServerWebPort: Int {
        return currentActiveServer == .primary ? serverWebPort : backupServerWebPort
    }

    var activeServerSlimProtoPort: Int {
        return currentActiveServer == .primary ? serverSlimProtoPort : backupServerSlimProtoPort
    }

    var activeServerUsername: String {
        return currentActiveServer == .primary ? serverUsername : backupServerUsername
    }

    // MARK: - tvOS Library Shelf Registry

    /// Identity of the currently-active server. tvOS keys the plugin-shelf
    /// registry and per-server `lastscan` cache by this so a server change
    /// (or failover) invalidates them without an explicit clear — a token
    /// mismatch is simply a cache miss.
    var serverToken: String {
        "\(activeServerHost):\(activeServerWebPort):\(activeServerUsername)"
    }

    /// Resolve a server-relative path (plugin icon, artwork proxy URL, …)
    /// into an absolute URL against the active LMS host. Already-absolute
    /// http(s) URLs pass through unchanged. nil for empty/missing input or
    /// when no server is configured.
    func absoluteServerURL(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            return URL(string: path)
        }
        guard !activeServerHost.isEmpty else { return nil }
        let p = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: buildURLString(path: p))
    }

    func buildURLString(path: String) -> String {
        LMSConnections.buildURLString(useHTTPS: activeServerWebUseHTTPS, host: activeServerHost, port: activeServerWebPort, path: path)
    }

    /// Reconcile a freshly-fetched plugin-shelf registry against persisted
    /// state: prune `plugin:` toggles for plugins no longer installed, then
    /// enable newly-discovered shelves (default ON until 4 plugin shelves
    /// are enabled, then OFF — so a heavy plugin install doesn't flood the
    /// Library on first launch).
    ///
    /// Call ONLY after a successful registry fetch — an empty registry from
    /// a network failure must not prune every plugin toggle.
    func reconcilePluginRegistry(_ registry: [PluginExtraRegistration]) {
        let liveKeys = Set(registry.map { $0.shelfKey })

        // Orphan prune — drop plugin: entries no longer in the registry.
        // Built-in keys (no "plugin:" prefix) are always kept.
        enabledLibraryShelves = enabledLibraryShelves.filter {
            !$0.hasPrefix("plugin:") || liveKeys.contains($0)
        }
        seenPluginShelfKeys.formIntersection(liveKeys)

        // First-run defaults for newly-discovered plugin shelves.
        for plugin in registry where !seenPluginShelfKeys.contains(plugin.shelfKey) {
            let enabledPluginCount = enabledLibraryShelves.filter { $0.hasPrefix("plugin:") }.count
            if enabledPluginCount < 4 {
                enabledLibraryShelves.insert(plugin.shelfKey)
            }
            seenPluginShelfKeys.insert(plugin.shelfKey)
        }
        saveSettings()
    }

    var activeServerPassword: String {
        return currentActiveServer == .primary ? serverPassword : backupServerPassword
    }

    var hasActiveServerAuthentication: Bool {
        return !activeServerUsername.isEmpty
    }

    var hasPrimaryServerAuthentication: Bool {
        return !serverUsername.isEmpty
    }

    var hasBackupServerAuthentication: Bool {
        return !backupServerUsername.isEmpty
    }

    // MARK: - Backup Server Test Helpers
    var shouldTestBackup: Bool {
        isBackupServerEnabled && !backupServerHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isBackupConfiguredButEmpty: Bool {
        isBackupServerEnabled && backupServerHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - HTTP Basic Authentication

    /// Generate HTTP Basic Authorization header for active server
    /// - Returns: Authorization header string or nil if no credentials
    func generateAuthHeader() -> String? {
        return Self.generateAuthHeader(username: activeServerUsername, password: activeServerPassword)
    }

    /// Generate HTTP Basic Authorization header from credentials
    /// - Parameters:
    ///   - username: Username for authentication
    ///   - password: Password for authentication
    /// - Returns: Authorization header value (just "Basic <base64>") or nil if username is empty
    static func generateAuthHeader(username: String, password: String) -> String? {
        guard !username.isEmpty else {
            return nil
        }

        let credentials = "\(username):\(password)"
        guard let credentialsData = credentials.data(using: .utf8) else {
            return nil
        }

        let base64Credentials = credentialsData.base64EncodedString()
        // Return only the value part - the header name is added separately
        return "Basic \(base64Credentials)"
    }

    // MARK: - Server Switching
    // USER-initiated switches PERSIST the choice — this is the saved server preference.
    func switchToBackupServer() {
        guard isBackupServerEnabled && !backupServerHost.isEmpty else { return }
        userServerSwitches += 1
        currentActiveServer = .backup
        persistActiveServer()
    }

    func switchToPrimaryServer() {
        userServerSwitches += 1
        currentActiveServer = .primary
        persistActiveServer()
    }

    /// Counts the user's own switches between the servers (never automatic
    /// failover): what tells one from the other after the fact (bd 92bz.3).
    private(set) var userServerSwitches = 0

    // Automatic-failover switches are SESSION-ONLY: they redirect the live connection (and
    // the WebView, via the @Published change) but do NOT persist, so a transient connect
    // failure to the chosen server can't overwrite the user's saved preference. The next
    // launch starts from the manually-selected server. (bd LMS_StreamTest-9iu)
    func failoverToBackupServer() {
        guard isBackupServerEnabled && !backupServerHost.isEmpty else { return }
        currentActiveServer = .backup
    }

    func failoverToPrimaryServer() {
        currentActiveServer = .primary
    }

    /// Persist ONLY the active-server choice. Called by user-initiated switches and the
    /// full-reset path — never by automatic failover, so failover stays session-only.
    private func persistActiveServer() {
        guard !settingsStoreUnreadable else { return }
        UserDefaults.standard.set(currentActiveServer == .backup ? 1 : 0, forKey: Keys.currentActiveServer)
    }

    func switchToOtherServer() {
        if currentActiveServer == .primary && isBackupServerEnabled && !backupServerHost.isEmpty {
            switchToBackupServer()
        } else {
            switchToPrimaryServer()
        }
    }

    // MARK: - URL Authentication
    /// Inject credentials into URL for HTTP Basic Auth
    /// Converts http://server:port/path to http://username:password@server:port/path
    /// - Parameter urlString: Original URL string
    /// - Returns: URL with embedded credentials, or original URL if no auth or invalid
    func injectCredentialsIntoURL(_ urlString: String) -> String {
        guard hasActiveServerAuthentication else {
            // No auth configured - return original URL
            return urlString
        }

        guard let url = URL(string: urlString),
              let scheme = url.scheme,
              let host = url.host else {
            // Invalid URL - return original
            return urlString
        }

        // Build URL with credentials: http://username:password@host:port/path
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.user = activeServerUsername
        components?.password = activeServerPassword

        if let modifiedURL = components?.url?.absoluteString {
            os_log(.debug, log: logger, "🔐 Injected credentials into stream URL (user: %{public}s)", activeServerUsername)
            return modifiedURL
        }

        // Fallback: return original URL
        os_log(.error, log: logger, "⚠️ Failed to inject credentials into URL, using original")
        return urlString
    }
}

extension String {
    /// The URL with its user:password@ replaced by ***:***@, for logs: stream,
    /// artwork and Material URLs carry the server password (injectCredentialsIntoURL),
    /// and the diagnostic log users post on GitHub is built from these logs.
    var maskingURLCredentials: String {
        replacingOccurrences(of: #"://[^/@]+@"#, with: "://***:***@", options: .regularExpression)
    }

    /// Log text with logins taken out, for the exported diagnostic log: URL
    /// user:password@, Authorization (any scheme) and Cookie / Set-Cookie
    /// values, raw and percent-encoded. A second line of defence behind
    /// maskingURLCredentials. User-info is only looked for in the authority
    /// (up to the first / ? or #): a password written with an unencoded / is
    /// not a valid URL and is not caught (injectCredentialsIntoURL always
    /// encodes it). Every pattern stops at the next / or line end, so the
    /// time is linear in the text. bd 92bz.2
    var scrubbingCredentials: String {
        var text = self
        for (pattern, template) in Self.credentialScrubs {
            text = text.replacingOccurrences(of: pattern, with: template,
                                             options: [.regularExpression, .caseInsensitive])
        }
        return text
    }

    private static let credentialScrubs: [(String, String)] = [
        // Authorization / Cookie / Set-Cookie value: a quoted value to its closing
        // quote, an unquoted one to the end of the line. Header, key=value and
        // dictionary or tuple dump forms.
        (#"\b((?:authorization|cookie)["')\]]{0,3}+[ \t]*+[:=][ \t]*+\(?+[ \t]*+)(?:"(?:[^"\\\r\n]|\\.)*+"?+|'(?:[^'\\\r\n]|\\.)*+'?+|[^\r\n&]*+)"#,
         "$1***"),
        // The same, percent-encoded: to the end of the word.
        (#"((?:authorization|cookie)(?:%22|%27)?+(?:%20|\+)*+(?:%3A|%3D)(?:%20|\+)*+)[^\s&"']*+"#,
         "$1***"),
        // user:password@ in a URL's authority. After a colon the password may hold
        // spaces and @ (to the last @ of the authority); host:port is not a login,
        // nor is an IPv6 host.
        (#"(:\\?+/\\?+/)(?!\[)(?:[^/?#@\s:"]*+:(?!\d{1,5}(?:[/?#\s"',)\]>]|$))[^/?#\r\n"]*|[^/?#@\s"]*+)@"#,
         "$1***:***@"),
        // The same inside a percent-encoded URL (%3A%2F%2F user %3A password %40).
        (#"%3A%2F%2F(?:(?!%2F|%3F|%23)[^\s&"'])*%40"#, "%3A%2F%2F***%3A***%40"),
    ]
}
