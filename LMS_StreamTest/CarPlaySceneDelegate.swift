import UIKit
import CarPlay
import Combine
import os.log

@objc(CarPlaySceneDelegate)
class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPNowPlayingTemplateObserver, CPInterfaceControllerDelegate {
    private let logger = OSLog(subsystem: "com.lmsstream", category: "CarPlay")
    /// Counts in texts without a thousands separator.
    private static let plainNumbers = Locale(identifier: "en_US_POSIX")
    var interfaceController: CPInterfaceController?
    private var browseTemplate: CPListTemplate?
    /// The Up Next list currently shown, so a late jump reply only pops that screen.
    private weak var upNextTemplate: CPListTemplate?

    /// CarPlay caps the navigation stack at 5 templates. Pushing past the cap
    /// raises NSException (clientExceededHierarchyDepthLimit) and crashes, so
    /// every push must go through pushTemplateSafely().
    private static let maxTemplateDepth = 5
    /// Pushes sent to CarPlay that haven't completed: `templates` may not count
    /// them yet, so two replies landing together could both pass the cap check.
    private var pushesInFlight = 0

    // Cached data for fast template updates
    private var cachedNewMusic: [Album] = []
    private var cachedRandomReleases: [Album] = []
    private var cachedPlaylists: [Playlist] = []

    // One Home load at a time, for one server, may change what Home shows
    // (bd 92bz.9). The caches above are what Home shows now; the loader holds
    // the working copy of the load in progress.
    private lazy var homeLoader = makeHomeLoader()
    private var homeRefreshStartTime: CFAbsoluteTime = 0
    /// Reloads Home when the app reconnects to a different server.
    private var homeServerObserver: NSObjectProtocol?
    /// Bumped when the CarPlay scene connects or disconnects: timers and
    /// completions from an earlier scene do nothing.
    private var sceneSession = 0
    /// Which Retry is pending and what a new connection should do about Home.
    private var homeConnection = CarPlayHomeConnection()
    /// Server the rows on Home were fetched from. A row whose server is no
    /// longer the active one does nothing when tapped.
    private var cachedHomeServer: String?
    private weak var homeRefreshItem: CPListItem?
    /// The image rows on Home now; thumbnails are set on these in place.
    private weak var homeNewMusicRow: CPListImageRowItem?
    private weak var homeRandomReleasesRow: CPListImageRowItem?

    // Connection observer for event-driven data loading
    private var connectionObserver: NSObjectProtocol?
    private var hasLoadedData = false

    // Now Playing button row state. updateNowPlayingButtons() replaces the WHOLE
    // array, so the row is rebuilt from this cached state in one place
    // (rebuildNowPlayingButtons) — adding a button inline would be silently
    // dropped on the next rebuild. See GH #85.
    private var currentShuffleMode: Int = 0          // 0=off, 1=songs, 2=albums
    private var dstmEnabled: Bool = false            // player has a DSTM provider set

    // Favorite (star) button state for the current track (GH#92, option C — live
    // filled/empty star). Synced from the server on connect, on Now Playing
    // appear, and on every track change (via trackChangeCancellable) so the icon
    // reflects reality before the user taps — a blind toggle could silently
    // delete a curated favorite. `favoriteIndex` is the `index` field returned by
    // `favorites exists` and is the `item_id` used to delete.
    private var currentTrackFavoriteURL: String?
    private var currentTrackFavoriteTitle: String?
    private var currentTrackIsFavorited: Bool = false
    private var currentTrackFavoriteIndex: String?
    private var trackChangeCancellable: AnyCancellable?

    // The car's list and style limits (CPSessionConfiguration). While the car is
    // moving it may limit lists (developers report as few as 12 rows), and
    // maximumItemCount isn't documented to follow that (developers report 500
    // while far fewer show), so pages also shrink on the limitedUserInterfaces
    // flag. contentStyle picks icon colors.
    private var sessionConfiguration: CPSessionConfiguration?
    private var listsLimited = false
    private var contentStyle: CPContentStyle = .dark

    /// Rows a limited list keeps. Apple gives no number; 12 is the lowest reported.
    private static let limitedListRows = 12
    /// Cap even when the car reports more: one page of a large library stays
    /// quick to load, and some cars report 500 while showing far fewer.
    private static let maxListRows = 100

    /// Lists that reload in place (updateSections, never a pop or push) when
    /// the limits shrink or the style changes, so a page that no longer fits gets
    /// a reachable More row and icons get the right color. Any list still in the
    /// stack is covered, not just the one on top.
    private final class RefreshableList {
        weak var template: CPListTemplate?
        /// Row limit and style the current contents were built for.
        var builtLimit: Int
        var builtStyle: CPContentStyle
        let usesIcons: Bool
        /// Bumped by each reload; a reply for an older one is dropped.
        var generation = 0
        let reload: (CPListTemplate) -> Void

        init(template: CPListTemplate, builtLimit: Int, builtStyle: CPContentStyle,
             usesIcons: Bool, reload: @escaping (CPListTemplate) -> Void) {
            self.template = template
            self.builtLimit = builtLimit
            self.builtStyle = builtStyle
            self.usesIcons = usesIcons
            self.reload = reload
        }
    }
    private var refreshableLists: [RefreshableList] = []

    /// Loads the covers of the list on screen; rows never wait for them.
    private lazy var rowCovers = CarPlayRowCovers { [weak self] url, completion in
        self?.coverFetch(url, completion) ?? {}
    }
    /// Downloads one row cover. Tests replace it.
    lazy var coverFetch: CarPlayRowCovers.Fetch = { [weak self] url, completion in
        let task = self?.fetchImage(url: url) { image in
            DispatchQueue.main.async { completion(image) }
        }
        return { task?.cancel() }
    }


    // MARK: - Services

    @objc func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                   didConnect interfaceController: CPInterfaceController) {
        let connectionStartTime = CFAbsoluteTimeGetCurrent()
        os_log(.info, log: logger, "🚗 CARPLAY WILL CONNECT")

        self.interfaceController = interfaceController
        interfaceController.delegate = self  // tells rowCovers which list is on screen
        sceneSession += 1
        homeConnection.sceneChanged()
        let session = sceneSession

        let configuration = CPSessionConfiguration(delegate: self)
        sessionConfiguration = configuration
        listsLimited = configuration.limitedUserInterfaces.contains(.lists)
        contentStyle = configuration.contentStyle
        os_log(.info, log: logger, "🚗 List limits: maximumItemCount %d, lists limited %{public}s, style %{public}s",
               CPListTemplate.maximumItemCount, listsLimited ? "yes" : "no",
               contentStyle.contains(.light) ? "light" : "dark")

        // Initialize coordinator if needed (non-blocking - connect is async)
        if AudioManager.shared.slimClient == nil {
            initializeCoordinator()
        }

        // PERFORMANCE FIX: Show template IMMEDIATELY with minimal content
        let immediateTemplate = buildImmediateHomeTemplate()
        self.browseTemplate = immediateTemplate

        // Configure Now Playing template with Up Next button and Shuffle button
        let nowPlayingTemplate = CPNowPlayingTemplate.shared
        nowPlayingTemplate.isUpNextButtonEnabled = true
        nowPlayingTemplate.add(self)  // Add self as observer for up next button taps

        // Build the Now Playing button row. Single source of truth — see
        // rebuildNowPlayingButtons(). Starts with shuffle (off) and no Keep
        // Playing button; both are refreshed once server shuffle state + DSTM
        // availability are synced after connection.
        rebuildNowPlayingButtons()

        // Re-sync the favorite star on every track change while CarPlay is up, so
        // the filled/empty state is always current (GH#92 option C). Subscribes to
        // NowPlayingManager's published title — keeps the hook CarPlay-local with no
        // edits to shared/audio code. dropFirst skips the initial value (connect
        // already syncs via resyncNowPlayingButtons).
        setupTrackChangeObserver()

        // Set template immediately - user sees UI right away
        interfaceController.setRootTemplate(immediateTemplate, animated: false) { [weak self] success, error in
            guard let self = self else { return }

            if let error = error {
                os_log(.error, log: self.logger, "❌ FAILED to set root template: %{public}s", error.localizedDescription)
            } else if !success {
                os_log(.error, log: self.logger, "❌ FAILED to set root template: success=false, no error")
            } else {
                let elapsed = CFAbsoluteTimeGetCurrent() - connectionStartTime
                os_log(.info, log: self.logger, "🚗 CARPLAY UI VISIBLE in %.3f seconds", elapsed)
            }
        }

        // EVENT-DRIVEN DATA LOADING: Load data as soon as coordinator is connected.
        // No hardcoded delays. If already connected, load immediately.
        hasLoadedData = false
        // A reconnect to another server (failover, server switch): the rows on
        // Home belong to the old one, and playing one would send its ids to the new.
        if let observer = homeServerObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        homeServerObserver = NotificationCenter.default.addObserver(
            forName: .slimProtoDidConnect,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            switch self.homeConnection.connected(hasLoadedHome: self.hasLoadedData,
                                                 homeIsForAnotherServer: self.homeLoader.isForAnotherServer) {
            case .none:
                break
            case .startLoad:
                // The first-connect observer is gone once Home has loaded, so
                // this is what brings Home back after a Retry.
                os_log(.info, log: self.logger, "✅ Connected after Retry - loading CarPlay home")
                self.showHomeAndRefreshData()
            case .reloadForNewServer:
                os_log(.info, log: self.logger, "🔄 Connected to a different server - reloading CarPlay home")
                self.showHomeLoadingRows()
                self.refreshHomeTemplateData()
            }
        }
        if let coordinator = AudioManager.shared.slimClient, coordinator.isConnected {
            os_log(.info, log: logger, "✅ Coordinator already connected - loading data immediately")
            loadCarPlayData()
        } else {
            os_log(.info, log: logger, "⏳ Waiting for coordinator connection...")
            // Observe connection state changes — kept alive even after timeout
            // so late connections still recover the UI
            connectionObserver = NotificationCenter.default.addObserver(
                forName: .slimProtoDidConnect,
                object: nil, queue: .main
            ) { [weak self] _ in
                guard let self = self, !self.hasLoadedData else { return }
                os_log(.info, log: self.logger, "✅ Coordinator connected (via notification) - loading data")
                self.loadCarPlayData()
            }

            // Timeout fallback: show error but keep observer alive for late recovery
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
                guard let self = self, self.sceneSession == session, !self.hasLoadedData else { return }
                // One more check in case connection happened without notification
                if let coordinator = AudioManager.shared.slimClient, coordinator.isConnected {
                    os_log(.info, log: self.logger, "✅ Coordinator connected (timeout check) - loading data")
                    self.loadCarPlayData()
                } else {
                    os_log(.error, log: self.logger, "❌ Coordinator not connected after 8s - showing error (observer still active)")
                    self.showConnectionError()
                    // NOTE: connectionObserver stays alive — if coordinator connects later,
                    // loadCarPlayData() will fire and replace the error template
                }
            }
        }

        os_log(.info, log: logger, "🚗 CARPLAY CONNECTED SUCCESSFULLY")
    }

    @objc func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                   didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        os_log(.info, log: logger, "🚗 CARPLAY WILL DISCONNECT")
        os_log(.info, log: logger, "  Template Scene: %{public}s", String(describing: templateApplicationScene))
        os_log(.info, log: logger, "  Interface Controller: %{public}s", String(describing: interfaceController))

        self.interfaceController = nil
        sceneSession += 1
        homeConnection.sceneChanged()
        pushesInFlight = 0  // a push cut off by the disconnect never completes
        // Clean up connection observer
        if let observer = connectionObserver {
            NotificationCenter.default.removeObserver(observer)
            connectionObserver = nil
        }
        trackChangeCancellable?.cancel()
        trackChangeCancellable = nil
        sessionConfiguration = nil
        refreshableLists = []
        rowCovers.cancel()
        hasLoadedData = false
        if let observer = homeServerObserver {
            NotificationCenter.default.removeObserver(observer)
            homeServerObserver = nil
        }
        // Replies still on their way belong to this session, and so does the data.
        homeLoader.invalidate()
        cachedNewMusic = []
        cachedRandomReleases = []
        cachedPlaylists = []
        cachedHomeServer = nil
        os_log(.info, log: logger, "  ✅ Interface controller cleared")
        os_log(.info, log: logger, "🚗 CARPLAY DISCONNECTED")
    }

    /// Load CarPlay browse data and sync shuffle state.
    /// Called once when coordinator connection is confirmed.
    private func loadCarPlayData() {
        guard !hasLoadedData else { return }
        hasLoadedData = true
        homeConnection.loadStarted()  // a Retry still waiting is done
        // Clean up observer since we no longer need it
        if let observer = connectionObserver {
            NotificationCenter.default.removeObserver(observer)
            connectionObserver = nil
        }
        refreshHomeTemplateData()
        syncShuffleButtonWithServer()
        syncDSTMAvailability()
    }

    // MARK: - Browse Actions

    private func handleResumePlayback() {
        os_log(.info, log: logger, "🚗 Resume playback requested from CarPlay Browse")

        // Ensure coordinator is initialized (may not be if only CarPlay scene is active)
        if AudioManager.shared.slimClient == nil {
            os_log(.info, log: logger, "⚠️ Coordinator not initialized - creating now...")
            initializeCoordinator()

            // CRITICAL FIX: Wait for connection before attempting recovery
            // coordinator.connect() is async - give it time to establish connection
            os_log(.info, log: logger, "⏳ Waiting 2s for coordinator to connect before recovery...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.attemptRecovery()
            }
        } else {
            // Coordinator already exists - attempt recovery immediately
            attemptRecovery()
        }
    }

    private func attemptRecovery() {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ Cannot resume - no coordinator available after init")
            return
        }

        // The same path as lock-screen Play: it takes over a silent recovery in
        // flight, plays saved copies offline, and resumes in place when LMS still
        // holds our paused stream (it only recovers by jump when LMS forgot us).
        // A direct audible jump here was skipped 3s after an app-open recovery
        // (device log 2026-10-25) and jumped LMS during offline playback.
        os_log(.info, log: logger, "✅ Resuming like lock-screen Play...")
        coordinator.sendLockScreenCommand("play")
    }

    private func initializeCoordinator() {
        let settings = SettingsManager.shared
        let audioManager = AudioManager.shared

        os_log(.info, log: logger, "🔧 Initializing SlimProto coordinator from CarPlay...")

        // Create coordinator with audio manager
        let coordinator = SlimProtoCoordinator(audioManager: audioManager)

        // Connect coordinator to audio manager
        audioManager.setSlimClient(coordinator)

        // Configure with server settings
        coordinator.updateServerSettings(
            host: settings.activeServerHost,
            port: UInt16(settings.activeServerSlimProtoPort)
        )

        // Connect to server
        coordinator.connect()

        os_log(.info, log: logger, "✅ Coordinator initialized and connected")
    }

    private func pushNowPlayingTemplate() {
        guard let interfaceController = interfaceController else {
            os_log(.error, log: logger, "❌ Cannot push Now Playing - no interface controller")
            return
        }

        os_log(.info, log: logger, "📱 Showing Now Playing template...")

        let nowPlayingTemplate = CPNowPlayingTemplate.shared

        // Pop to root first to avoid exceeding CarPlay's 5-template stack limit,
        // then push Now Playing. This works regardless of browse depth.
        interfaceController.popToRootTemplate(animated: false) { [weak self] success, error in
            guard let self = self else { return }

            self.pushTemplateSafely(nowPlayingTemplate, animated: true) { success, error in
                if let error = error {
                    os_log(.error, log: self.logger, "❌ Failed to push Now Playing template: %{public}s", error.localizedDescription)
                } else if success {
                    os_log(.info, log: self.logger, "✅ Now Playing template displayed")
                    // Refresh button state — shuffle mode / DSTM availability can
                    // have changed since connect (the only other sync point).
                    self.resyncNowPlayingButtons()
                }
            }
        }
    }

    /// Push a template only when CarPlay's 5-template stack cap allows it.
    /// Exceeding the cap raises NSException in CPInterfaceController
    /// (clientExceededHierarchyDepthLimit) and crashes the app — refuse and
    /// log instead. All pushTemplate calls must go through here.
    ///
    /// At the cap, a list replaces the screen on top instead of doing nothing
    /// (Home → Artists → B → artist → album hit it): Back then skips the
    /// replaced screen. Only a push that names the screen it was opened from
    /// (`from`) may do that, and only while that screen is still on top, so a
    /// late reply never pops a screen the user moved to since.
    private func pushTemplateSafely(_ template: CPTemplate, animated: Bool,
                                    from: CPTemplate? = nil,
                                    completion: ((Bool, Error?) -> Void)? = nil) {
        guard let interfaceController = interfaceController else {
            os_log(.error, log: logger, "❌ Cannot push template - no interface controller")
            completion?(false, nil)
            return
        }
        let stack = interfaceController.templates.map { $0 is CPNowPlayingTemplate }
        let pushingNowPlaying = template is CPNowPlayingTemplate
        let replaceAtCap = Self.mayReplace(top: interfaceController.topTemplate, from: from)
        let action = Self.pushAction(stack: stack, inFlight: pushesInFlight,
                                     pushingNowPlaying: pushingNowPlaying, replaceAtCap: replaceAtCap)
        switch action {
        case .push:
            pushesInFlight += 1
            rowCovers.load(template)
            interfaceController.pushTemplate(template, animated: animated) { [weak self] success, error in
                if let self = self {
                    self.pushesInFlight = max(0, self.pushesInFlight - 1)
                    if !success {
                        self.rowCovers.stop(template)
                        // The push took the covers from the list still on screen.
                        if let shown = self.interfaceController?.topTemplate {
                            self.rowCovers.load(shown)
                        }
                        os_log(.error, log: self.logger, "❌ %{public}s push failed: %{public}s",
                               String(describing: type(of: template)), error?.localizedDescription ?? "no error")
                    }
                }
                completion?(success, error)
            }
        case .replaceTop:
            os_log(.default, log: logger, "🔁 CarPlay stack at %d: %{public}s replaces the top screen",
                   stack.count, String(describing: type(of: template)))
            // The pop holds the freed slot, so nothing else claims it meanwhile.
            pushesInFlight += 1
            interfaceController.popTemplate(animated: false) { [weak self] _, _ in
                guard let self = self else {
                    completion?(false, nil)
                    return
                }
                self.pushesInFlight = max(0, self.pushesInFlight - 1)
                self.pushTemplateSafely(template, animated: animated, completion: completion)
            }
        case .refuse:
            os_log(.error, log: logger, "⛔ Refusing %{public}s push — CarPlay stack at %d (%d in flight), limit %d",
                   String(describing: type(of: template)), stack.count + pushesInFlight, pushesInFlight,
                   Self.depthLimit(nowPlayingInStack: stack.contains(true), pushingNowPlaying: pushingNowPlaying))
            completion?(false, nil)
        }
    }

    enum PushAction: Equatable { case push, replaceTop, refuse }

    /// A push may replace the top screen only if it was opened from that screen.
    static func mayReplace(top: AnyObject?, from: AnyObject?) -> Bool {
        guard let from = from else { return false }
        return top === from
    }

    /// What a push does with the current stack (`stack[i]` is true for Now
    /// Playing). Replacing needs no push in flight (the top might not be what
    /// it looks like yet) and must leave a stack the push fits in, judged
    /// without the popped screen: popping Now Playing lowers the limit to 4.
    /// Now Playing itself is never pushed by replacing a screen.
    static func pushAction(stack: [Bool], inFlight: Int, pushingNowPlaying: Bool,
                           replaceAtCap: Bool) -> PushAction {
        let limit = depthLimit(nowPlayingInStack: stack.contains(true), pushingNowPlaying: pushingNowPlaying)
        if stack.count + inFlight < limit { return .push }
        guard replaceAtCap, !pushingNowPlaying, inFlight == 0, stack.count > 1 else { return .refuse }
        let remaining = stack.dropLast()
        let limitAfterPop = depthLimit(nowPlayingInStack: remaining.contains(true), pushingNowPlaying: false)
        return remaining.count < limitAfterPop ? .replaceTop : .refuse
    }

    /// The stack depth a push may reach. Now Playing counts as a template, and
    /// CarPlay puts it on top by itself (its Now Playing button, the iOS 27
    /// MiniPlayer) without asking us, which crashed 1.8.0 (1) at the cap. So our
    /// lists stop one short of the cap while Now Playing isn't in the stack.
    static func depthLimit(nowPlayingInStack: Bool, pushingNowPlaying: Bool) -> Int {
        return pushingNowPlaying || nowPlayingInStack
            ? maxTemplateDepth
            : maxTemplateDepth - 1
    }

    /// Re-pull server-driven Now Playing button state (shuffle mode + DSTM
    /// availability). The connect-time sync in loadCarPlayData() runs once, so
    /// without this the shuffle button goes stale whenever shuffle is changed
    /// outside CarPlay or the user returns to Now Playing later. No-ops cleanly
    /// when the coordinator isn't available yet.
    private func resyncNowPlayingButtons() {
        syncShuffleButtonWithServer()
        syncDSTMAvailability()
        syncFavoriteButtonWithServer()
    }

    // MARK: - CPInterfaceControllerDelegate

    /// Back to a list whose covers were cut short: load the rest.
    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        rowCovers.load(aTemplate)
    }

    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        rowCovers.stop(aTemplate)
    }

    // MARK: - Scene Lifecycle

    func sceneDidBecomeActive(_ scene: UIScene) {
        os_log(.info, log: logger, "🚗 CARPLAY SCENE BECAME ACTIVE")
        // Catches the "tapped Now Playing from the CarPlay dashboard" path,
        // which never goes through our pushNowPlayingTemplate(). Keeps the
        // shuffle button in sync with the actual player state.
        resyncNowPlayingButtons()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        os_log(.info, log: logger, "🚗 CARPLAY SCENE WILL RESIGN ACTIVE")
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        os_log(.info, log: logger, "🚗 CARPLAY SCENE ENTERING FOREGROUND")
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        os_log(.info, log: logger, "🚗 CARPLAY SCENE ENTERED BACKGROUND")
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        os_log(.info, log: logger, "🚗 CARPLAY SCENE DID DISCONNECT")
    }
    
    // MARK: - Playlist and Up Next Functionality
    
    private func showPlaylists() {
        os_log(.info, log: logger, "📂 Showing playlists in CarPlay")

        let openedFrom = interfaceController?.topTemplate
        let server = SettingsManager.shared.serverToken
        fetchPlaylists { [weak self] playlists in
            self?.displayPlaylists(playlists, server: server, from: openedFrom)
        }
    }

    private func displayPlaylists(_ playlists: [Playlist], server: String, from: CPTemplate? = nil) {
        showPagedList(title: String(localized: "Playlists"), server: server, emptyText: String(localized: "No playlists"), from: from) { [weak self] offset, limit, done in
            guard let self = self else { return }
            let page = playlists.dropFirst(offset).prefix(limit)
            let items = page.map { playlist -> CPListItem in
                let item = CPListItem(
                    text: playlist.name,
                    detailText: playlist.trackCountDisplay,
                    image: nil,
                    accessoryImage: nil,
                    accessoryType: .disclosureIndicator
                )
                item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                    self?.handlePlaylistSelection(playlist: playlist, server: server)
                    completion()
                }
                return item
            }
            done(items, playlists.count)
        }
    }
    
    /// `server`: the server the playlist came from (`serverToken`).
    func handlePlaylistSelection(playlist: Playlist, server: String = SettingsManager.shared.serverToken) {
        os_log(.info, log: logger, "🎵 Selected playlist: %{public}s (%{public}s)", playlist.name, playlist.id)
        displayPlaylistTracks(playlist: playlist, server: server)
    }
    
    private func loadPlaylistDirectly(playlist: Playlist, server: String) {
        guard isStillOn(server, title: playlist.name, replacing: interfaceController?.topTemplate),
              let numericId = playlist.originalNumericId else { return }
        guard let coordinator = AudioManager.shared.slimClient else {
            showErrorMessage(String(localized: "No connection to LMS server"))
            return
        }

        let playerID = SettingsManager.shared.playerMACAddress
        os_log(.info, log: logger, "📂 Loading playlist directly: %{public}s (Player: %{public}s)", playlist.name, playerID)

        // LMS automatically starts from beginning (play_index is unreliable)
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playlistcontrol", "cmd:load", "playlist_id:\(numericId)"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else { return }

            DispatchQueue.main.async {
                if !response.isEmpty {
                    os_log(.info, log: self.logger, "✅ Playlist loaded successfully: %{public}s", playlist.name)
                    // Push to Now Playing
                    self.pushNowPlayingTemplate()
                } else {
                    os_log(.error, log: self.logger, "❌ Failed to load playlist")
                    self.showErrorMessage(String(localized: "Failed to load playlist. Please check connection and try again."))
                }
            }
        }
    }
    
    private func displayPlaylistTracks(playlist: Playlist, server: String) {
        // Playing an empty playlist would only clear the queue.
        var isEmpty = false
        let leading: () -> [CPListSection] = { [weak self] in
            if isEmpty { return [] }
            let playAllItem = CPListItem(
                text: String(localized: "Play All"),
                detailText: String(localized: "Play entire playlist"),
                image: nil,
                accessoryImage: nil,
                accessoryType: .disclosureIndicator
            )
            playAllItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                self?.loadPlaylistDirectly(playlist: playlist, server: server)
                completion()
            }
            return [CPListSection(items: [playAllItem])]
        }

        showPagedList(title: playlist.name, server: server, leadingSections: leading,
                      emptyText: String(localized: "No tracks")) { [weak self] offset, limit, done in
            guard let self = self else { return }
            self.fetchPlaylistTracks(playlist: playlist, offset: offset, limit: limit) { [weak self] tracks, total in
                guard let self = self else { return }

                guard let tracks = tracks else {
                    done(nil, 0)
                    return
                }
                isEmpty = total == 0
                let placeholder = self.createMusicPlaceholderImage()
                let items = tracks.map { track -> CPListItem in
                    let item = CPListItem(
                        text: track.title,
                        detailText: track.detailText,
                        image: placeholder,
                        accessoryImage: nil,
                        accessoryType: .disclosureIndicator
                    )
                    // Use coverID if available, otherwise use track ID as fallback (LMS App pattern)
                    item.userInfo = self.rowCover(coverID: track.artworkURL ?? track.id)
                    item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                        // Use the playlist index from LMS, not the array index
                        if let playlistIndex = track.playlistIndex {
                            self?.playPlaylistTrack(playlist: playlist, server: server, trackIndex: playlistIndex, track: track)
                        } else {
                            os_log(.error, log: self?.logger ?? OSLog.default, "❌ Track missing playlist index")
                        }
                        completion()
                    }
                    return item
                }
                done(items, total)
            }
        }
    }
    
    private func playPlaylistTrack(playlist: Playlist, server: String, trackIndex: Int, track: PlaylistTrack) {
        guard isStillOn(server, title: playlist.name, replacing: interfaceController?.topTemplate) else { return }
        os_log(.info, log: logger, "🎯 Playing track %d from playlist: %{public}s", trackIndex, track.title)

        guard let coordinator = AudioManager.shared.slimClient else {
            return
        }

        let playerID = SettingsManager.shared.playerMACAddress

        // Not playlistcontrol: that leaves out what the player's virtual library
        // hides, and trackIndex is a place in the whole playlist.
        if let numericId = playlist.originalNumericId {
            let loadCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": [playerID, ["playlist", "loadtracks", "playlist.id=\(numericId)", "", "", trackIndex]]
            ]

            coordinator.sendJSONRPCCommandDirect(loadCommand) { [weak self] loadResponse in
                guard let self = self else { return }

                DispatchQueue.main.async {
                    if !loadResponse.isEmpty {
                        os_log(.info, log: self.logger, "✅ Successfully loaded playlist at track: %{public}s", track.title)
                        self.pushNowPlayingTemplate()
                    } else {
                        os_log(.error, log: self.logger, "❌ Failed to load playlist")
                    }
                }
            }
        } else {
            os_log(.error, log: logger, "❌ Cannot play specific track from non-database playlist")
        }
    }
    
    private func showUpNextQueue() {
        os_log(.info, log: logger, "📋 Showing Up Next queue in CarPlay")

        fetchPlayerStatus { [weak self] status in
            guard let self = self, let status = status else { return }
            self.displayUpNextQueue(from: status)
        }
    }
    
    func displayUpNextQueue(from status: [String: Any]) {
        // Get playlist info
        let currentIndex = SlimProtoCoordinator.playlistIndex(fromStatus: status) ?? 0
        let totalTracks = SlimProtoCoordinator.playlistTracks(fromStatus: status) ?? 0
        let playlistName = status["playlist_name"] as? String ?? "Current Queue"

        // Extract track data with both coverID and track ID
        var trackDataArray: [(title: String, artist: String?, duration: Double?, playlistIndex: Int?, trackID: String?, coverID: String?, isCurrentTrack: Bool)] = []

        if let playlistLoop = status["playlist_loop"] as? [[String: Any]] {
            // Limit to first 15 tracks for performance
            let tracksToShow = Array(playlistLoop.prefix(15))

            for (index, trackData) in tracksToShow.enumerated() {
                let title = trackData["title"] as? String ?? String(localized: "Unknown Track")
                let artist = trackData["artist"] as? String
                let duration = SlimProtoCoordinator.durationValue(trackData["duration"])
                let playlistIndex = trackData["playlist index"] as? Int
                let isCurrentTrack = (index == 0)

                // Get track ID
                let trackID: String?
                if let stringID = trackData["id"] as? String {
                    trackID = stringID
                } else if let intID = trackData["id"] as? Int {
                    trackID = String(intID)
                } else {
                    trackID = nil
                }

                // Get coverID if available
                let coverID: String?
                if let stringCoverID = trackData["coverid"] as? String {
                    coverID = stringCoverID
                } else if let intCoverID = trackData["coverid"] as? Int {
                    coverID = String(intCoverID)
                } else {
                    coverID = nil
                }

                trackDataArray.append((title, artist, duration, playlistIndex, trackID, coverID, isCurrentTrack))
            }
        }

        let placeholder = createMusicPlaceholderImage()
        var queueItems: [CPListItem] = []

        for trackData in trackDataArray {
            var detailText = trackData.artist ?? ""
            if let dur = trackData.duration, dur > 0 {
                let minutes = Int(dur) / 60
                let seconds = Int(dur) % 60
                let timeStr = String(format: "%d:%02d", minutes, seconds)
                detailText = trackData.artist != nil ? "\(trackData.artist!) • \(timeStr)" : timeStr
            }

            let displayText = trackData.isCurrentTrack ? "▶︎ \(trackData.title)" : trackData.title

            let item = CPListItem(
                text: displayText,
                detailText: detailText,
                image: placeholder,
                accessoryImage: nil,
                accessoryType: trackData.isCurrentTrack ? .none : .disclosureIndicator
            )
            // Use coverID if available, otherwise track ID as fallback (LMS App pattern)
            item.userInfo = rowCover(coverID: trackData.coverID ?? trackData.trackID)

            // Add handler for non-current tracks to allow jumping
            if !trackData.isCurrentTrack, let trackIndex = trackData.playlistIndex {
                item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                    self?.jumpToTrack(trackIndex)
                    completion()
                }
            }

            queueItems.append(item)
        }

        // Show message if no tracks
        if queueItems.isEmpty {
            let emptyItem = CPListItem(
                text: String(localized: "No Tracks"),
                detailText: String(localized: "Queue is empty"),
                image: nil,
                accessoryImage: nil,
                accessoryType: .none
            )
            queueItems.append(emptyItem)
        }

        let upNextTemplate = CPListTemplate(
            title: String(localized: "Up Next (\(String(currentIndex + 1))/\(String(totalTracks)))"),
            sections: [CPListSection(items: queueItems)]
        )

        self.upNextTemplate = upNextTemplate

        // Pop back to Now Playing first, then push fresh Up Next
        // Prevents stacking multiple Up Next templates on repeated taps
        self.interfaceController?.popToRootTemplate(animated: false) { [weak self] _, _ in
            guard let self = self else { return }
            let nowPlaying = CPNowPlayingTemplate.shared
            self.pushTemplateSafely(nowPlaying, animated: false) { _, _ in
                self.pushTemplateSafely(upNextTemplate, animated: true)
            }
        }
        os_log(.info, log: self.logger, "✅ Displayed Up Next queue with %d tracks", queueItems.count)
    }
    
    private func skipToNext() {
        guard let coordinator = AudioManager.shared.slimClient else { return }
        coordinator.sendLockScreenCommand("next")
    }

    private func skipToPrevious() {
        guard let coordinator = AudioManager.shared.slimClient else { return }
        coordinator.sendLockScreenCommand("previous")
    }

    private func jumpToTrack(_ trackIndex: Int) {
        os_log(.info, log: logger, "⏭️ Jumping to track index: %d", trackIndex)

        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available")
            return
        }

        let playerID = SettingsManager.shared.playerMACAddress
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playlist", "index", trackIndex]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }

                if !response.isEmpty {
                    os_log(.info, log: self.logger, "✅ Successfully jumped to track %d", trackIndex)
                    // Pop back to Now Playing screen (one level up from Up Next),
                    // unless the user already left Up Next while the jump was in flight.
                    if let interfaceController = self.interfaceController,
                       let upNext = self.upNextTemplate,
                       interfaceController.topTemplate === upNext {
                        self.pushesInFlight += 1
                        interfaceController.popTemplate(animated: true) { [weak self] _, _ in
                            guard let self = self else { return }
                            self.pushesInFlight = max(0, self.pushesInFlight - 1)
                        }
                    }
                } else {
                    os_log(.error, log: self.logger, "❌ Failed to jump to track")
                }
            }
        }
    }

    // MARK: - Playlist ID Helper

    /// Gets the correct LMS playlist identifier to use in JSON-RPC commands
    /// Priority: 1) originalNumericId, 2) url (decoded), 3) id (fallback)
    private func getPlaylistIdentifier(_ playlist: Playlist) -> String {
        if let numericId = playlist.originalNumericId {
            os_log(.debug, log: logger, "📋 Using numeric ID for playlist: %d", numericId)
            return String(numericId)
        } else if let encodedUrl = playlist.url {
            // URL-decode the URL for JSON-RPC commands (LMS expects decoded URLs)
            let decodedUrl = encodedUrl.removingPercentEncoding ?? encodedUrl
            os_log(.debug, log: logger, "📋 Using URL for playlist: %{public}s", encodedUrl.maskingURLCredentials)
            return decodedUrl
        } else {
            os_log(.debug, log: logger, "📋 Using string ID for playlist: %{public}s", playlist.id)
            return playlist.id
        }
    }

    // MARK: - Data Parsing Helpers

    private func parsePlaylists(_ data: [[String: Any]]) -> [Playlist] {
        return data.compactMap { playlistData in
            do {
                let jsonData = try JSONSerialization.data(withJSONObject: playlistData)
                return try JSONDecoder().decode(Playlist.self, from: jsonData)
            } catch {
                os_log(.error, log: logger, "❌ Failed to parse playlist: %{public}s", error.localizedDescription)
                return nil
            }
        }
    }

    // MARK: - LMS Data Fetching Helpers

    private func fetchPlaylists(completion: @escaping ([Playlist]) -> Void) {
        fetchPlaylistsResult { completion($0 ?? []) }
    }

    /// nil: the request failed (an empty array is a real, empty answer).
    private func fetchPlaylistsResult(completion: @escaping ([Playlist]?) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available for playlists")
            completion(nil)
            return
        }

        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["playlists", 0, 1000, "tags:su"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion(nil)
                return
            }

            DispatchQueue.main.async {
                guard let playlistsLoop = CarPlaySceneDelegate.loop("playlists_loop", in: response) else {
                    os_log(.error, log: self.logger, "❌ Invalid playlists response format")
                    completion(nil)
                    return
                }

                let playlists = self.parsePlaylists(playlistsLoop)
                completion(playlists)
            }
        }
    }

    static let playlistTrackTags = "tags:dalc"
    static let upNextTags = "tags:IRadc"
    static let albumTrackTags = "tags:daltc"

    /// One page of a playlist's tracks, plus the playlist's track count.
    /// nil: the request failed (an empty array is a real, empty answer).
    private func fetchPlaylistTracks(playlist: Playlist, offset: Int, limit: Int,
                                     completion: @escaping ([PlaylistTrack]?, Int) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available for playlist tracks")
            completion(nil, 0)
            return
        }

        // The playlists tracks query requires the playlist ID as a parameter string
        guard let numericId = playlist.originalNumericId else {
            os_log(.error, log: logger, "❌ Cannot fetch tracks - playlist has no numeric ID")
            completion(nil, 0)
            return
        }

        os_log(.info, log: logger, "🔍 Fetching tracks for playlist: %{public}s (ID: %d)", playlist.name, numericId)

        // This is a server query, not a player command - use "" for player ID
        // IMPORTANT: Use the format from LMS App - "playlist_id:ID" as a string parameter
        // Tags: d=duration, a=artist, l=album, c=coverid (for artwork; uppercase C is compilation)
        // One page per request: a 634-track playlist takes ~2s to fetch whole.
        // (Start -1 and 0 both return the first track; 0 is what paging needs.)
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["playlists", "tracks", offset, limit, "playlist_id:\(numericId)", Self.playlistTrackTags]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion(nil, 0)
                return
            }

            DispatchQueue.main.async {
                // LMS always sends the count, and leaves the loop out when it is 0.
                guard let tracksLoop = Self.loop("playlisttracks_loop", in: response),
                      let total = Self.intValue((response["result"] as? [String: Any])?["count"]) else {
                    os_log(.error, log: self.logger, "❌ Invalid playlist tracks response format")
                    completion(nil, 0)
                    return
                }

                let tracks = PlaylistTrack.parseLoop(tracksLoop)
                guard !tracks.isEmpty || offset >= total else {
                    os_log(.error, log: self.logger, "❌ No usable tracks among %d (offset %d)", total, offset)
                    completion(nil, 0)
                    return
                }
                os_log(.info, log: self.logger, "✅ Fetched %d of %d tracks for playlist (offset %d)", tracks.count, total, offset)
                completion(tracks, total)
            }
        }
    }

    private func fetchPlayerStatus(completion: @escaping ([String: Any]?) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available for player status")
            completion(nil)
            return
        }

        let playerID = SettingsManager.shared.playerMACAddress
        // Request current track + next 14 tracks (15 total) for Up Next display
        // Tags: I=track_id, R=rating, a=artist, d=duration, c=coverid (uppercase C is compilation)
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 15, Self.upNextTags]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion(nil)
                return
            }

            DispatchQueue.main.async {
                if let result = response["result"] as? [String: Any] {
                    completion(result)
                } else {
                    os_log(.error, log: self.logger, "❌ Invalid status response format")
                    completion(nil)
                }
            }
        }
    }

    // MARK: - Artwork Loading

    /// Shared image fetch core: 3s timeout + optional HTTP Basic auth header.
    /// Callers build the URL (coverID thumbnail via `rowCover`, favorite icon
    /// via `favoriteArtworkURL`, …). BASS callbacks aside, this runs on a
    /// URLSession queue; callers marshal `completion` to main as needed.
    private func fetchImage(url: URL, completion: @escaping (UIImage?) -> Void) -> URLSessionDataTask {
        // The LMS login goes to the active server only (bd 92bz.1): favorite
        // icons can be absolute URLs on other hosts.
        let task = ArtworkRequest(url: url, timeout: 3.0).dataTask { data, _, _ in
            if let data = data, let image = UIImage(data: data) {
                completion(image)
            } else {
                completion(nil)
            }
        }
        task.resume()
        return task
    }

    /// The cover of a list row, for `CPListItem.userInfo`; `rowCovers` loads it
    /// once the list shows. nil: the row keeps its placeholder.
    private func rowCover(coverID: String?, ignoresCap: Bool = false) -> CarPlayRowCover? {
        guard let coverID = coverID, !coverID.isEmpty else { return nil }
        // Request 200x200 thumbnail for CarPlay list views — full-res is too slow
        let urlString = SettingsManager.shared.buildURLString(path: "/music/\(coverID)/cover_200x200_o.jpg")
        return URL(string: urlString).map { CarPlayRowCover(url: $0, ignoresCap: ignoresCap) }
    }

    /// Resolve a favorite's `icon`/`image` string into a loadable artwork URL.
    /// Pure + unit-tested (`CarPlayArtworkTests`). iOS/CarPlay twin of tvOS
    /// `LMSArtworkURL.favoriteIcon` — kept separate on purpose: auth differs
    /// (header here vs URL-embedded credentials on tvOS) and CarPlay force-requests
    /// a 200x200 thumbnail for local `/music/<id>` covers. Handles the three shapes
    /// LMS returns (verified on 192.168.1.8):
    ///   1. absolute "http(s)://…"           -> used as-is
    ///   2. server-relative "/imageproxy/…"  -> host+port + path
    ///   3. relative "music/<id>/cover.png"  -> host+port + "/" + path
    /// For local `music/<id>/cover.*` art, rewrite to the `cover_200x200_o.*`
    /// thumbnail variant. `/imageproxy/` and plugin icons pass through unresized
    /// (server sends them small). Returns nil for nil/empty.
    static func favoriteArtworkURL(from icon: String?, host: String, port: Int, useHTTPS: Bool = false) -> URL? {
        guard let raw = icon, !raw.isEmpty else { return nil }

        // Absolute URL — use verbatim.
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw)
        }

        // Rewrite full-res local cover art to a CarPlay-sized thumbnail:
        //   music/<id>/cover.png -> music/<id>/cover_200x200_o.png
        var path = raw
        if (path.hasPrefix("music/") || path.hasPrefix("/music/")),
           !path.contains("_200x200_"),
           let coverDot = path.range(of: "/cover.") {
            path.replaceSubrange(coverDot, with: "/cover_200x200_o.")
        }

        var components = URLComponents()
        components.scheme = useHTTPS ? "https" : "http"
        components.host = host
        components.port = port
        let prefixed = path.hasPrefix("/") ? path : "/" + path
        // LMS sends these paths ALREADY percent-encoded — a URL-set favorite icon
        // arrives as "/imageproxy/https%3A%2F%2F…/image.png". `components.path`
        // re-encodes the '%' signs (%3A → %253A), and the server answers the
        // mangled imageproxy request with its radio.png fallback — the "black
        // antenna icon" on every URL-icon favorite (GH#92). Preserve existing
        // escapes; the round-trip guard rejects malformed escapes, which would
        // trap in the percentEncodedPath setter.
        let allowed = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: "%"))
        if let encoded = prefixed.addingPercentEncoding(withAllowedCharacters: allowed),
           encoded.removingPercentEncoding != nil {
            components.percentEncodedPath = encoded
        } else {
            components.path = prefixed
        }
        return components.url
    }

    // MARK: - Favorites (GH#92)

    /// CarPlay Favorites entry point — fetch the user's starred list, then push
    /// a CPListTemplate of top-level playable favorites. Mirrors the
    /// showPlaylists → fetch → display skeleton.
    private func showFavorites() {
        os_log(.info, log: logger, "⭐ Showing favorites in CarPlay")
        let openedFrom = interfaceController?.topTemplate
        fetchFavorites { [weak self] favorites in
            self?.displayFavorites(favorites, from: openedFrom)
        }
    }

    /// System-scoped favorites LIST. Up to 500; displayFavorites pages them.
    ///
    /// Do NOT pass "feedMode:1": it switches the response to OPML shape
    /// (result.items, no per-item id) which breaks tap-to-play. Without it LMS
    /// returns result.loop_loop with proper id values usable as item_id:N.
    private func fetchFavorites(itemID: String? = nil, completion: @escaping ([FavoriteItem]) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available for favorites")
            completion([])
            return
        }

        // Top level passes no item_id; a folder drill appends item_id:<id> to
        // fetch that folder's children (verified on 192.168.1.8: dotted child ids).
        var favoritesQuery: [Any] = ["favorites", "items", 0, 500, "want_url:1"]
        if let itemID = itemID {
            favoritesQuery.append("item_id:\(itemID)")
        }
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", favoritesQuery]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion([])
                return
            }

            DispatchQueue.main.async {
                guard let result = response["result"] as? [String: Any] else {
                    os_log(.error, log: self.logger, "❌ Invalid favorites response format")
                    completion([])
                    return
                }
                if let loop = result["loop_loop"] as? [[String: Any]] {
                    completion(FavoriteItem.parseLoop(loop))
                } else {
                    completion([])
                }
            }
        }
    }

    /// Render one level of favorites. `title` is "Favorites" at the top level,
    /// or the folder name when drilling. Folders get a disclosure chevron and
    /// drill; everything else plays on tap. Artwork loads async and fills rows
    /// in after the push (capped — see below).
    func displayFavorites(_ favorites: [FavoriteItem], title: String = String(localized: "Favorites"), from: CPTemplate? = nil) {
        // Empty list: show an explicit row, not a blank template.
        guard !favorites.isEmpty else {
            let emptyItem = CPListItem(
                text: String(localized: "No favorites"),
                detailText: String(localized: "Add favorites in LyrPlay to see them here"),
                image: nil,
                accessoryImage: nil,
                accessoryType: .none
            )
            let template = CPListTemplate(title: title, sections: [CPListSection(items: [emptyItem])])
            pushTemplateSafely(template, animated: true, from: from)
            os_log(.info, log: logger, "⭐ Favorites empty — showed placeholder (%{public}s)", title)
            return
        }

        // Folders first, then everything else in insertion order (stable within
        // each group). CarPlay truncates long lists — more aggressively while
        // driving — and folders are the newest favorites (last in insertion
        // order), so without this they fall off the bottom first.
        let ordered = favorites.filter { $0.isFolder } + favorites.filter { !$0.isFolder }

        showPagedList(title: title, from: from) { [weak self] offset, limit, done in
            guard let self = self else { return }
            let page = Array(ordered.dropFirst(offset).prefix(limit))

            let settings = SettingsManager.shared
            let placeholder = self.createMusicPlaceholderImage()
            let favoriteItems = page.map { favorite -> CPListItem in
                let item = CPListItem(
                    text: favorite.name,
                    detailText: favorite.isFolder ? String(localized: "Folder") : nil,
                    image: placeholder,
                    accessoryImage: nil,
                    accessoryType: favorite.isFolder ? .disclosureIndicator : .none
                )
                item.userInfo = CarPlaySceneDelegate.favoriteArtworkURL(
                    from: favorite.icon,
                    host: settings.activeServerHost,
                    port: settings.activeServerWebPort,
                    useHTTPS: settings.activeServerWebUseHTTPS
                ).map { CarPlayRowCover(url: $0) }
                item.handler = { [weak self] (_: CPSelectableListItem, completion: @escaping () -> Void) in
                    self?.handleFavoriteSelection(favorite)
                    completion()
                }
                return item
            }
            done(favoriteItems, ordered.count)
        }
    }

    private func handleFavoriteSelection(_ favorite: FavoriteItem) {
        // Folders drill; everything else (albums, tracks, radio, podcast
        // episodes — anything isAudio or url-bearing) plays on tap.
        if favorite.isFolder {
            drillIntoFolder(favorite)
            return
        }

        os_log(.info, log: logger, "▶️ Play favorite: %{public}s", favorite.name)

        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available to play favorite")
            showErrorMessage(String(localized: "No connection to LMS server"))
            return
        }

        // Player-targeted. `favorites playlist play item_id:N` per lms-material
        // RADIOS_BASE_ACTIONS — keyed by FavoriteItem.id, NOT url.
        let playerID = SettingsManager.shared.playerMACAddress
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["favorites", "playlist", "play", "item_id:\(favorite.id)"]]
        ]
        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { _ in }

        pushNowPlayingTemplate()
    }

    /// Drill into a favorites FOLDER (hasitems, non-audio) by fetching its
    /// children and pushing a new list. At CarPlay's template cap the folder
    /// replaces the screen on top (pushTemplateSafely). Where even that can't
    /// fit (another push in flight), show a modal alert instead.
    private func drillIntoFolder(_ folder: FavoriteItem) {
        os_log(.info, log: logger, "📂 Drill into favorites folder: %{public}s", folder.name)

        // At the cap the folder replaces the top screen (pushTemplateSafely);
        // the alert is for a stack where even that can't fit.
        let stack = interfaceController?.templates.map { $0 is CPNowPlayingTemplate } ?? []
        let stackDepth = stack.count + pushesInFlight
        guard Self.pushAction(stack: stack, inFlight: pushesInFlight, pushingNowPlaying: false,
                              replaceAtCap: true) != .refuse else {
            // Present modally — a push here would itself exceed the cap and crash
            let alert = CPAlertTemplate(
                titleVariants: [String(localized: "Can’t open this folder right now — try again")],
                actions: [CPAlertAction(title: String(localized: "OK"), style: .default) { [weak self] _ in
                    self?.interfaceController?.dismissTemplate(animated: true, completion: nil)
                }]
            )
            interfaceController?.presentTemplate(alert, animated: true, completion: nil)
            os_log(.info, log: logger, "⛔ Favorites folder too deep for CarPlay (%d templates)", stackDepth)
            return
        }

        let openedFrom = interfaceController?.topTemplate
        fetchFavorites(itemID: folder.id) { [weak self] items in
            self?.displayFavorites(items, title: folder.name, from: openedFrom)
        }
    }

    // MARK: - Error Handling

    private func showErrorMessage(_ message: String) {
        let errorItem = CPListItem(
            text: String(localized: "Error"),
            detailText: message,
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )

        let errorTemplate = CPListTemplate(
            title: "LyrPlay",
            sections: [CPListSection(items: [errorItem])]
        )

        pushTemplateSafely(errorTemplate, animated: true)
        os_log(.error, log: logger, "🚗 CarPlay error: %{public}s", message)
    }

    /// Shows connection error state with retry button
    /// Called when initial CarPlay connection fails or network requests timeout
    private func showConnectionError() {
        os_log(.error, log: logger, "🚗 Showing connection error state in CarPlay")

        // Resume button - still available even when disconnected
        let resumeItem = CPListItem(
            text: String(localized: "▶︎ Resume Playback"),
            detailText: String(localized: "Start or resume from saved position"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )
        resumeItem.handler = { [weak self] item, completion in
            self?.handleResumePlayback()
            self?.pushNowPlayingTemplate()
            completion()
        }

        // Connection error item with retry action
        let errorItem = CPListItem(
            text: String(localized: "⚠️ Cannot Connect to Server"),
            detailText: String(localized: "Check network connection and server status"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )

        // Retry button
        let retryItem = CPListItem(
            text: String(localized: "🔄 Retry Connection"),
            detailText: String(localized: "Attempt to reconnect to LMS server"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        retryItem.handler = { [weak self] item, completion in
            self?.retryConnection()
            completion()
        }

        let errorTemplate = CPListTemplate(
            title: "LyrPlay",
            sections: [CPListSection(items: [resumeItem, errorItem, retryItem])]
        )

        // Update the root template with error state
        interfaceController?.setRootTemplate(errorTemplate, animated: true) { [weak self] success, error in
            if let error = error {
                os_log(.error, log: self?.logger ?? OSLog.default, "❌ Failed to show error template: %{public}s", error.localizedDescription)
            } else if success {
                os_log(.info, log: self?.logger ?? OSLog.default, "✅ Connection error state displayed")
            }
        }
    }

    private func retryConnection() {
        os_log(.info, log: logger, "🔄 User requested connection retry from CarPlay")

        // Already connected — skip reconnect, just refresh the CarPlay data
        if let coordinator = AudioManager.shared.slimClient, coordinator.isConnected {
            os_log(.info, log: logger, "✅ Already connected - refreshing CarPlay data only")
            showHomeAndRefreshData()
            return
        }

        // The previous load is over: a reply still on its way must not replace
        // the Connecting screen, and only this Retry's timer may act on it.
        // If the timer gives up, the Retry stays pending and the connection
        // observer loads Home whenever the connection does come.
        homeLoader.invalidate()
        let attempt = homeConnection.retryBegan()

        // Show loading state while reconnecting
        let loadingItem = CPListItem(
            text: String(localized: "Connecting..."),
            detailText: String(localized: "Attempting to connect to LMS server"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )
        let loadingTemplate = CPListTemplate(
            title: "LyrPlay",
            sections: [CPListSection(items: [loadingItem])]
        )
        interfaceController?.setRootTemplate(loadingTemplate, animated: true)

        if AudioManager.shared.slimClient == nil {
            os_log(.info, log: logger, "🔧 Reinitializing coordinator for retry...")
            initializeCoordinator()
        } else {
            os_log(.info, log: logger, "🔧 Coordinator exists but disconnected - reconnecting...")
            AudioManager.shared.slimClient?.connect()
        }

        // Socket connect timeout is 15s — give it 5s before giving up
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            // Superseded by a newer Retry, a load the connection already
            // started, or a CarPlay disconnect.
            guard let self = self, self.homeConnection.timerMayAct(attempt) else { return }

            if let coordinator = AudioManager.shared.slimClient, coordinator.isConnected {
                os_log(.info, log: self.logger, "✅ Retry successful - connection established")
                self.showHomeAndRefreshData()
            } else {
                os_log(.error, log: self.logger, "❌ Retry failed - still not connected after 5s")
                self.showConnectionError()
            }
        }
    }

    private func showHomeAndRefreshData() {
        // Reset state to allow reload, then fetch fresh data
        hasLoadedData = false
        loadCarPlayData()
    }

    // MARK: - CPNowPlayingTemplateObserver

    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        os_log(.info, log: logger, "🎵 Up Next button tapped on Now Playing screen")
        showUpNextQueue()
    }

    func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        os_log(.info, log: logger, "🎤 Artist tapped on Now Playing screen")
        showCurrentTrackArtist()
    }

    /// Opens the current song's artist. Asks the server at tap time, so the
    /// artist is the one playing now even if the track just changed.
    private func showCurrentTrackArtist() {
        guard let coordinator = AudioManager.shared.slimClient else { return }
        // The screen the tap came from; a reply after the user left it is dropped.
        let tappedFrom = interfaceController?.topTemplate
        let server = SettingsManager.shared.serverToken
        let playerID = SettingsManager.shared.playerMACAddress

        // tag "a" = artist name, "s" = artist_id (absent for radio and other streams).
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:as"]]
        ]

        coordinator.sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                // An empty response is a failed request: leave the line as it is.
                guard let result = response["result"] as? [String: Any] else {
                    os_log(.error, log: self.logger, "❌ No status for the artist tap")
                    return
                }
                let current = (result["playlist_loop"] as? [[String: Any]])?.first
                guard let current = current, let artistID = Self.primaryArtistID(current["artist_id"]) else {
                    os_log(.error, log: self.logger, "❌ Current track has no library artist")
                    CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = false
                    return
                }
                let name = (current["artist"] as? String) ?? String(localized: "Artist", comment: "Title of a list of albums when the artist has no name")
                let artist = Artist(id: artistID, name: name, albumCount: nil)

                guard let interfaceController = self.interfaceController else { return }
                let top = interfaceController.topTemplate
                guard top === tappedFrom else {
                    os_log(.default, log: self.logger, "↩️ Artist tap: screen changed before the reply; not opening %{public}s", name)
                    return
                }
                let depth = interfaceController.templates.count + self.pushesInFlight
                // .default, not .info: the in-app log export keeps only these.
                os_log(.default, log: self.logger, "🎤 Artist tap: %{public}s, stack %d, top %{public}s",
                       name, depth, top.map { String(describing: type(of: $0)) } ?? "none")

                // Pushed on top of whatever is showing (Now Playing, normally), like
                // Apple Music, so Back returns to it. Deeper than home + Now Playing,
                // rebuild as home, Now Playing, artist (like Up Next), so the artist
                // and an album opened from it stay below the cap (at most 4).
                guard depth >= CarPlaySceneDelegate.maxTemplateDepth - 2 else {
                    self.showArtistAlbums(artist: artist, server: server, from: top)
                    return
                }
                let nowPlaying = CPNowPlayingTemplate.shared
                interfaceController.popToRootTemplate(animated: false) { [weak self] _, _ in
                    guard let self = self else { return }
                    self.pushTemplateSafely(nowPlaying, animated: false) { [weak self] success, error in
                        guard let self = self else { return }
                        if !success {
                            os_log(.error, log: self.logger, "❌ Artist tap: Now Playing push failed: %{public}s",
                                   error?.localizedDescription ?? "refused")
                        }
                        // Above whatever is really on top, so the list is never dropped here.
                        self.showArtistAlbums(artist: artist, server: server, from: self.interfaceController?.topTemplate)
                    }
                }
            }
        }
    }

    /// The first id of an `artist_id` value. LMS sends a number, a string, or
    /// "id1,id2" when a track has several artists. Nil when there's none.
    static func primaryArtistID(_ raw: Any?) -> String? {
        guard let raw = raw else { return nil }
        let text = "\(raw)"
        guard let first = text.split(separator: ",").first?.trimmingCharacters(in: .whitespaces),
              !first.isEmpty, first != "0" else { return nil }
        return first
    }

    // MARK: - Material-Style Home Page

    /// Builds an immediate template with just the Resume item - no network calls
    /// This allows CarPlay UI to appear instantly on connection
    private func buildImmediateHomeTemplate() -> CPListTemplate {
        // Resume Playback item - always available immediately
        let resumeItem = CPListItem(
            text: String(localized: "▶︎ Resume Playback"),
            detailText: String(localized: "Start or resume from saved position"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )
        resumeItem.handler = { [weak self] item, completion in
            self?.handleResumePlayback()
            self?.pushNowPlayingTemplate()
            completion()
        }

        // Loading indicator item
        let loadingItem = CPListItem(
            text: String(localized: "Loading..."),
            detailText: String(localized: "Fetching music library"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )

        let section = CPListSection(items: [resumeItem, loadingItem])
        return CPListTemplate(title: "LyrPlay", sections: [section])
    }

    /// Home data loading (bd 92bz.9): rows are shown as soon as the three
    /// metadata replies are in, thumbnails are set on the rows as they arrive.
    /// Main thread only. `CarPlayHomeLoader` decides what each reply may do;
    /// a reply for an older load or another server changes nothing.
    private func refreshHomeTemplateData() {
        homeRefreshStartTime = CFAbsoluteTimeGetCurrent()
        let refreshID = homeLoader.start()
        os_log(.info, log: logger, "🔄 Fetching metadata for CarPlay home (load %d)", refreshID)
    }

    private func makeHomeLoader() -> CarPlayHomeLoader {
        let loader = CarPlayHomeLoader(environment: .init(
            // Completions of all three fetches arrive on main.
            fetchAlbums: { [weak self] sort, completion in
                guard let self = self else { return }
                self.fetchAlbumMetadata(sort: sort, completion: completion)
            },
            fetchPlaylists: { [weak self] completion in
                guard let self = self else { return }
                self.fetchPlaylistsResult(completion: completion)
            },
            fetchArtwork: { [weak self] album, completion in
                guard let self = self else { return }
                self.loadSingleArtwork(album: album, settings: SettingsManager.shared, completion: completion)
            },
            currentServer: { SettingsManager.shared.serverToken },
            after: { delay, block in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
            },
            maxImagesPerRow: Int(CPMaximumNumberOfGridImages)
        ))
        loader.onShowRows = { [weak self] content in
            guard let self = self else { return }
            os_log(.info, log: self.logger, "✅ Home rows shown %.3fs after the load started",
                   CFAbsoluteTimeGetCurrent() - self.homeRefreshStartTime)
            self.showHomeContent(content)
            self.updateHomeTemplateWithData()
        }
        loader.onShowError = { [weak self] in
            guard let self = self else { return }
            os_log(.error, log: self.logger, "⚠️ Metadata fetch timed out - showing error")
            self.showConnectionError()
        }
        loader.onThumbnails = { [weak self] parts, content in
            guard let self = self else { return }
            self.showHomeContent(content)
            if parts.contains(.newMusic), let row = self.homeNewMusicRow {
                self.setAlbumRowImages(row, albums: content.newMusic)
            }
            if parts.contains(.randomReleases), let row = self.homeRandomReleasesRow {
                self.setAlbumRowImages(row, albums: content.randomReleases)
            }
            os_log(.info, log: self.logger, "🎨 Home thumbnails updated %.3fs after the load started",
                   CFAbsoluteTimeGetCurrent() - self.homeRefreshStartTime)
        }
        loader.onRefreshFailed = { [weak self] in
            guard let self = self else { return }
            // Home keeps its rows (same server) and the stack is left alone.
            os_log(.error, log: self.logger, "⚠️ Home refresh got no data - keeping the current rows")
            self.homeRefreshItem?.setDetailText(String(localized: "Couldn't refresh. Tap to try again"))
        }
        loader.onServerChanged = { [weak self] in
            guard let self = self, self.interfaceController != nil else { return }
            os_log(.info, log: self.logger, "🔄 Server changed during the CarPlay home load - loading again")
            self.showHomeLoadingRows()
            self.refreshHomeTemplateData()
        }
        return loader
    }

    private func showHomeContent(_ content: CarPlayHomeLoader.Content) {
        cachedNewMusic = content.newMusic
        cachedRandomReleases = content.randomReleases
        cachedPlaylists = content.playlists
        cachedHomeServer = homeLoader.shownServer
    }

    /// Takes the old server's rows off Home at once (in place, the stack is
    /// untouched) while the load for the new server runs.
    private func showHomeLoadingRows() {
        cachedNewMusic = []
        cachedRandomReleases = []
        cachedPlaylists = []
        cachedHomeServer = nil
        homeNewMusicRow = nil
        homeRandomReleasesRow = nil
        homeLoader.rowsRemoved()
        browseTemplate?.updateSections(buildImmediateHomeTemplate().sections)
    }

    /// Build the home screen sections from cached data.
    /// Shared by both setRootTemplate (initial) and updateSections (artwork refresh).
    private func buildHomeTemplateSections() -> [CPListSection] {
        var items: [CPListTemplateItem] = []

        // Item 1: Resume Playback (always first)
        let resumeItem = CPListItem(
            text: String(localized: "▶︎ Resume Playback"),
            detailText: String(localized: "Start or resume from saved position"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )
        resumeItem.handler = { [weak self] item, completion in
            self?.handleResumePlayback()
            self?.pushNowPlayingTemplate()
            completion()
        }
        items.append(resumeItem)

        // Add New Music row if we have albums
        let newMusicRow = buildAlbumImageRow(cachedNewMusic, title: String(localized: "New Music"), isNewMusic: true, server: cachedHomeServer)
        homeNewMusicRow = newMusicRow
        if let newMusicRow = newMusicRow {
            items.append(newMusicRow)
        }

        // Add Random Releases row if we have albums
        let randomRow = buildAlbumImageRow(cachedRandomReleases, title: String(localized: "Random Releases"), isNewMusic: false, server: cachedHomeServer)
        homeRandomReleasesRow = randomRow
        if let randomRow = randomRow {
            items.append(randomRow)
        }

        // Favorites (GH#92, k63) — user's starred list, placed under Random
        // Releases. Drills into playable favorites; folder items (hasitems &&
        // !isAudio) drill recursively into their children (guarded by CarPlay's
        // template-depth cap). Album browse-then-play is out of scope by design.
        let favoritesItem = CPListItem(
            text: String(localized: "Favorites"),
            detailText: String(localized: "Your saved favorites"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        favoritesItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            self?.showFavorites()
            completion()
        }
        items.append(favoritesItem)

        // Add Browse Artists item (alphabetical)
        let browseArtistsItem = CPListItem(
            text: String(localized: "Artists"),
            detailText: String(localized: "Browse artists A–Z"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        browseArtistsItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            self?.showBrowseArtists()
            completion()
        }
        items.append(browseArtistsItem)

        // Add Playlists item (navigates to full playlist list)
        let playlistsItem = CPListItem(
            text: String(localized: "Playlists"),
            detailText: String(localized: "\(cachedPlaylists.count) playlists", locale: Self.plainNumbers),
            image: nil,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        playlistsItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            self?.showPlaylists()
            completion()
        }
        items.append(playlistsItem)

        // Add Random Artists item
        let randomArtistsItem = CPListItem(
            text: String(localized: "Random Artists"),
            detailText: String(localized: "Discover artists from your library"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        randomArtistsItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            self?.showRandomArtists()
            completion()
        }
        items.append(randomArtistsItem)

        // Add Refresh item at bottom
        let refreshItem = CPListItem(
            text: String(localized: "Refresh"),
            detailText: String(localized: "Reload home screen data"),
            image: nil,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        refreshItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            self?.showHomeAndRefreshData()
            completion()
        }
        homeRefreshItem = refreshItem
        items.append(refreshItem)

        return [CPListSection(items: items)]
    }

    /// Initial template load — calls setRootTemplate once.
    /// Used by Phase 1 (metadata ready, placeholder artwork).
    private func updateHomeTemplateWithData() {
        guard let interfaceController = interfaceController else {
            os_log(.error, log: logger, "❌ No interface controller for template update")
            return
        }

        let sections = buildHomeTemplateSections()

        // Update the EXISTING root template's content in place. Calling
        // setRootTemplate here resets the navigation stack and pops whatever the
        // user navigated to — when the async home refresh lands a few seconds
        // after connect, it bounces the user out of Now Playing back to home.
        // updateSections refreshes the home content without touching the stack.
        if let browseTemplate = browseTemplate {
            browseTemplate.updateSections(sections)
            os_log(.info, log: logger, "✅ Home template sections updated in place (stack preserved)")

            // A connection error or retry replaces the root with its own screen.
            // Updating Home in place doesn't show it, so put Home back. The only way
            // past the error screen is its Resume row (Now Playing): if the user is
            // there, rebuild the stack as Home > Now Playing so they stay put.
            if interfaceController.rootTemplate !== browseTemplate {
                let wasPastErrorScreen = interfaceController.templates.count > 1
                let session = sceneSession
                interfaceController.setRootTemplate(browseTemplate, animated: !wasPastErrorScreen) { [weak self] _, error in
                    // Not for a CarPlay session that has ended since.
                    guard let self = self, self.sceneSession == session else { return }
                    if let error = error {
                        os_log(.error, log: self.logger, "❌ Failed to restore home template: %{public}s", error.localizedDescription)
                        return
                    }
                    os_log(.info, log: self.logger, "✅ Home template restored as root after connection error")
                    if wasPastErrorScreen {
                        self.pushTemplateSafely(CPNowPlayingTemplate.shared, animated: false)
                    }
                }
            }
        } else {
            // No existing root (shouldn't happen — connect sets it): set it now.
            let updatedTemplate = CPListTemplate(title: "LyrPlay", sections: sections)
            self.browseTemplate = updatedTemplate
            interfaceController.setRootTemplate(updatedTemplate, animated: true) { [weak self] success, error in
                if let error = error {
                    os_log(.error, log: self?.logger ?? OSLog.default, "❌ Failed to set root template: %{public}s", error.localizedDescription)
                } else if success {
                    os_log(.info, log: self?.logger ?? OSLog.default, "✅ Home template set as root")
                }
            }
        }
    }


    // MARK: - Legacy buildHomeTemplate (kept for reference, no longer used on connect)

    private func buildHomeTemplate(completion: @escaping (CPListTemplate) -> Void) {
        var items: [CPListTemplateItem] = []

        // Item 1: Resume Playback
        let resumeItem = CPListItem(
            text: "▶︎ Resume Playback",
            detailText: "Start or resume from saved position",
            image: nil,
            accessoryImage: nil,
            accessoryType: .none
        )
        resumeItem.handler = { [weak self] item, completion in
            self?.handleResumePlayback()
            self?.pushNowPlayingTemplate()
            completion()
        }
        items.append(resumeItem)

        // Fetch sections sequentially to preserve order
        fetchNewMusicWithArtwork { [weak self] newMusicAlbums in
            guard let self = self else { return }

            // Add New Music row
            if let newMusicRow = self.buildAlbumImageRow(newMusicAlbums, title: "New Music", isNewMusic: true, server: SettingsManager.shared.serverToken) {
                items.append(newMusicRow)
            }

            // Then fetch Random Releases
            self.fetchRandomReleasesWithArtwork { randomAlbums in
                // Add Random Releases row
                if let randomRow = self.buildAlbumImageRow(randomAlbums, title: "Random Releases", isNewMusic: false, server: SettingsManager.shared.serverToken) {
                    items.append(randomRow)
                }

                // Finally add playlists
                self.fetchPlaylists { playlists in
                    // Add playlist items
                    let playlistItems = playlists.prefix(10).map { playlist -> CPListItem in
                        let item = CPListItem(
                            text: playlist.name,
                            detailText: playlist.trackCountDisplay,
                            image: nil,
                            accessoryImage: nil,
                            accessoryType: .disclosureIndicator
                        )
                        item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                            self?.handlePlaylistSelection(playlist: playlist)
                            completion()
                        }
                        return item
                    }

                    // Create two sections
                    var sections: [CPListSection] = []

                    // Section 1: Resume + Album rows (no header)
                    sections.append(CPListSection(items: items))

                    // Section 2: Playlists with header
                    if !playlistItems.isEmpty {
                        let playlistsSection = CPListSection(items: playlistItems, header: "Playlists", sectionIndexTitle: nil)
                        sections.append(playlistsSection)
                    }

                    let template = CPListTemplate(title: "LyrPlay", sections: sections)
                    completion(template)
                }
            }
        }
    }

    /// `server`: the server the albums were fetched from (`serverToken`).
    private func buildAlbumImageRow(_ albums: [Album], title: String, isNewMusic: Bool, server: String?) -> CPListImageRowItem? {
        guard !albums.isEmpty else { return nil }

        // iOS 26 deprecates the image-array initializer and marks updateImages
        // "No longer supported"; rows there are built from elements. Row
        // elements without titles are what the old initializer makes on iOS 26.
        let images = albumGridImages(albums)
        let imageRowItem: CPListImageRowItem
        if #available(iOS 26.0, *) {
            imageRowItem = CPListImageRowItem(text: title,
                                              elements: albumRowElements(images),
                                              allowsMultipleLines: false)
        } else {
            imageRowItem = CPListImageRowItem(text: title, images: images)
        }

        // Set up tap handler for each image
        imageRowItem.listImageRowHandler = CarPlaySceneDelegate.albumRowHandler(
            albums: albums,
            rowServer: server,
            activeServer: { SettingsManager.shared.serverToken },
            play: { [weak self] album in self?.playAlbum(album) }
        )

        // Handler for tapping the title text - show full list
        imageRowItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            if isNewMusic {
                self?.showFullNewMusicList()
            } else {
                self?.showFullRandomReleasesList()
            }
            completion()
        }

        return imageRowItem
    }

    /// The tap handler of a Home album row. The albums' ids belong to the
    /// server they were fetched from: once another server is active a tap
    /// does nothing (it would play whatever has that id there). `completion`
    /// is called exactly once either way.
    static func albumRowHandler(albums: [Album], rowServer: String?,
                                activeServer: @escaping () -> String,
                                play: @escaping (Album) -> Void)
        -> (CPListImageRowItem, Int, @escaping () -> Void) -> Void {
        return { _, index, completion in
            defer { completion() }
            guard albums.indices.contains(index), rowServer == activeServer() else { return }
            play(albums[index])
        }
    }

    /// Replaces the images of an album row already in a template (the row
    /// reloads itself; sections are not rebuilt).
    private func setAlbumRowImages(_ row: CPListImageRowItem, albums: [Album]) {
        let images = albumGridImages(albums)
        if #available(iOS 26.0, *) {
            row.elements = albumRowElements(images)
        } else {
            row.update(images)
        }
    }

    @available(iOS 26.0, *)
    private func albumRowElements(_ images: [UIImage]) -> [CPListImageRowItemRowElement] {
        images.map { CPListImageRowItemRowElement(image: $0, title: nil, subtitle: nil) }
    }

    /// The images of an album row: artwork where loaded, a placeholder otherwise.
    private func albumGridImages(_ albums: [Album]) -> [UIImage] {
        // Create grid images (as many as a CPListImageRowItem shows)
        // Render each image into a new bitmap context to ensure unique UIImage instances
        return albums.prefix(Int(CPMaximumNumberOfGridImages)).map { album -> UIImage in
            if let artwork = album.artwork {
                // Render into a new graphics context to create a fresh UIImage
                let renderer = UIGraphicsImageRenderer(size: artwork.size)
                return renderer.image { context in
                    artwork.draw(at: .zero)
                }
            }
            return createPlaceholderImage()
        }
    }

    private func buildPlaylistImageRow(_ playlists: [Playlist]) -> CPListImageRowItem? {
        guard !playlists.isEmpty else { return nil }

        // Create grid images (up to 6 items)
        let gridImages = playlists.prefix(6).map { playlist -> UIImage in
            return createPlaylistPlaceholderImage()
        }

        let imageRowItem = CPListImageRowItem(text: "Playlists", images: gridImages)

        // Set up tap handler for each image
        imageRowItem.listImageRowHandler = { [weak self] (item: CPListImageRowItem, index: Int, completion: @escaping () -> Void) in
            guard index < playlists.count else {
                completion()
                return
            }
            self?.handlePlaylistSelection(playlist: playlists[index])
            completion()
        }

        // Handler for tapping the title text - show full playlists
        imageRowItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
            self?.showPlaylists()
            completion()
        }

        return imageRowItem
    }

    private func createPlaceholderImage() -> UIImage {
        let size = CGSize(width: 200, height: 200)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            // Gray background
            UIColor.systemGray4.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            // Music note icon
            let iconSize: CGFloat = 100
            let iconRect = CGRect(x: (size.width - iconSize) / 2,
                                 y: (size.height - iconSize) / 2,
                                 width: iconSize,
                                 height: iconSize)
            if let icon = UIImage(systemName: "music.note")?.withTintColor(.systemGray, renderingMode: .alwaysOriginal) {
                icon.draw(in: iconRect)
            }
        }
    }

    private func createPlaylistPlaceholderImage() -> UIImage {
        let size = CGSize(width: 200, height: 200)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            // Teal background
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            // Music list icon
            let iconSize: CGFloat = 100
            let iconRect = CGRect(x: (size.width - iconSize) / 2,
                                 y: (size.height - iconSize) / 2,
                                 width: iconSize,
                                 height: iconSize)
            if let icon = UIImage(systemName: "music.note.list")?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                icon.draw(in: iconRect)
            }
        }
    }

    private func createMusicPlaceholderImage() -> UIImage {
        let size = CGSize(width: 200, height: 200)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            // Blue background for individual tracks
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            // Single music note icon
            let iconSize: CGFloat = 100
            let iconRect = CGRect(x: (size.width - iconSize) / 2,
                                 y: (size.height - iconSize) / 2,
                                 width: iconSize,
                                 height: iconSize)
            if let icon = UIImage(systemName: "music.note")?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                icon.draw(in: iconRect)
            }
        }
    }

    // MARK: - Browse Artists (Alphabetical)

    /// `existing` reloads that index in place (new limits) instead of pushing one.
    private func showBrowseArtists(into existing: CPListTemplate? = nil) {
        os_log(.info, log: logger, "🎤 Fetching artist index for CarPlay browse")

        guard let coordinator = AudioManager.shared.slimClient else { return }

        // Fetch the letter index only (tags:ZZ returns no artist rows, just the index)
        let indexCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["artists", 0, 0, "role_id:ALBUMARTIST", "tags:ZZ"]]
        ]

        let generation = existing.map { beginReload($0) }
        coordinator.sendJSONRPCCommandDirect(indexCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let existing = existing, !self.isCurrentReload(existing, generation) { return }

                guard let result = response["result"] as? [String: Any],
                      let indexList = result["indexList"] as? [[Any]] else {
                    os_log(.error, log: self.logger, "❌ Failed to get artist index")
                    return
                }

                // Parse index into [(letter, count)] pairs
                var letterCounts: [(letter: String, count: Int)] = []
                for entry in indexList {
                    if let letter = entry[0] as? String, let count = entry[1] as? Int {
                        letterCounts.append((letter, count))
                    }
                }

                guard !letterCounts.isEmpty else {
                    os_log(.error, log: self.logger, "❌ Empty artist index")
                    return
                }

                // Build adaptive ranges from actual artist counts.
                // Letters with many artists (e.g. "S" with 150) get their own row.
                // Sparse letters get grouped. Target: index page fits within vehicle's item limit.
                let maxItems = self.listRowLimit
                let totalArtists = letterCounts.reduce(0) { $0 + $1.count }
                // Aim for index page to have at most maxItems entries
                // Each entry should cover roughly totalArtists/maxItems artists
                let targetPerRange = max(15, totalArtists / max(maxItems, 12))
                let maxPerRange = targetPerRange
                var ranges: [(label: String, letters: [String], offset: Int, count: Int)] = []
                var currentLetters: [String] = []
                var currentCount = 0
                var currentOffset = 0
                var runningOffset = 0

                for lc in letterCounts {
                    // If this single letter exceeds the threshold, flush what we have then give it its own row
                    if lc.count >= maxPerRange && !currentLetters.isEmpty {
                        let label = currentLetters.count == 1 ? currentLetters[0] : "\(currentLetters.first!) – \(currentLetters.last!)"
                        ranges.append((label, currentLetters, currentOffset, currentCount))
                        currentLetters = []
                        currentCount = 0
                        currentOffset = runningOffset
                    }

                    currentLetters.append(lc.letter)
                    currentCount += lc.count

                    // If adding this letter pushed us over the threshold, flush
                    if currentCount >= maxPerRange {
                        let label = currentLetters.count == 1 ? currentLetters[0] : "\(currentLetters.first!) – \(currentLetters.last!)"
                        ranges.append((label, currentLetters, currentOffset, currentCount))
                        currentLetters = []
                        currentCount = 0
                        currentOffset = runningOffset + lc.count
                    }

                    runningOffset += lc.count
                }

                // Flush remaining letters
                if !currentLetters.isEmpty {
                    // If only a few left, merge with the last range to avoid a tiny trailing group
                    if currentCount < 10 && !ranges.isEmpty {
                        var last = ranges.removeLast()
                        last.letters.append(contentsOf: currentLetters)
                        last.count += currentCount
                        let label = "\(last.letters.first!) – \(currentLetters.last!)"
                        ranges.append((label, last.letters, last.offset, last.count))
                    } else {
                        let label = currentLetters.count == 1 ? currentLetters[0] : "\(currentLetters.first!) – \(currentLetters.last!)"
                        ranges.append((label, currentLetters, currentOffset, currentCount))
                    }
                }

                // The index page must fit the car's list limit, or CarPlay drops the
                // last rows (and their letters). Merge the smallest adjacent pair until it fits.
                while ranges.count > maxItems && ranges.count > 1 {
                    var best = 0
                    for i in 0..<(ranges.count - 1)
                    where ranges[i].count + ranges[i + 1].count < ranges[best].count + ranges[best + 1].count {
                        best = i
                    }
                    let a = ranges[best], b = ranges.remove(at: best + 1)
                    let letters = a.letters + b.letters
                    ranges[best] = ("\(letters.first!) – \(letters.last!)", letters, a.offset, a.count + b.count)
                }

                os_log(.info, log: self.logger, "🎤 Artist index: %d artists in %d ranges (maxItems %d)",
                       totalArtists, ranges.count, maxItems)

                var rangeItems: [CPListItem] = []

                for range in ranges {
                    guard range.count > 0 else { continue }

                    let item = CPListItem(
                        text: range.label,
                        detailText: String(localized: "\(range.count) artists", locale: Self.plainNumbers),
                        image: nil,
                        accessoryImage: nil,
                        accessoryType: .disclosureIndicator
                    )

                    let offset = range.offset
                    let count = range.count
                    let title = range.label
                    item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                        self?.fetchArtistsForRange(offset: offset, count: count, title: title)
                        completion()
                    }

                    rangeItems.append(item)
                }

                let sections = [CPListSection(items: rangeItems)]
                if let existing = existing {
                    self.finishReload(existing, sections: sections, limit: maxItems)
                } else {
                    let browseTemplate = CPListTemplate(title: String(localized: "Artists"), sections: sections)
                    self.showTemplate(browseTemplate)
                    self.registerRefresh(browseTemplate, limit: maxItems, usesIcons: false) { [weak self] template in
                        self?.showBrowseArtists(into: template)
                    }
                }
                os_log(.info, log: self.logger, "✅ Displayed artist index with %d ranges", rangeItems.count)
            }
        }
    }

    /// `replacing` swaps that page for the next one. "More" pages must not
    /// stack: CarPlay allows 5 templates, so stacked pages ran out after two
    /// "More" taps and the rest of a large range was unreachable (GH #113).
    /// `existing` reloads that page in place (new limits).
    private func fetchArtistsForRange(offset: Int, count: Int, title: String,
                                      replacing: CPTemplate? = nil, into existing: CPListTemplate? = nil) {
        guard let coordinator = AudioManager.shared.slimClient else { return }

        // All of it if it fits, else leave the last row for "More"
        let maxItems = listRowLimit
        let pageSize = count <= maxItems ? count : maxItems - 1

        os_log(.info, log: logger, "🎤 Fetching artists for %{public}s (offset: %d, count: %d, pageSize: %d, maxItems: %d)",
               title, offset, count, pageSize, maxItems)

        let fetchCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["artists", offset, pageSize, "role_id:ALBUMARTIST"]]
        ]

        let server = SettingsManager.shared.serverToken
        let generation = existing.map { beginReload($0) }
        coordinator.sendJSONRPCCommandDirect(fetchCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let existing = existing, !self.isCurrentReload(existing, generation) { return }

                guard let result = response["result"] as? [String: Any],
                      let artistsLoop = result["artists_loop"] as? [[String: Any]] else {
                    os_log(.error, log: self.logger, "❌ Failed to fetch artists for range %{public}s", title)
                    return
                }

                let artists = artistsLoop.compactMap { artistData -> Artist? in
                    guard let id = artistData["id"] as? String ?? (artistData["id"] as? Int).map(String.init),
                          let name = artistData["artist"] as? String else {
                        return nil
                    }
                    return Artist(id: id, name: name, albumCount: nil)
                }

                var artistItems: [CPListItem] = []

                for artist in artists {
                    let item = CPListItem(
                        text: artist.name,
                        detailText: nil,
                        image: nil,
                        accessoryImage: nil,
                        accessoryType: .disclosureIndicator
                    )

                    item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                        self?.showArtistAlbums(artist: artist, server: server)
                        completion()
                    }

                    artistItems.append(item)
                }

                // Add "More..." if there are remaining artists beyond this page
                let remaining = count - pageSize
                if remaining > 0 {
                    let moreItem = CPListItem(
                        text: String(localized: "More (\(String(remaining)) remaining)"),
                        detailText: nil,
                        image: nil,
                        accessoryImage: nil,
                        accessoryType: .disclosureIndicator
                    )
                    let nextOffset = offset + pageSize
                    moreItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                        self?.fetchArtistsForRange(offset: nextOffset, count: remaining, title: title,
                                                   replacing: self?.interfaceController?.topTemplate)
                        completion()
                    }
                    artistItems.append(moreItem)
                }

                let sections = [CPListSection(items: artistItems)]
                if let existing = existing {
                    self.finishReload(existing, sections: sections, limit: maxItems)
                } else {
                    let artistsTemplate = CPListTemplate(title: title, sections: sections)
                    self.showTemplate(artistsTemplate, replacing: replacing)
                    self.registerRefresh(artistsTemplate, limit: maxItems, usesIcons: false) { [weak self] template in
                        self?.fetchArtistsForRange(offset: offset, count: count, title: title, into: template)
                    }
                }
                os_log(.info, log: self.logger, "✅ Displayed %d artists for %{public}s (%d remaining)",
                       artists.count, title, max(0, count - pageSize))
            }
        }
    }

    // MARK: - Random Artists

    /// Random albums, one page sized to the car's row limit (the home row's
    /// "Random Releases" heading opens this). No More
    /// row: a second random page would repeat albums. Each visit reshuffles.
    private func showRandomAlbums() {
        os_log(.info, log: logger, "💿 Fetching random albums for CarPlay")
        showPagedList(title: String(localized: "Random Releases"), emptyText: String(localized: "No albums")) { [weak self] _, limit, done in
            self?.fetchAlbumsPage(sort: "random", offset: 0, limit: limit) { albums, _ in
                guard let self = self else { return }
                let items = self.albumListItems(albums) { $0.artist }
                done(items, items.count)
            }
        }
    }

    /// Newest albums first, paged with More (GH #147).
    private func showFullNewMusicList() {
        os_log(.info, log: logger, "🆕 Fetching new music for CarPlay")
        showPagedList(title: String(localized: "New Music"), emptyText: String(localized: "No albums")) { [weak self] offset, limit, done in
            self?.fetchAlbumsPage(sort: "new", offset: offset, limit: limit) { albums, total in
                guard let self = self else { return }
                done(self.albumListItems(albums) { $0.artist }, total)
            }
        }
    }

    private func showFullRandomReleasesList() {
        showRandomAlbums()
    }

    /// Album rows that open the album when tapped.
    private func albumListItems(_ albums: [Album], detailText: (Album) -> String?) -> [CPListItem] {
        let placeholder = createPlaceholderImage()
        let server = SettingsManager.shared.serverToken
        return albums.map { album -> CPListItem in
            let item = CPListItem(
                text: album.name,
                detailText: detailText(album),
                image: placeholder,
                accessoryImage: nil,
                accessoryType: .disclosureIndicator
            )
            // Use artwork_track_id for artwork URL (NOT album id!)
            let cover = rowCover(coverID: album.artworkTrackId, ignoresCap: true)
            item.userInfo = cover
            item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                // The track list shows the album's cover until its rows have their own.
                self?.playAlbum(Album(id: album.id, name: album.name, artist: album.artist,
                                      artworkTrackId: album.artworkTrackId, artwork: cover?.image, year: album.year), server: server)
                completion()
            }
            return item
        }
    }

    /// One page of `albums` in LMS order `sort` (new, random, …) plus LMS's total.
    private func fetchAlbumsPage(sort: String, offset: Int, limit: Int,
                                 completion: @escaping ([Album], Int) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion([], 0)
            return
        }

        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["albums", offset, limit, "sort:\(sort)", "tags:ajlqy"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let result = response["result"] as? [String: Any],
                      let albumsLoop = result["albums_loop"] as? [[String: Any]] else {
                    os_log(.error, log: self?.logger ?? OSLog.default, "❌ Failed to parse albums (sort:%{public}s)", sort)
                    completion([], 0)
                    return
                }

                let albums = albumsLoop.compactMap { albumData -> Album? in
                    guard let id = albumData["id"] as? String ?? (albumData["id"] as? Int).map(String.init),
                          let name = albumData["album"] as? String else {
                        return nil
                    }
                    let artist = albumData["artist"] as? String ?? String(localized: "Unknown Artist")
                    let artworkTrackId = albumData["artwork_track_id"] as? String
                    return Album(id: id, name: name, artist: artist, artworkTrackId: artworkTrackId, artwork: nil)
                }

                let total = Self.intValue(result["count"]) ?? albums.count
                os_log(.info, log: self?.logger ?? OSLog.default, "✅ Fetched %d of %d albums (sort:%{public}s, from %d)",
                       albums.count, total, sort, offset)
                completion(albums, total)
            }
        }
    }

    private func showRandomArtists() {
        os_log(.info, log: logger, "🎤 Fetching random artists for CarPlay")

        let server = SettingsManager.shared.serverToken
        fetchRandomArtists { [weak self] artists in
            guard let self = self else { return }

            if artists.isEmpty {
                os_log(.error, log: self.logger, "❌ No artists returned from LMS")
                return
            }

            var artistItems: [CPListItem] = []

            for artist in artists {
                let detailText = artist.albumCount.map { "\($0) album\($0 == 1 ? "" : "s")" }
                let item = CPListItem(
                    text: artist.name,
                    detailText: detailText,
                    image: nil,
                    accessoryImage: nil,
                    accessoryType: .disclosureIndicator
                )

                item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                    self?.showArtistAlbums(artist: artist, server: server)
                    completion()
                }

                artistItems.append(item)
            }

            let artistsTemplate = CPListTemplate(
                title: String(localized: "Random Artists"),
                sections: [CPListSection(items: artistItems)]
            )

            self.pushTemplateSafely(artistsTemplate, animated: true)
            os_log(.info, log: self.logger, "✅ Displayed %d random artists", artistItems.count)
        }
    }

    /// `from`: the screen it's opened from; the list shows only if that is still on top.
    /// `server`: the server the artist came from (`serverToken`).
    func showArtistAlbums(artist: Artist, server: String, replacing: CPTemplate? = nil, from: CPTemplate? = nil) {
        let from = replacing == nil ? (from ?? interfaceController?.topTemplate) : nil
        os_log(.info, log: logger, "🎤 Fetching albums for artist: %{public}s", artist.name)

        // The Hits rows sit above the albums, so know whether to show them first.
        checkHitsPluginAvailable { [weak self] hitsAvailable in
            guard let self = self else { return }
            // Built on each load, so a reload after a style change recolors the icons.
            let leading: () -> [CPListSection] = { [weak self] in
                guard let self = self, hitsAvailable else { return [] }
                return [CPListSection(items: self.hitsItems(for: artist, server: server))]
            }

            self.showPagedList(title: artist.name, server: server, leadingSections: leading, usesIcons: hitsAvailable,
                               emptyText: String(localized: "No albums"), replacing: replacing, from: from) { [weak self] offset, limit, done in
                guard let self = self else { return }
                self.fetchArtistAlbums(artistId: artist.id, offset: offset, limit: limit) { [weak self] albums, total in
                    guard let self = self else { return }
                    done(self.albumListItems(albums) { _ in nil }, total)
                }
            }
        }
    }

    // MARK: - Paged lists

    /// Shows a long list one page at a time. CarPlay drops rows past
    /// listRowLimit, so a list that doesn't fit ends with a
    /// "More (N remaining)" row. More replaces the page rather than stacking it:
    /// stacked pages hit CarPlay's 5-template cap after two taps (GH #113).
    ///
    /// `leadingSections` (Hits, Go to Artist) appear on the first page only;
    /// `usesIcons` says they hold icons that follow the car's style.
    /// `fetchPage(offset, limit, completion)` returns up to `limit` rows starting
    /// at `offset`, plus the list's total length; nil rows means it failed: a
    /// reload keeps the page, else a row to try again is shown. `replacing` is
    /// the page a More tap swaps out; `existing` reloads that page in place (new
    /// limits or style). `server`: the server the list belongs to, taken when it
    /// is opened; nothing another one answers is shown. `answered` runs when the
    /// page's reply is in.
    private func showPagedList(title: String,
                               server: String = SettingsManager.shared.serverToken,
                               leadingSections: @escaping () -> [CPListSection] = { [] },
                               usesIcons: Bool = false,
                               emptyText: String = String(localized: "Nothing here"),
                               offset: Int = 0,
                               replacing: CPTemplate? = nil,
                               from: CPTemplate? = nil,
                               into existing: CPListTemplate? = nil,
                               answered: @escaping () -> Void = {},
                               fetchPage: @escaping (_ offset: Int, _ limit: Int,
                                                     _ completion: @escaping ([CPListItem]?, Int) -> Void) -> Void) {
        // Asked before the request and again with its answer: the server may
        // change, and change back, in between. A reload the user didn't ask for
        // keeps the page; a tap on it tells them.
        func mayShow(from: CPTemplate?) -> Bool {
            existing == nil ? isStillOn(server, title: title, replacing: replacing, from: from)
                            : server == SettingsManager.shared.serverToken
        }
        let limit = listRowLimit
        let leadingRows = offset == 0 ? leadingSections().reduce(0) { $0 + $1.items.count } : 0
        // The screen this list is opened from: the caller's (taken at tap time)
        // or the one on top now. A reply that lands after the user left it is
        // dropped. More pages and reloads have their own screen to replace.
        let origin = (existing == nil && replacing == nil) ? (from ?? interfaceController?.topTemplate) : nil
        let room = max(2, limit - leadingRows)
        guard mayShow(from: origin) else {
            answered()
            return
        }
        let generation = existing.map { beginReload($0) }

        fetchPage(offset, room) { [weak self] rows, total in
            answered()
            guard let self = self else { return }
            if let existing = existing, !self.isCurrentReload(existing, generation) { return }
            guard mayShow(from: origin) else { return }
            guard let rows = rows else {
                os_log(.error, log: self.logger, "❌ No page for %{public}s (offset %d)", title, offset)
                guard existing == nil else { return }
                self.showLoadFailure(title: title, replacing: replacing, from: origin) { [weak self] failed, answered in
                    self?.showPagedList(title: title, server: server, leadingSections: leadingSections, usesIcons: usesIcons,
                                        emptyText: emptyText, offset: offset, replacing: failed,
                                        answered: answered, fetchPage: fetchPage)
                }
                return
            }
            // Some fetchers report a failed request as an empty page. A page that
            // had rows doesn't empty out between reloads, so keep what's shown.
            if existing != nil && rows.isEmpty {
                os_log(.error, log: self.logger, "❌ Reload of %{public}s came back empty; keeping the page", title)
                return
            }

            // If more follow, the last slot goes to the More row.
            var shown = rows
            if total > offset + shown.count && shown.count >= room {
                shown = Array(shown.prefix(room - 1))
            }
            let nextOffset = offset + shown.count
            let remaining = total - nextOffset

            var items: [CPListItem] = shown
            if remaining > 0 && !shown.isEmpty {
                let moreItem = CPListItem(
                    text: String(localized: "More (\(String(remaining)) remaining)"),
                    detailText: nil,
                    image: nil,
                    accessoryImage: nil,
                    accessoryType: .disclosureIndicator
                )
                moreItem.handler = { [weak self] (_: CPSelectableListItem, completion: @escaping () -> Void) in
                    self?.showPagedList(title: title, server: server, leadingSections: leadingSections, usesIcons: usesIcons,
                                        emptyText: emptyText, offset: nextOffset,
                                        replacing: self?.interfaceController?.topTemplate, fetchPage: fetchPage)
                    completion()
                }
                items.append(moreItem)
            }
            // Built after the fetch: whether to show them can depend on the answer.
            let leading = offset == 0 ? leadingSections() : []
            if items.isEmpty && leading.isEmpty {
                items = [CPListItem(text: emptyText, detailText: nil, image: nil,
                                    accessoryImage: nil, accessoryType: .none)]
            }

            var sections = leading
            if !items.isEmpty {
                sections.append(CPListSection(items: items))
            }
            if let existing = existing {
                self.finishReload(existing, sections: sections, limit: limit)
            } else {
                let template = CPListTemplate(title: title, sections: sections)
                if let origin = origin, self.interfaceController?.topTemplate !== origin {
                    os_log(.default, log: self.logger, "↩️ %{public}s: screen it was opened from is gone; not showing it", title)
                    return
                }
                self.showTemplate(template, replacing: replacing, from: origin)
                self.registerRefresh(template, limit: limit, usesIcons: usesIcons && offset == 0) { [weak self] template in
                    self?.showPagedList(title: title, server: server, leadingSections: leadingSections, usesIcons: usesIcons,
                                        emptyText: emptyText, offset: offset, into: template, fetchPage: fetchPage)
                }
            }
            os_log(.info, log: self.logger, "✅ %{public}s: showing %d–%d of %d",
                   title, offset + (shown.isEmpty ? 0 : 1), nextOffset, total)
        }
    }

    /// Shown instead of a list that couldn't load. `retry` gets this page, to
    /// replace it, and what to call once answered: the row stays busy until then.
    private func showLoadFailure(title: String, replacing: CPTemplate?, from: CPTemplate?,
                                 retry: @escaping (_ failed: CPTemplate?, _ answered: @escaping () -> Void) -> Void) {
        let item = CPListItem(text: String(localized: "Couldn't load"), detailText: String(localized: "Tap to try again"), image: nil,
                              accessoryImage: nil, accessoryType: .none)
        let template = CPListTemplate(title: title, sections: [CPListSection(items: [item])])
        item.handler = { [weak template] (_: CPSelectableListItem, completion: @escaping () -> Void) in
            retry(template, completion)
        }
        showNotice(template, replacing: replacing, from: from)
    }

    /// Whether `server` (a `serverToken`) is still the active one. If not, a page
    /// saying so is shown: ids of one server name something else on another, and
    /// LMS clears the queue before it looks one up.
    private func isStillOn(_ server: String, title: String, replacing: CPTemplate?, from: CPTemplate? = nil) -> Bool {
        if server == SettingsManager.shared.serverToken { return true }
        os_log(.error, log: logger, "↩️ Server changed since %{public}s was opened", title)
        let item = CPListItem(text: String(localized: "The server changed"), detailText: nil, image: nil,
                              accessoryImage: nil, accessoryType: .none)
        showNotice(CPListTemplate(title: title, sections: [CPListSection(items: [item])]), replacing: replacing, from: from)
        return false
    }

    private func showNotice(_ template: CPListTemplate, replacing: CPTemplate?, from: CPTemplate?) {
        // The user left the screen it was opened from.
        if let from = from, interfaceController?.topTemplate !== from { return }
        showTemplate(template, replacing: replacing, from: from)
    }

    /// Rows one list may hold right now: the car's limit, capped at maxListRows,
    /// and at limitedListRows while the car limits lists.
    private var listRowLimit: Int {
        var limit = min(CPListTemplate.maximumItemCount, Self.maxListRows)
        if listsLimited {
            limit = min(limit, Self.limitedListRows)
        }
        return max(limit, 2)
    }

    /// Color for SF Symbol row icons: CarPlay shows them as drawn, so black
    /// vanishes on a dark screen and white on a light one.
    private var listIconColor: UIColor {
        contentStyle.contains(.light) ? .black : .white
    }

    private func listIcon(_ systemName: String) -> UIImage? {
        UIImage(systemName: systemName)?.withTintColor(listIconColor, renderingMode: .alwaysOriginal)
    }

    // MARK: - List reloads (limits and style)

    private func registerRefresh(_ template: CPListTemplate, limit: Int, usesIcons: Bool,
                                 reload: @escaping (CPListTemplate) -> Void) {
        refreshableLists.removeAll { $0.template == nil }
        let entry = RefreshableList(template: template, builtLimit: limit, builtStyle: contentStyle,
                                    usesIcons: usesIcons, reload: reload)
        refreshableLists.append(entry)
        // The limits may have shrunk while this page loaded.
        if limit > listRowLimit {
            reload(template)
        }
    }

    private func refreshEntry(_ template: CPListTemplate) -> RefreshableList? {
        refreshableLists.first { $0.template === template }
    }

    /// Start a reload of `template`; returns its generation.
    private func beginReload(_ template: CPListTemplate) -> Int {
        guard let entry = refreshEntry(template) else { return 0 }
        entry.generation += 1
        return entry.generation
    }

    /// False when a newer reload of `template` started, or the list is gone.
    private func isCurrentReload(_ template: CPListTemplate, _ generation: Int?) -> Bool {
        guard let entry = refreshEntry(template) else { return false }
        return entry.generation == generation
    }

    private func finishReload(_ template: CPListTemplate, sections: [CPListSection], limit: Int) {
        // The old rows are gone: drop their covers, load the new rows' if shown
        // (otherwise when the list is back on screen).
        rowCovers.stop(template)
        template.updateSections(sections)
        if interfaceController?.topTemplate === template {
            rowCovers.load(template)
        }
        guard let entry = refreshEntry(template) else { return }
        entry.builtLimit = limit
        entry.builtStyle = contentStyle
        os_log(.info, log: logger, "🔄 Reloaded a list in place (row limit %d)", limit)
        // The limits may have shrunk again while this reload ran.
        if limit > listRowLimit {
            entry.reload(template)
        }
    }

    /// Reload, in place, every list still in the stack whose page no longer
    /// fits the row limit, or whose icons are the wrong color for the style.
    /// A limit that grows leaves pages as they are: More still reaches every row.
    private func reloadListsForNewLimits() {
        refreshableLists.removeAll { $0.template == nil }
        let limit = listRowLimit
        for entry in refreshableLists {
            guard let template = entry.template else { continue }
            let tooLong = entry.builtLimit > limit
            let wrongStyle = entry.usesIcons && entry.builtStyle != contentStyle
            if tooLong || wrongStyle {
                entry.reload(template)
            }
        }
    }

    /// Push `template`. With `replacing`, swap that page for it instead (More,
    /// Go to Artist), but only if it is still on top: if the user has moved on
    /// (to Now Playing, say), the stale result is dropped rather than popping
    /// whatever is there now.
    private func showTemplate(_ template: CPTemplate, replacing: CPTemplate? = nil, from: CPTemplate? = nil) {
        guard let replacing = replacing else {
            pushTemplateSafely(template, animated: true, from: from)
            return
        }
        guard let interfaceController = interfaceController,
              interfaceController.topTemplate === replacing,
              interfaceController.templates.count > 1 else {
            os_log(.info, log: logger, "↩️ Page no longer on top; dropping its replacement")
            return
        }
        // Counted as in flight, so no other push replaces a screen meanwhile.
        pushesInFlight += 1
        interfaceController.popTemplate(animated: false) { [weak self] _, _ in
            guard let self = self else { return }
            self.pushesInFlight = max(0, self.pushesInFlight - 1)
            self.pushTemplateSafely(template, animated: true)
        }
    }

    // MARK: - HitsPlaylist plugin

    /// True when the server has the HitsPlaylist plugin (its `hitsplaylist playhits`
    /// command is registered). Without it the Hits rows are not shown.
    private func checkHitsPluginAvailable(completion: @escaping (Bool) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion(false)
            return
        }

        let canCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["can", "hitsplaylist", "playhits", "?"]]
        ]

        coordinator.sendJSONRPCCommandDirect(canCommand) { response in
            let result = response["result"] as? [String: Any]
            let can = Self.intValue(result?["_can"]) ?? 0
            DispatchQueue.main.async {
                completion(can == 1)
            }
        }
    }

    private func hitsItems(for artist: Artist, server: String) -> [CPListItem] {
        let hitsItem = CPListItem(
            text: String(localized: "Play Hits", comment: "Hits: an artist's most popular songs"),
            detailText: String(localized: "This artist's top tracks in your library"),
            image: listIcon("flame"),
            accessoryImage: nil,
            accessoryType: .none
        )
        hitsItem.handler = { [weak self] item, completion in
            self?.playHits(artist: artist, server: server, item: item as? CPListItem, completion: completion)
        }

        let similarItem = CPListItem(
            text: String(localized: "Play Hits + Similar", comment: "Similar: similar artists"),
            detailText: String(localized: "Top tracks from this artist and similar artists"),
            image: listIcon("person.2.wave.2"),
            accessoryImage: nil,
            accessoryType: .none
        )
        similarItem.handler = { [weak self] item, completion in
            self?.playHitsWithSimilar(artist: artist, server: server, item: item as? CPListItem, completion: completion)
        }

        return [hitsItem, similarItem]
    }

    /// The plugin asks Last.fm before it answers, so these requests can take
    /// several seconds. The row's completion is held until then, which keeps
    /// CarPlay's spinner on the row.
    private static let hitsRequestTimeout: TimeInterval = 45

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private func playHits(artist: Artist, server: String, item: CPListItem?, completion: @escaping () -> Void) {
        guard isStillOn(server, title: artist.name, replacing: interfaceController?.topTemplate) else {
            completion()
            return
        }
        guard let coordinator = AudioManager.shared.slimClient else {
            completion()
            return
        }
        os_log(.info, log: logger, "🔥 Play Hits for %{public}s", artist.name)

        let command: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [SettingsManager.shared.playerMACAddress, ["hitsplaylist", "playhits", "artist_id:\(artist.id)"]]
        ]

        coordinator.sendJSONRPCCommandDirect(command, timeout: Self.hitsRequestTimeout) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                completion()

                guard let result = response["result"] as? [String: Any] else {
                    os_log(.error, log: self.logger, "❌ Play Hits failed for %{public}s (no response)", artist.name)
                    item?.setDetailText(String(localized: "Couldn't build hits. Try again."))
                    return
                }
                let count = Self.intValue(result["count"]) ?? 0
                guard count > 0 else {
                    os_log(.info, log: self.logger, "🔥 No hits in library for %{public}s", artist.name)
                    item?.setDetailText(String(localized: "No hits found in your library"))
                    return
                }

                os_log(.info, log: self.logger, "✅ Playing %d hits for %{public}s", count, artist.name)
                self.pushNowPlayingTemplate()
            }
        }
    }

    /// Hits + similar has no one-shot command in the plugin; it lives in the
    /// plugin's artist menu (Hits > Expand with similar artists > Play all), the
    /// same rows Material shows. Walk that menu by label. Item ids are positional
    /// and depend on which other plugins add artist menu rows, so never hardcode them.
    private func playHitsWithSimilar(artist: Artist, server: String, item: CPListItem?, completion: @escaping () -> Void) {
        let artistScreen = interfaceController?.topTemplate
        os_log(.info, log: logger, "🔥 Play Hits + Similar for %{public}s", artist.name)

        let steps: [(String) -> Bool] = [
            { $0 == "Hits" },
            { $0 == "Expand with similar artists" },
            { $0.hasPrefix("Play all") }
        ]

        func fail(_ reason: String, detail: String) {
            os_log(.error, log: logger, "❌ Play Hits + Similar failed for %{public}s: %{public}s", artist.name, reason)
            item?.setDetailText(detail)
            completion()
        }

        func walk(step: Int, itemID: String?) {
            guard isStillOn(server, title: artist.name, replacing: artistScreen) else {
                completion()
                return
            }
            artistInfoItems(artistID: artist.id, itemID: itemID) { [weak self] items in
                guard let self = self else { return }
                guard let items = items else {
                    fail("no response at step \(step)", detail: String(localized: "Couldn't build hits. Try again."))
                    return
                }

                if step == steps.count {
                    // Opening "Play all" is what starts playback.
                    completion()
                    os_log(.info, log: self.logger, "✅ Playing hits + similar for %{public}s", artist.name)
                    self.pushNowPlayingTemplate()
                    return
                }

                guard let row = items.first(where: { steps[step](($0["text"] as? String) ?? "") }),
                      let nextID = Self.goItemID(row) else {
                    if step == steps.count - 1 {
                        fail("no Play all row", detail: String(localized: "No hits found in your library"))
                    } else {
                        fail("menu row \(step) not found", detail: String(localized: "Couldn't find Hits on the server"))
                    }
                    return
                }
                walk(step: step + 1, itemID: nextID)
            }
        }

        walk(step: 0, itemID: nil)
    }

    /// One level of the server's artist info menu (`artistinfo items`), run for
    /// LyrPlay's player. nil means the request failed.
    private func artistInfoItems(artistID: String, itemID: String?,
                                 completion: @escaping ([[String: Any]]?) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion(nil)
            return
        }

        var params: [Any] = ["artistinfo", "items", 0, 100, "artist_id:\(artistID)", "menu:1"]
        if let itemID = itemID {
            params.append("item_id:\(itemID)")
        }
        let command: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [SettingsManager.shared.playerMACAddress, params]
        ]

        coordinator.sendJSONRPCCommandDirect(command, timeout: Self.hitsRequestTimeout) { response in
            let result = response["result"] as? [String: Any]
            let items = result.map { ($0["item_loop"] as? [[String: Any]]) ?? [] }
            DispatchQueue.main.async {
                completion(items)
            }
        }
    }

    /// The `item_id` a menu row's "go" action opens.
    private static func goItemID(_ row: [String: Any]) -> String? {
        guard let actions = row["actions"] as? [String: Any],
              let go = actions["go"] as? [String: Any],
              let params = go["params"] as? [String: Any] else {
            return nil
        }
        if let id = params["item_id"] as? String { return id }
        if let id = params["item_id"] as? Int { return String(id) }
        return nil
    }

    /// Opens the album's artist. Looks the artist up from the album, since the
    /// album lists don't carry an artist id.
    private func goToArtist(album: Album, server: String, completion: @escaping () -> Void) {
        guard isStillOn(server, title: album.name, replacing: interfaceController?.topTemplate) else {
            completion()
            return
        }
        guard let coordinator = AudioManager.shared.slimClient else {
            completion()
            return
        }
        // The album screen whose row was tapped; the artist screen replaces it.
        let albumScreen = interfaceController?.topTemplate

        let command: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["albums", 0, 1, "album_id:\(album.id)", "tags:aS"]]
        ]

        coordinator.sendJSONRPCCommandDirect(command) { [weak self] response in
            DispatchQueue.main.async {
                guard let self = self else { return }
                completion()

                guard let result = response["result"] as? [String: Any],
                      let first = (result["albums_loop"] as? [[String: Any]])?.first,
                      let rawID = first["artist_id"] else {
                    os_log(.error, log: self.logger, "❌ No artist found for album %{public}s", album.name)
                    return
                }
                // Albums with several artists report "id1,id2"; the first is the album artist.
                let artistIDs = "\(rawID)"
                let primaryID = artistIDs.split(separator: ",").first.map(String.init) ?? artistIDs
                let name = (first["artist"] as? String) ?? album.artist
                self.showArtistAlbums(artist: Artist(id: primaryID, name: name, albumCount: nil),
                                      server: server, replacing: albumScreen)
            }
        }
    }

    private func fetchRandomArtists(completion: @escaping ([Artist]) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion([])
            return
        }

        // Step 1: Get total artist count (LMS "artists" does NOT support sort:random)
        let countCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["artists", 0, 0, "role_id:ALBUMARTIST"]]
        ]

        coordinator.sendJSONRPCCommandDirect(countCommand) { [weak self] response in
            guard let self = self else {
                completion([])
                return
            }

            guard let result = response["result"] as? [String: Any],
                  let totalCount = result["count"] as? Int, totalCount > 0 else {
                os_log(.error, log: self.logger, "❌ Failed to get artist count")
                completion([])
                return
            }

            os_log(.info, log: self.logger, "🎤 Library has %d artists, fetching random offset", totalCount)

            // Step 2: Pick a random offset and fetch 20 artists
            let maxOffset = max(0, totalCount - 20)
            let randomOffset = maxOffset > 0 ? Int.random(in: 0...maxOffset) : 0

            let fetchCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": ["", ["artists", randomOffset, 20, "role_id:ALBUMARTIST"]]
            ]

            coordinator.sendJSONRPCCommandDirect(fetchCommand) { [weak self] response in
                DispatchQueue.main.async {
                    guard let result = response["result"] as? [String: Any],
                          let artistsLoop = result["artists_loop"] as? [[String: Any]] else {
                        os_log(.error, log: self?.logger ?? OSLog.default, "❌ Failed to parse artists response")
                        completion([])
                        return
                    }

                    var artists = artistsLoop.compactMap { artistData -> Artist? in
                        guard let id = artistData["id"] as? String ?? (artistData["id"] as? Int).map(String.init),
                              let name = artistData["artist"] as? String else {
                            return nil
                        }
                        return Artist(id: id, name: name, albumCount: nil)
                    }

                    // Shuffle the results so adjacent artists aren't always together
                    artists.shuffle()

                    os_log(.info, log: self?.logger ?? OSLog.default, "✅ Fetched %d random artists (offset %d of %d)", artists.count, randomOffset, totalCount)
                    completion(artists)
                }
            }
        }
    }

    /// One page of an artist's albums, plus the artist's album count.
    private func fetchArtistAlbums(artistId: String, offset: Int, limit: Int,
                                   completion: @escaping ([Album], Int) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion([], 0)
            return
        }

        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["albums", offset, limit, "artist_id:\(artistId)", "tags:ajlqy"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            DispatchQueue.main.async {
                guard let result = response["result"] as? [String: Any],
                      let albumsLoop = result["albums_loop"] as? [[String: Any]] else {
                    os_log(.error, log: self?.logger ?? OSLog.default, "❌ Failed to parse artist albums response")
                    completion([], 0)
                    return
                }

                let albums = albumsLoop.compactMap { albumData -> Album? in
                    guard let id = albumData["id"] as? String ?? (albumData["id"] as? Int).map(String.init),
                          let name = albumData["album"] as? String else {
                        return nil
                    }

                    let artist = albumData["artist"] as? String ?? String(localized: "Unknown Artist")
                    let artworkTrackId = albumData["artwork_track_id"] as? String

                    return Album(id: id, name: name, artist: artist, artworkTrackId: artworkTrackId, artwork: nil)
                }

                let total = Self.intValue(result["count"]) ?? albums.count
                os_log(.info, log: self?.logger ?? OSLog.default, "✅ Fetched %d of %d albums for artist ID %{public}s", albums.count, total, artistId)
                completion(albums, total)
            }
        }
    }

    // MARK: - Fast Metadata Fetch (No Artwork)

    /// Fetch album metadata without downloading artwork images.
    /// Returns Album objects with nil artwork for immediate template display,
    /// or nil when the request failed (an empty array is a real, empty answer).
    private func fetchAlbumMetadata(sort: String, completion: @escaping ([Album]?) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion(nil)
            return
        }

        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["albums", 0, 6, "sort:\(sort)", "tags:ajlqy"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { response in
            DispatchQueue.main.async {
                completion(CarPlaySceneDelegate.homeAlbums(fromResponse: response))
            }
        }
    }

    /// The rows of a JSON-RPC list reply. nil only when the request failed
    /// (no `result`: `sendJSONRPCCommandDirect` hands back an empty dictionary
    /// for a network, HTTP or JSON error). LMS leaves the loop key out of an
    /// empty answer (`{"result":{"count":0}}`, `{"result":{}}`): that is `[]`.
    static func loop(_ key: String, in response: [String: Any]) -> [[String: Any]]? {
        guard let result = response["result"] as? [String: Any] else { return nil }
        return result[key] as? [[String: Any]] ?? []
    }

    /// The Home albums of an `albums` reply, without artwork. nil: the request failed.
    static func homeAlbums(fromResponse response: [String: Any]) -> [Album]? {
        guard let albumsLoop = loop("albums_loop", in: response) else { return nil }
        return albumsLoop.compactMap { albumData -> Album? in
            guard let id = albumData["id"] as? String ?? (albumData["id"] as? Int).map(String.init),
                  let name = albumData["album"] as? String else {
                return nil
            }
            let artist = albumData["artist"] as? String ?? String(localized: "Unknown Artist")
            let artworkTrackId = albumData["artwork_track_id"] as? String
            return Album(id: id, name: name, artist: artist, artworkTrackId: artworkTrackId, artwork: nil)
        }
    }


    /// Load artwork for a single album. Calls completion on main thread.
    private func loadSingleArtwork(album: Album, settings: SettingsManager, completion: @escaping (UIImage?) -> Void) {
        guard let artworkId = album.artworkTrackId else {
            completion(nil)
            return
        }

        // Request 100x100 thumbnail — CarPlay grid images are small.
        // Full-res cover art (1000x1000+) was causing 9s+ load times.
        let urlString = settings.buildURLString(path: "/music/\(artworkId)/cover_200x200_o.jpg")
        guard let url = URL(string: urlString) else {
            completion(nil)
            return
        }

        ArtworkRequest(url: url, timeout: 4.0).dataTask { data, _, error in
            DispatchQueue.main.async {
                if let data = data, error == nil, let image = UIImage(data: data) {
                    completion(image)
                } else {
                    completion(nil)
                }
            }
        }.resume()
    }

    // MARK: - Legacy Artwork Fetch Methods (used by Phase 2 and drill-down views)

    private func fetchNewMusicWithArtwork(completion: @escaping ([Album]) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion([])
            return
        }

        // Material skin: ["albums"] with ["sort:new", "tags:aajlqswyKSS24"]
        // Request 6 albums for faster CarPlay loading
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["albums", 0, 6, "sort:new", "tags:ajlqy"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion([])
                return
            }

            DispatchQueue.main.async {
                guard let result = response["result"] as? [String: Any],
                      let albumsLoop = result["albums_loop"] as? [[String: Any]] else {
                    completion([])
                    return
                }

                let albums = albumsLoop.compactMap { albumData -> Album? in
                    guard let id = albumData["id"] as? String ?? (albumData["id"] as? Int).map(String.init),
                          let name = albumData["album"] as? String else {
                        return nil
                    }

                    let artist = albumData["artist"] as? String ?? "Unknown Artist"
                    let artworkTrackId = albumData["artwork_track_id"] as? String

                    return Album(id: id, name: name, artist: artist, artworkTrackId: artworkTrackId, artwork: nil)
                }

                // Load artwork for all albums
                self.loadArtworkForAlbums(albums, completion: completion)
            }
        }
    }

    private func fetchRandomReleasesWithArtwork(completion: @escaping ([Album]) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            completion([])
            return
        }

        // Material skin: ["albums"] with ["sort:random", "tags:aajlqswyKSS24"]
        // Request 6 albums for faster CarPlay loading
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["albums", 0, 6, "sort:random", "tags:ajlqy"]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion([])
                return
            }

            DispatchQueue.main.async {
                guard let result = response["result"] as? [String: Any],
                      let albumsLoop = result["albums_loop"] as? [[String: Any]] else {
                    completion([])
                    return
                }

                let albums = albumsLoop.compactMap { albumData -> Album? in
                    guard let id = albumData["id"] as? String ?? (albumData["id"] as? Int).map(String.init),
                          let name = albumData["album"] as? String else {
                        return nil
                    }

                    let artist = albumData["artist"] as? String ?? "Unknown Artist"
                    let artworkTrackId = albumData["artwork_track_id"] as? String

                    return Album(id: id, name: name, artist: artist, artworkTrackId: artworkTrackId, artwork: nil)
                }

                // Load artwork for all albums
                self.loadArtworkForAlbums(albums, completion: completion)
            }
        }
    }

    private func loadArtworkForAlbums(_ albums: [Album], completion: @escaping ([Album]) -> Void) {
        guard !albums.isEmpty else {
            completion([])
            return
        }

        let group = DispatchGroup()
        let settings = SettingsManager.shared

        // Create a thread-safe dictionary to store results
        var results: [Int: Album] = [:]
        let lock = NSLock()

        for (index, album) in albums.enumerated() {
            group.enter()

            // Use artwork_track_id for artwork URL (NOT album id!)
            // LMS uses artwork_track_id to map to the correct cover art
            guard let artworkId = album.artworkTrackId else {
                os_log(.debug, log: self.logger, "⚠️ No artwork_track_id for album %{public}s (ID: %{public}s)", album.name, album.id)
                lock.lock()
                results[index] = album
                lock.unlock()
                group.leave()
                continue
            }

            let urlString = settings.buildURLString(path: "/music/\(artworkId)/cover_200x200_o.jpg")

            guard let url = URL(string: urlString) else {
                os_log(.error, log: self.logger, "❌ Invalid artwork URL for album ID: %{public}s", album.id)
                lock.lock()
                results[index] = album
                lock.unlock()
                group.leave()
                continue
            }

            // Capture album and index in closure
            let albumCopy = album
            let indexCopy = index

            // 3s timeout (matches other CarPlay artwork loading)
            ArtworkRequest(url: url, timeout: 3.0).dataTask { [weak self] data, response, error in
                defer { group.leave() }

                if let error = error {
                    os_log(.error, log: self?.logger ?? OSLog.default,
                           "❌ Artwork load failed for %{public}s: %{public}s", albumCopy.name, error.localizedDescription)
                    lock.lock()
                    results[indexCopy] = albumCopy
                    lock.unlock()
                    return
                }

                if let data = data, let image = UIImage(data: data) {
                    let updatedAlbum = Album(id: albumCopy.id, name: albumCopy.name, artist: albumCopy.artist, artworkTrackId: albumCopy.artworkTrackId, artwork: image)
                    lock.lock()
                    results[indexCopy] = updatedAlbum
                    lock.unlock()
                } else {
                    os_log(.error, log: self?.logger ?? OSLog.default,
                           "❌ Failed to create image for %{public}s", albumCopy.name)
                    lock.lock()
                    results[indexCopy] = albumCopy
                    lock.unlock()
                }
            }.resume()
        }

        group.notify(queue: .main) {
            // Reconstruct array in original order, preserving exact album positions
            // Use map instead of compactMap to ensure indexes stay aligned
            let sortedAlbums = albums.enumerated().map { index, originalAlbum in
                results[index] ?? originalAlbum
            }
            completion(sortedAlbums)
        }
    }

    /// Handle album selection - shows track list instead of immediate play
    /// `server`: the server the album came from (`serverToken`).
    func playAlbum(_ album: Album, server: String = SettingsManager.shared.serverToken,
                   replacing: CPTemplate? = nil, answered: @escaping () -> Void = {}) {
        os_log(.info, log: logger, "🎵 Selected album: %{public}s by %{public}s", album.name, album.artist)

        // Fetch album tracks and show track list (similar to playlist behavior)
        let openedFrom = interfaceController?.topTemplate
        guard isStillOn(server, title: album.name, replacing: replacing, from: openedFrom) else {
            answered()
            return
        }
        fetchAlbumTracks(album: album) { [weak self] tracks in
            answered()
            guard let self = self else { return }
            guard self.isStillOn(server, title: album.name, replacing: replacing, from: openedFrom) else { return }
            guard let tracks = tracks else {
                self.showLoadFailure(title: album.name, replacing: replacing, from: openedFrom) { [weak self] failed, answered in
                    self?.playAlbum(album, server: server, replacing: failed, answered: answered)
                }
                return
            }
            os_log(.info, log: self.logger, "🎶 Found %d tracks, displaying: %{public}s", tracks.count, album.name)
            self.displayAlbumTracks(tracks, album: album, server: server, replacing: replacing, from: openedFrom)
        }
    }

    /// Fetches tracks for an album from LMS
    /// nil: the request failed (an empty array is a real, empty answer).
    private func fetchAlbumTracks(album: Album, completion: @escaping ([PlaylistTrack]?) -> Void) {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available for album tracks")
            completion(nil)
            return
        }

        os_log(.info, log: logger, "🔍 Fetching tracks for album: %{public}s (ID: %{public}s)", album.name, album.id)

        // Use "titles" query with album_id filter
        // Tags: d=duration, a=artist, l=album, c=coverid (uppercase C is compilation), t=tracknum
        // sort:tracknum is disc then track number: the order "playlistcontrol cmd:load
        // album_id" queues the album in, so a row's position is its play_index.
        // (Without it LMS sorts by title, and a 15-track page skipped tracks.)
        let jsonRPCCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["titles", 0, 500, "album_id:\(album.id)", "sort:tracknum", Self.albumTrackTags]]
        ]

        coordinator.sendJSONRPCCommandDirect(jsonRPCCommand) { [weak self] response in
            guard let self = self else {
                completion(nil)
                return
            }

            DispatchQueue.main.async {
                // LMS always sends the count, and leaves the loop out when it is 0.
                guard let titlesLoop = Self.loop("titles_loop", in: response),
                      let count = Self.intValue((response["result"] as? [String: Any])?["count"]),
                      !titlesLoop.isEmpty || count == 0 else {
                    os_log(.error, log: self.logger, "❌ Invalid album tracks response format")
                    completion(nil)
                    return
                }

                // Parse tracks from titles_loop response
                let tracks = titlesLoop.enumerated().compactMap { (index, trackData) -> PlaylistTrack? in
                    // Handle track ID
                    let trackId: String
                    if let stringId = trackData["id"] as? String {
                        trackId = stringId
                    } else if let intId = trackData["id"] as? Int {
                        trackId = String(intId)
                    } else {
                        trackId = UUID().uuidString
                    }

                    let title = trackData["title"] as? String ?? String(localized: "Unknown Track")
                    let artist = trackData["artist"] as? String
                    let albumName = trackData["album"] as? String
                    let duration = trackData["duration"] as? Double
                    // Handle tracknum as Int or String
                    let trackNum: Int?
                    if let intNum = trackData["tracknum"] as? Int {
                        trackNum = intNum
                    } else if let strNum = trackData["tracknum"] as? String, let parsed = Int(strNum) {
                        trackNum = parsed
                    } else if let numNum = trackData["tracknum"] as? NSNumber {
                        trackNum = numNum.intValue
                    } else {
                        trackNum = nil
                    }

                    // Get coverid for artwork
                    let coverID: String?
                    if let stringCoverID = trackData["coverid"] as? String {
                        coverID = stringCoverID
                    } else if let intCoverID = trackData["coverid"] as? Int {
                        coverID = String(intCoverID)
                    } else {
                        coverID = nil
                    }

                    return PlaylistTrack(
                        id: trackId,
                        title: title,
                        artist: artist,
                        album: albumName,
                        duration: duration,
                        trackNumber: trackNum,
                        artworkURL: coverID,
                        albumID: album.id,
                        artistID: nil,
                        playlistIndex: index  // Use array index as track position in album
                    )
                }

                os_log(.info, log: self.logger, "✅ Fetched %d tracks for album", tracks.count)
                completion(tracks)
            }
        }
    }

    /// Display album tracks in a CarPlay list template, one page at a time.
    private func displayAlbumTracks(_ tracks: [PlaylistTrack], album: Album, server: String,
                                    replacing: CPTemplate? = nil, from: CPTemplate? = nil) {
        // No "Play All" row: tapping the first track loads the whole album from the start.
        // Built on each load, so a reload after a style change recolors the icon.
        let leading: () -> [CPListSection] = { [weak self] in
            guard let self = self, !tracks.isEmpty else { return [] }
            let goToArtistItem = CPListItem(
                text: String(localized: "Go to Artist"),
                detailText: album.artist,
                image: self.listIcon("music.mic"),
                accessoryImage: nil,
                accessoryType: .disclosureIndicator
            )
            goToArtistItem.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                self?.goToArtist(album: album, server: server, completion: completion)
            }
            return [CPListSection(items: [goToArtistItem])]
        }

        showPagedList(title: album.name, server: server, leadingSections: leading, usesIcons: true,
                      emptyText: String(localized: "No tracks"), replacing: replacing, from: from) { [weak self] offset, limit, done in
            guard let self = self else { return }
            // Already in album order (disc, then track) from fetchAlbumTracks.
            let page = Array(tracks.dropFirst(offset).prefix(limit))

            let placeholder = album.artwork ?? self.createMusicPlaceholderImage()
            let items = page.enumerated().map { pageIndex, track -> CPListItem in
                // Format detail text with track number if available
                var detailText = track.artist ?? album.artist
                if let trackNum = track.trackNumber {
                    detailText = String(localized: "Track \(trackNum) • \(detailText)", comment: "CarPlay row: track number, then artist")
                }

                // Format duration
                if let duration = track.duration, duration > 0 {
                    let minutes = Int(duration) / 60
                    let seconds = Int(duration) % 60
                    let timeStr = String(format: "%d:%02d", minutes, seconds)
                    detailText = "\(detailText) • \(timeStr)"
                }

                let item = CPListItem(
                    text: track.title,
                    detailText: detailText,
                    image: placeholder,
                    accessoryImage: nil,
                    accessoryType: .disclosureIndicator
                )
                // Use coverID if available, otherwise use track ID as fallback
                item.userInfo = self.rowCover(coverID: track.artworkURL ?? track.id)

                item.handler = { [weak self] (item: CPSelectableListItem, completion: @escaping () -> Void) in
                    // The row's position in album order. Track numbers restart on
                    // each disc, so trackNumber - 1 picked the wrong disc.
                    let trackIndex = track.playlistIndex ?? (offset + pageIndex)
                    self?.playAlbumTrack(album: album, server: server, trackIndex: trackIndex, track: track)
                    completion()
                }
                return item
            }
            done(items, tracks.count)
        }
    }

    /// Plays album starting from a specific track
    private func playAlbumTrack(album: Album, server: String, trackIndex: Int, track: PlaylistTrack) {
        guard isStillOn(server, title: album.name, replacing: interfaceController?.topTemplate) else { return }
        os_log(.info, log: logger, "🎯 Playing track %d from album: %{public}s", trackIndex, track.title)

        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ No coordinator available")
            return
        }

        let playerID = SettingsManager.shared.playerMACAddress

        // Use playlistcontrol with play_index to load album and start at specific track.
        // library_id:-1 (all): the player's virtual library would leave songs out,
        // and trackIndex is a place in the whole album.
        let loadCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["playlistcontrol", "cmd:load", "album_id:\(album.id)", "play_index:\(trackIndex)", "library_id:-1"]]
        ]

        coordinator.sendJSONRPCCommandDirect(loadCommand) { [weak self] loadResponse in
            guard let self = self else { return }

            DispatchQueue.main.async {
                if !loadResponse.isEmpty {
                    os_log(.info, log: self.logger, "✅ Successfully loaded album at track: %{public}s", track.title)
                    self.pushNowPlayingTemplate()
                } else {
                    os_log(.error, log: self.logger, "❌ Failed to load album at track")
                }
            }
        }
    }

    // MARK: - Now Playing Button Row

    /// Single source of truth for the Now Playing custom button row.
    /// `updateNowPlayingButtons()` replaces the entire array, so EVERY change to
    /// the row (shuffle icon update, DSTM availability) must route through here
    /// — otherwise a separately-set button is dropped on the next update. Builds
    /// from cached `currentShuffleMode` + `dstmEnabled`. Must be called on the
    /// main thread (CPNowPlayingTemplate is UI).
    private func rebuildNowPlayingButtons() {
        var buttons: [CPNowPlayingButton] = [makeShuffleButton(for: currentShuffleMode)]
        buttons.append(makeFavoriteButton())
        if dstmEnabled {
            buttons.append(makeKeepPlayingButton())
        }
        CPNowPlayingTemplate.shared.updateNowPlayingButtons(buttons)
        os_log(.info, log: logger, "🎛️ Now Playing buttons rebuilt (shuffle mode %d, favorited %{public}s, keepPlaying %{public}s)",
               currentShuffleMode, currentTrackIsFavorited ? "yes" : "no", dstmEnabled ? "on" : "off")
    }

    /// Shuffle button with a distinct icon per LMS shuffle mode (0=off, 1=songs, 2=albums).
    private func makeShuffleButton(for mode: Int) -> CPNowPlayingImageButton {
        let iconName: String
        switch mode {
        case 1: iconName = "shuffle.circle.fill"   // songs — active look
        case 2: iconName = "shuffle.circle"        // albums
        default: iconName = "shuffle"              // off
        }
        let config = UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)
        let image = UIImage(systemName: iconName, withConfiguration: config)
            ?? UIImage(systemName: "shuffle")!
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            os_log(.info, log: self?.logger ?? OSLog.default, "🔀 CarPlay shuffle button tapped")
            guard let coordinator = AudioManager.shared.slimClient else {
                os_log(.error, log: self?.logger ?? OSLog.default, "❌ Coordinator unavailable for shuffle")
                return
            }
            coordinator.toggleShuffleMode { newMode in
                DispatchQueue.main.async { self?.updateShuffleMode(newMode) }
            }
        }
    }

    /// "Keep Playing" button — triggers Don't Stop The Music from the current
    /// track by clearing the upcoming queue, so the player's configured DSTM
    /// provider (LastMix, Bliss, RandomPlay, …) continues seeded from here.
    /// Shown only when `dstmEnabled`. The current track keeps playing; similar
    /// tracks are appended by the server within a few seconds. See GH #85.
    private func makeKeepPlayingButton() -> CPNowPlayingImageButton {
        let config = UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)
        let image = UIImage(systemName: "infinity", withConfiguration: config)
            ?? UIImage(systemName: "infinity")!
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            os_log(.info, log: self?.logger ?? OSLog.default, "🎚️ CarPlay Keep Playing (DSTM) button tapped")
            guard let coordinator = AudioManager.shared.slimClient else {
                os_log(.error, log: self?.logger ?? OSLog.default, "❌ Coordinator unavailable for Keep Playing")
                return
            }
            coordinator.startDSTMFromCurrentTrack { cleared in
                os_log(.info, log: self?.logger ?? OSLog.default,
                       "🎚️ Keep Playing %{public}s", cleared ? "— tail cleared, DSTM will continue" : "failed")
            }
        }
    }

    /// Cache the new shuffle mode and rebuild the button row.
    /// - Parameter mode: LMS shuffle mode (0=off, 1=songs, 2=albums)
    private func updateShuffleMode(_ mode: Int) {
        currentShuffleMode = mode
        rebuildNowPlayingButtons()
    }

    /// Syncs shuffle button icon with current server state
    /// Call this when CarPlay connects or Now Playing screen appears
    private func syncShuffleButtonWithServer() {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.info, log: logger, "⚠️ Coordinator not available for shuffle sync")
            return
        }

        let playerID = SettingsManager.shared.playerMACAddress

        // Query current shuffle state from server
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:"]]
        ]

        os_log(.info, log: logger, "🔀 Syncing shuffle button with server state...")

        coordinator.sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            guard let self = self else { return }

            let shuffleMode: Int
            if let result = response["result"] as? [String: Any],
               let mode = result["playlist shuffle"] as? Int {
                shuffleMode = mode
                os_log(.info, log: self.logger, "🔀 Server shuffle state: %d", shuffleMode)
            } else {
                shuffleMode = 0
                os_log(.info, log: self.logger, "⚠️ Could not read server shuffle state, defaulting to 0")
            }

            // Update button row on main thread
            DispatchQueue.main.async {
                self.updateShuffleMode(shuffleMode)
            }
        }
    }

    /// Probe whether DSTM is enabled for this player and gate the Keep Playing
    /// button on it. Server-driven: the button only appears when the user has a
    /// DSTM provider configured, so it never strands them with a queue that just
    /// stops. See GH #85.
    private func syncDSTMAvailability() {
        guard let coordinator = AudioManager.shared.slimClient else { return }
        coordinator.probeDSTMEnabled { [weak self] enabled in
            DispatchQueue.main.async {
                guard let self = self, self.dstmEnabled != enabled else { return }
                self.dstmEnabled = enabled
                os_log(.info, log: self.logger, "🎚️ DSTM availability: %{public}s",
                       enabled ? "enabled" : "disabled")
                self.rebuildNowPlayingButtons()
            }
        }
    }

    // MARK: - Favorite (star) button (GH#92, option C)

    /// Subscribe to track changes so the star reflects the *current* track. We
    /// can't observe CarPlay's metadata directly, so we ride NowPlayingManager's
    /// published title (the app updates it on every track boundary). Keeps the
    /// hook CarPlay-local — no edits to shared/audio code.
    private func setupTrackChangeObserver() {
        trackChangeCancellable = AudioManager.shared.getNowPlayingManager()
            .$currentTrackTitle
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncFavoriteButtonWithServer()
            }
    }

    /// Read the current track's URL from the server, then ask whether it's a
    /// favorite. Two cheap queries — only on connect / Now Playing appear / track
    /// change, never polled. Caches URL+title (for add) and the favorite `index`
    /// (for delete), then rebuilds the row so the star shows the right state.
    private func syncFavoriteButtonWithServer() {
        guard let coordinator = AudioManager.shared.slimClient else { return }
        let playerID = SettingsManager.shared.playerMACAddress

        // tag "u" = track URL; title is returned by default in playlist_loop.
        // tag "s" = artist_id, which decides whether the artist line is tappable.
        let statusCommand: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [playerID, ["status", "-", 1, "tags:us"]]
        ]

        coordinator.sendJSONRPCCommandDirect(statusCommand) { [weak self] response in
            guard let self = self else { return }

            // An empty response is a failed request: leave the artist line as it is.
            if let result = response["result"] as? [String: Any] {
                let current = (result["playlist_loop"] as? [[String: Any]])?.first
                let hasArtist = Self.primaryArtistID(current?["artist_id"]) != nil
                DispatchQueue.main.async {
                    CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = hasArtist
                }
            }

            guard let result = response["result"] as? [String: Any],
                  let loop = result["playlist_loop"] as? [[String: Any]],
                  let current = loop.first,
                  let url = current["url"] as? String, !url.isEmpty else {
                // No track / no URL — clear favorite state and rebuild.
                DispatchQueue.main.async {
                    self.currentTrackFavoriteURL = nil
                    self.currentTrackFavoriteTitle = nil
                    self.currentTrackIsFavorited = false
                    self.currentTrackFavoriteIndex = nil
                    self.rebuildNowPlayingButtons()
                }
                return
            }

            let title = (current["title"] as? String) ?? "Unknown"

            // favorites exists -> {exists:0} or {exists:1, index:"<item_id>"}.
            // System-scoped (no player MAC). `index` is the delete item_id.
            let existsCommand: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": ["", ["favorites", "exists", url]]
            ]

            coordinator.sendJSONRPCCommandDirect(existsCommand) { [weak self] existsResponse in
                guard let self = self else { return }

                var favorited = false
                var index: String? = nil
                if let r = existsResponse["result"] as? [String: Any] {
                    if let e = r["exists"] as? Int { favorited = (e == 1) }
                    else if let e = r["exists"] as? String { favorited = (e == "1") }
                    if let i = r["index"] as? String { index = i }
                    else if let i = r["index"] as? Int { index = String(i) }
                }

                DispatchQueue.main.async {
                    self.currentTrackFavoriteURL = url
                    self.currentTrackFavoriteTitle = title
                    self.currentTrackIsFavorited = favorited
                    self.currentTrackFavoriteIndex = index
                    self.rebuildNowPlayingButtons()
                }
            }
        }
    }

    /// Star icon reflects cached state: filled when the current track is already a
    /// favorite, outline when not. Tap toggles — informed, not blind.
    private func makeFavoriteButton() -> CPNowPlayingImageButton {
        let iconName = currentTrackIsFavorited ? "star.fill" : "star"
        let config = UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)
        let image = UIImage(systemName: iconName, withConfiguration: config)
            ?? UIImage(systemName: "star")!
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            self?.toggleCurrentTrackFavorite()
        }
    }

    /// Toggle the current track's favorite state. Filled star -> delete by the
    /// cached `index`; outline star -> add by URL+title, then re-sync to capture
    /// the new `index` so a later un-tap can delete it.
    private func toggleCurrentTrackFavorite() {
        guard let coordinator = AudioManager.shared.slimClient else {
            os_log(.error, log: logger, "❌ Coordinator unavailable for favorite toggle")
            return
        }
        guard let url = currentTrackFavoriteURL else {
            os_log(.info, log: logger, "⭐ No current track URL yet — favorite toggle ignored")
            return
        }

        if currentTrackIsFavorited, let index = currentTrackFavoriteIndex {
            os_log(.info, log: logger, "☆ Removing favorite (item_id:%{public}s)", index)
            let command: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": ["", ["favorites", "delete", "item_id:\(index)"]]
            ]
            coordinator.sendJSONRPCCommandDirect(command) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.currentTrackIsFavorited = false
                    self.currentTrackFavoriteIndex = nil
                    self.rebuildNowPlayingButtons()
                }
            }
        } else {
            let title = currentTrackFavoriteTitle ?? "Unknown"
            os_log(.info, log: logger, "★ Adding favorite: %{public}s", title)
            let command: [String: Any] = [
                "id": 1,
                "method": "slim.request",
                "params": ["", ["favorites", "add", "url:\(url)", "title:\(title)"]]
            ]
            coordinator.sendJSONRPCCommandDirect(command) { [weak self] _ in
                // Re-sync to capture the new favorite's index for a future delete.
                DispatchQueue.main.async { self?.syncFavoriteButtonWithServer() }
            }
        }
    }
}

// Album struct now lives in PlaylistModels.swift (shared with tvOS target). Existing CarPlay
// `Album(id:name:artist:artworkTrackId:artwork:)` call sites resolve unchanged via target membership.

// MARK: - CPSessionConfigurationDelegate

extension CarPlaySceneDelegate: CPSessionConfigurationDelegate {
    // The value read at connect can be stale (developer reports); these
    // callbacks are the reliable source, so the list on screen rebuilds on each.
    func sessionConfiguration(_ sessionConfiguration: CPSessionConfiguration,
                              limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let limited = limitedUserInterfaces.contains(.lists)
            os_log(.info, log: self.logger, "🚗 Lists limited changed: %{public}s (row limit was %d)",
                   limited ? "yes" : "no", self.listRowLimit)
            guard limited != self.listsLimited else { return }
            self.listsLimited = limited
            self.reloadListsForNewLimits()
        }
    }

    func sessionConfiguration(_ sessionConfiguration: CPSessionConfiguration,
                              contentStyleChanged contentStyle: CPContentStyle) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            os_log(.info, log: self.logger, "🚗 Content style changed: %{public}s",
                   contentStyle.contains(.light) ? "light" : "dark")
            guard contentStyle != self.contentStyle else { return }
            self.contentStyle = contentStyle
            self.reloadListsForNewLimits()
        }
    }
}
