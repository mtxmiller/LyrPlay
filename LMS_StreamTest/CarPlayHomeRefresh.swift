import Foundation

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
