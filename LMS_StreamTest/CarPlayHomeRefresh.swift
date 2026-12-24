import UIKit

/// The decisions of one CarPlay Home load (bd 92bz.9), kept free of CarPlay so
/// they can be unit-tested. Main thread only, like the templates it guards.
///
/// Each load gets an id from `begin()`. Every reply carries the id it was
/// started with, and a reply for an older load is dropped: it may not touch
/// the caches or the template. Rows are shown as soon as the three metadata
/// replies are in (or at the deadline, with what has arrived); thumbnails are
/// filled in afterwards, several at a time.
struct CarPlayHomeRefresh {

    enum Part: CaseIterable {
        case newMusic, randomReleases, playlists
    }

    /// What a metadata reply or the deadline does to the screen.
    enum Action: Equatable {
        /// Stale load, or an empty reply after the deadline: don't store the
        /// reply, don't touch the template.
        case ignore
        /// Store the reply; nothing to show yet.
        case store
        /// Store the reply (if any) and build the rows from the caches.
        case showRows
        /// Nothing arrived in time: show the connection error.
        case showError
    }

    /// What a thumbnail reply does.
    enum ThumbnailAction: Equatable {
        /// Stale load: drop the image.
        case ignore
        /// Keep the image; a row update is already scheduled.
        case store
        /// Keep the image and schedule one row update for it and any that follow.
        case storeAndScheduleUpdate
    }

    private(set) var currentID = 0
    private var pending: Set<Part> = []
    private var deadlinePassed = false
    private var rowsNeedingImages: Set<Part> = []

    /// Starts a load. Every earlier load is stale from here on.
    mutating func begin() -> Int {
        currentID += 1
        pending = Set(Part.allCases)
        deadlinePassed = false
        rowsNeedingImages = []
        return currentID
    }

    /// Makes every load stale (CarPlay disconnected).
    mutating func invalidate() {
        currentID += 1
        pending = []
        rowsNeedingImages = []
    }

    func isCurrent(_ id: Int) -> Bool {
        id == currentID
    }

    /// A metadata reply. `isEmpty`: it had no albums / playlists (a failed
    /// request looks the same).
    mutating func metadataArrived(_ part: Part, isEmpty: Bool, id: Int) -> Action {
        guard id == currentID, pending.remove(part) != nil else { return .ignore }
        if deadlinePassed {
            // Rows or the error screen are already up. A late reply with
            // content updates them. An empty one (usually a failed request)
            // is dropped: it must not swap the error screen for an empty
            // Home, nor empty a cache whose row is on screen.
            return isEmpty ? .ignore : .showRows
        }
        return pending.isEmpty ? .showRows : .store
    }

    /// The metadata deadline. `haveContent`: the caches hold something to show.
    mutating func metadataDeadlinePassed(id: Int, haveContent: Bool) -> Action {
        guard id == currentID, !deadlinePassed, !pending.isEmpty else { return .ignore }
        deadlinePassed = true
        return haveContent ? .showRows : .showError
    }

    /// A thumbnail for one of the image rows.
    mutating func thumbnailArrived(for part: Part, id: Int) -> ThumbnailAction {
        guard id == currentID else { return .ignore }
        let updateScheduled = !rowsNeedingImages.isEmpty
        rowsNeedingImages.insert(part)
        return updateScheduled ? .store : .storeAndScheduleUpdate
    }

    /// The scheduled row update: the rows whose images changed since the last
    /// one. Empty for a stale load.
    mutating func takeRowsNeedingImages(id: Int) -> Set<Part> {
        guard id == currentID else { return [] }
        defer { rowsNeedingImages = [] }
        return rowsNeedingImages
    }
}

/// One CarPlay Home load from request to "what Home shows" (bd 92bz.9), with
/// the network, the timer and the active server passed in so the whole flow
/// can be unit-tested without CarPlay. Main thread only.
///
/// It owns the working copy of the Home data. `start()` empties it, so a load
/// never shows what an earlier load fetched, and every reply is checked
/// against both the load id and the server the load was started for: a reply
/// from another load or another server changes nothing.
final class CarPlayHomeLoader {

    typealias Part = CarPlayHomeRefresh.Part

    struct Content {
        var newMusic: [Album] = []
        var randomReleases: [Album] = []
        var playlists: [Playlist] = []

        var isEmpty: Bool {
            newMusic.isEmpty && randomReleases.isEmpty && playlists.isEmpty
        }
    }

    struct Environment {
        /// Albums for a sort ("new" / "random"), without artwork. nil: the
        /// request failed (an empty array is a real, empty answer).
        var fetchAlbums: (_ sort: String, _ completion: @escaping ([Album]?) -> Void) -> Void
        var fetchPlaylists: (_ completion: @escaping ([Playlist]?) -> Void) -> Void
        var fetchArtwork: (_ album: Album, _ completion: @escaping (UIImage?) -> Void) -> Void
        /// Identity of the active server (`SettingsManager.serverToken`).
        var currentServer: () -> String
        /// Runs the block on main after the delay.
        var after: (_ delay: TimeInterval, _ block: @escaping () -> Void) -> Void
        /// Images an album row can show; no artwork is fetched past it.
        var maxImagesPerRow: Int
    }

    static let metadataDeadline: TimeInterval = 5.0
    /// Thumbnails landing within this window share one row update.
    static let thumbnailUpdateDelay: TimeInterval = 0.25

    /// Show Home built from this content.
    var onShowRows: ((Content) -> Void)?
    /// Nothing arrived before the deadline, and there is no Home to keep.
    var onShowError: (() -> Void)?
    /// The load got nothing, but Home already shows rows of this server
    /// from an earlier load: they stay.
    var onRefreshFailed: (() -> Void)?
    /// New thumbnails for these rows; the rows themselves are unchanged.
    var onThumbnails: ((Set<Part>, Content) -> Void)?
    /// The active server changed while a load was running. The load is
    /// already cancelled; the owner decides whether to start another.
    var onServerChanged: (() -> Void)?

    private let environment: Environment
    private var refresh = CarPlayHomeRefresh()
    private(set) var content = Content()
    /// Server of the last `start()`; nil before the first and after `invalidate()`.
    private(set) var server: String?
    /// Server of the rows Home shows now; nil when it shows none (before the
    /// first rows, on the error screen, after `invalidate()`).
    private(set) var shownServer: String?
    /// A metadata request of the current load failed.
    private var requestFailed = false
    /// Thumbnails already asked for by the current load ("part-albumID").
    private var artworkRequested: Set<String> = []

    init(environment: Environment) {
        self.environment = environment
    }

    /// True when Home was loaded for a server that is no longer the active one.
    var isForAnotherServer: Bool {
        guard let server = server else { return false }
        return server != environment.currentServer()
    }

    /// Starts a load; any load still running is cancelled.
    @discardableResult
    func start() -> Int {
        let id = refresh.begin()
        content = Content()
        artworkRequested = []
        server = environment.currentServer()

        requestFailed = false
        // Rows of another server are not this load's to keep (and the owner
        // has taken them off Home): a failure must end in the error screen.
        if shownServer != server {
            shownServer = nil
        }

        environment.fetchAlbums("new") { [weak self] albums in
            self?.metadataArrived(.newMusic, failed: albums == nil, isEmpty: albums?.isEmpty ?? true, id: id) {
                $0.newMusic = albums ?? []
            }
        }
        environment.fetchAlbums("random") { [weak self] albums in
            self?.metadataArrived(.randomReleases, failed: albums == nil, isEmpty: albums?.isEmpty ?? true, id: id) {
                $0.randomReleases = albums ?? []
            }
        }
        environment.fetchPlaylists { [weak self] playlists in
            self?.metadataArrived(.playlists, failed: playlists == nil, isEmpty: playlists?.isEmpty ?? true, id: id) {
                $0.playlists = playlists ?? []
            }
        }
        environment.after(Self.metadataDeadline) { [weak self] in
            guard let self = self, self.stillValid(id) else { return }
            self.apply(self.refresh.metadataDeadlinePassed(id: id, haveContent: !self.content.isEmpty), id: id)
        }
        return id
    }

    /// Cancels the running load and forgets its data (CarPlay disconnected, a
    /// reconnect is starting): replies still on their way change nothing.
    func invalidate() {
        refresh.invalidate()
        content = Content()
        artworkRequested = []
        server = nil
        shownServer = nil
    }

    /// The owner took the rows off Home (it shows the loading rows instead).
    func rowsRemoved() {
        shownServer = nil
    }

    /// False for a reply of an older load. A reply of the current load that
    /// finds another server active cancels the load and tells the owner.
    private func stillValid(_ id: Int) -> Bool {
        guard refresh.isCurrent(id) else { return false }
        guard !isForAnotherServer else {
            invalidate()
            onServerChanged?()
            return false
        }
        return true
    }

    private func metadataArrived(_ part: Part, failed: Bool, isEmpty: Bool, id: Int, store: (inout Content) -> Void) {
        guard stillValid(id) else { return }
        let action = refresh.metadataArrived(part, isEmpty: isEmpty, id: id)
        guard action != .ignore else { return }
        if failed { requestFailed = true }
        store(&content)
        apply(action, id: id)
    }

    private func apply(_ action: CarPlayHomeRefresh.Action, id: Int) {
        switch action {
        case .ignore, .store:
            break
        case .showRows:
            // A refresh whose requests failed is not a reason to empty a Home
            // that has rows of this server. Three real, empty answers are:
            // the library was emptied.
            if content.isEmpty, requestFailed, shownServer == server {
                onRefreshFailed?()
                return
            }
            shownServer = server
            onShowRows?(content)
            loadArtwork(id: id)
        case .showError:
            // The error screen replaces the whole stack; a slow Refresh must
            // not do that to a Home that is fine.
            if shownServer == server {
                onRefreshFailed?()
            } else {
                shownServer = nil
                onShowError?()
            }
        }
    }

    /// Asks for the thumbnails the shown rows still lack.
    private func loadArtwork(id: Int) {
        let rows: [(Part, [Album])] = [(.newMusic, content.newMusic), (.randomReleases, content.randomReleases)]
        for (part, albums) in rows {
            for album in albums.prefix(environment.maxImagesPerRow) where album.artwork == nil {
                guard artworkRequested.insert("\(part)-\(album.id)").inserted else { continue }
                environment.fetchArtwork(album) { [weak self] image in
                    guard let image = image else { return }
                    self?.thumbnailArrived(image, part: part, albumID: album.id, id: id)
                }
            }
        }
    }

    private func thumbnailArrived(_ image: UIImage, part: Part, albumID: String, id: Int) {
        guard stillValid(id) else { return }
        let keyPath: WritableKeyPath<Content, [Album]> = part == .newMusic ? \.newMusic : \.randomReleases
        // By album id, not by position.
        guard let index = content[keyPath: keyPath].firstIndex(where: { $0.id == albumID }) else { return }
        let action = refresh.thumbnailArrived(for: part, id: id)
        guard action != .ignore else { return }

        let album = content[keyPath: keyPath][index]
        content[keyPath: keyPath][index] = Album(id: album.id, name: album.name, artist: album.artist,
                                                 artworkTrackId: album.artworkTrackId, artwork: image, year: album.year)

        if action == .storeAndScheduleUpdate {
            environment.after(Self.thumbnailUpdateDelay) { [weak self] in
                guard let self = self, self.stillValid(id) else { return }
                let parts = self.refresh.takeRowsNeedingImages(id: id)
                guard !parts.isEmpty else { return }
                self.onThumbnails?(parts, self.content)
            }
        }
    }
}

/// What a SlimProto connection means for CarPlay Home, and which Retry timer
/// may still act (bd 92bz.9). Main thread only.
struct CarPlayHomeConnection {

    enum ConnectedAction: Equatable {
        case none
        /// A Retry was waiting for this connection: load Home now.
        case startLoad
        /// Home shows another server's rows: replace them and load again.
        case reloadForNewServer
    }

    private var attempt = 0
    /// A Retry tapped while disconnected has not led to a Home load yet. Stays
    /// set after its timer gives up, so a later connection still recovers.
    private(set) var retryPending = false

    /// Retry tapped while disconnected. Returns the id its timer must present.
    mutating func retryBegan() -> Int {
        attempt += 1
        retryPending = true
        return attempt
    }

    /// A Home load started: any Retry is done.
    mutating func loadStarted() {
        attempt += 1
        retryPending = false
    }

    /// The CarPlay scene connected or disconnected.
    mutating func sceneChanged() {
        attempt += 1
        retryPending = false
    }

    /// False for the timer of a Retry that something newer has superseded.
    func timerMayAct(_ attempt: Int) -> Bool {
        attempt == self.attempt
    }

    func connected(hasLoadedHome: Bool, homeIsForAnotherServer: Bool) -> ConnectedAction {
        if retryPending { return .startLoad }
        if hasLoadedHome && homeIsForAnotherServer { return .reloadForNewServer }
        return .none
    }
}
