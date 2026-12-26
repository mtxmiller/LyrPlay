import Combine
import Foundation
import os.log

/// Where a queue was asked for: the address, the LMS behind it once the
/// connection has verified it, and the player.
struct QueueScope: Equatable {
    let server: String
    let identity: ServerIdentity?
    let playerID: String

    /// False for another address or player, and for the same address when both
    /// sides know their LMS and it differs (the address changed hands).
    func isSameQueue(as other: QueueScope) -> Bool {
        server == other.server && playerID == other.playerID
            && (identity == nil || other.identity == nil || identity == other.identity)
    }
}

/// What any `status` reply says about a queue and the place in it. The status
/// polls that already run (ControlledPlayer's, the coordinator's) report it.
struct QueueStamp: Equatable {
    let playerID: String
    /// Changes when the queue is edited, not when the song changes. Missing for an empty queue.
    let timestamp: Double?
    let trackCount: Int?
    let currentIndex: Int?

    init(playerID: String, result: [String: Any]) {
        self.playerID = playerID
        timestamp = Self.number("playlist_timestamp", in: result)
        trackCount = Self.number("playlist_tracks", in: result).flatMap { Int(exactly: $0) }
        currentIndex = Self.number("playlist_cur_index", in: result).flatMap { Int(exactly: $0) }
    }

    /// LMS sends these as numbers or as strings.
    static func number(_ key: String, in result: [String: Any]) -> Double? {
        (result[key] as? Double) ?? (result[key] as? String).flatMap(Double.init)
    }
}

/// What a `status` reply says about the queue as a whole.
struct QueueStatus {
    let playerID: String
    /// Changes when the queue is edited, not when the song changes. Missing for an empty queue.
    let timestamp: Double?
    let trackCount: Int?
    let currentIndex: Int?
    let isShuffled: Bool
    /// First row of the reply: the current track when asked with "-", 1.
    let firstRow: PlaylistTrack?

    init(playerID: String, result: [String: Any]) {
        let stamp = QueueStamp(playerID: playerID, result: result)
        self.playerID = playerID
        timestamp = stamp.timestamp
        trackCount = stamp.trackCount
        currentIndex = stamp.currentIndex
        isShuffled = QueueStamp.number("playlist shuffle", in: result) != 0
        firstRow = (result["playlist_loop"] as? [[String: Any]])
            .flatMap { PlaylistTrack.parseLoop(Array($0.prefix(1))).first }
    }

    /// True when `rows`, loaded with the `loaded` reply, are still this queue
    /// and only the highlight has to move. Anything missing or different: false.
    func confirms(rows: [PlaylistTrack], loadedWith loaded: QueueStatus?, highlighted: Int) -> Bool {
        guard let loaded, playerID == loaded.playerID,
              let timestamp, timestamp == loaded.timestamp,
              let trackCount, trackCount == loaded.trackCount, trackCount == rows.count,
              let currentIndex, rows.indices.contains(currentIndex) else { return false }
        // A relative jump past the end reshuffles the queue without a new
        // timestamp (playlistJumpCommand with reshuffleOnRepeat) and lands on
        // any index, so while shuffled only the next row, or no move, is the same order.
        if isShuffled && currentIndex != highlighted && currentIndex != highlighted + 1 { return false }
        // New radio titles and redirected streams don't change the timestamp either.
        return firstRow == rows[currentIndex] && firstRow?.playlistIndex == currentIndex
    }
}

/// The Up Next rows and what is asked of the server for them.
///
/// A song change usually moves only the highlight, so it asks for the current
/// row alone; all rows are loaded again when they may no longer be the
/// server's. LMS jumps to an index, not to a track, so a row is only acted on
/// while the rows are known to be the server's queue, and the row is asked for
/// again right before the jump.
///
/// Main thread only.
final class QueueModel: ObservableObject {
    @Published private(set) var tracks: [PlaylistTrack] = []
    @Published var currentIndex: Int = 0
    @Published private(set) var isLoading: Bool = false
    /// False while the rows may not be the server's queue (changed, being
    /// loaded again, or the load failed): selecting a row then sends nothing.
    @Published private(set) var rowsAreCurrent: Bool = false

    /// The rows on screen: whose they are and the status reply they came with.
    private struct Snapshot {
        let id: Int
        let scope: QueueScope
        let status: QueueStatus
        /// Every row of the queue is loaded. False past `rowLimit` tracks or
        /// when a row could not be parsed: the current row can then not be
        /// compared, so every song change loads the rows again, as before.
        let isComplete: Bool
    }
    private var snapshot: Snapshot?
    private var snapshots = 0
    /// Replies are numbered so a late one can't replace a newer one.
    private var requests = 0
    private var newestReload = 0
    private var reloadInFlight = false
    private var newestCheck = 0
    private var checkInFlight = false
    private var selectionInFlight = false
    private var retryScheduled = false
    /// The screen is showing: a failed load is tried again.
    private var isActive = false
    private var whenLoaded: (() -> Void)?

    private let runner: any SlimProtoJSONRPCRunner
    private let scope: () -> QueueScope
    private let logger = OSLog(subsystem: "com.lmsstream", category: "QueueView")

    var retryDelay: TimeInterval = 3
    /// Runs a failed load's retry later. Replaced in tests.
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
    }

    static let rowLimit = 9999
    // d=duration, a=artist, l=album, c=coverid (lowercase: uppercase C silently
    // returns nothing), K=artwork_url (the real cover for remote/plugin tracks).
    // The same for every request: rows are compared with the loaded ones.
    private static let tags = "tags:dalcK"

    /// `scope`: the server and player a request sent now goes to.
    init(runner: any SlimProtoJSONRPCRunner, scope: @escaping () -> QueueScope) {
        self.runner = runner
        self.scope = scope
    }

    // MARK: - From the screen

    /// The screen appeared. `whenLoaded` runs once, with the first rows that arrive.
    func start(whenLoaded: (() -> Void)? = nil) {
        isActive = true
        self.whenLoaded = whenLoaded
        reload()
    }

    func stop() {
        isActive = false
        whenLoaded = nil
    }

    /// The server or the player may have changed: rows of another one are
    /// dropped and loaded for this one. False when they were.
    @discardableResult
    func checkScope() -> Bool {
        guard let snapshot, !snapshot.scope.isSameQueue(as: scope()) else { return true }
        os_log(.info, log: logger, "Queue: another server or player, dropping the rows")
        dropRows()
        reload()
        return false
    }

    /// The displayed title changed: the highlight has probably moved.
    func trackMayHaveChanged() {
        guard checkScope() else { return }
        guard rowsAreCurrent, let snapshot, snapshot.isComplete else {
            reload()
            return
        }
        check()
    }

    /// A status poll's reply. It sees what a title can't: a queue edited from
    /// another controller while the song plays on, and a next song with the same title.
    func queueSeen(_ seen: QueueStamp) {
        guard checkScope(), seen.playerID == scope().playerID else { return }
        // Not current: a load is in flight or its retry is scheduled.
        guard rowsAreCurrent, let snapshot else { return }
        if seen.timestamp != snapshot.status.timestamp || seen.trackCount != snapshot.status.trackCount {
            os_log(.info, log: logger, "Queue: changed on the server, loading the rows again")
            rowsAreCurrent = false
            reload()
        } else if let index = seen.currentIndex, index != currentIndex, !checkInFlight, !reloadInFlight {
            // In flight: the polls repeat, the next one asks again if it is still needed.
            if snapshot.isComplete { check() } else { reload() }
        }
    }

    /// A row was selected. The absolute index is only sent after the server
    /// has confirmed that this track is still at it.
    func select(_ track: PlaylistTrack) {
        guard let index = track.playlistIndex else {
            os_log(.error, log: logger, "❌ Queue: track has no playlist index, cannot jump")
            return
        }
        guard index != currentIndex else { return }
        guard checkScope(), rowsAreCurrent, let snapshot else {
            os_log(.info, log: logger, "Queue: the rows are being loaded again, nothing sent")
            if !reloadInFlight && !retryScheduled { reload() }
            return
        }
        guard !selectionInFlight else { return }
        selectionInFlight = true
        let asked = scope()
        send(to: asked.playerID, ["status", index, 1, Self.tags]) { [weak self] result in
            guard let self else { return }
            self.selectionInFlight = false
            guard self.checkScope(), asked.isSameQueue(as: self.scope()),
                  self.rowsAreCurrent, self.snapshot?.id == snapshot.id else { return }
            guard let result else {
                os_log(.error, log: self.logger, "❌ Queue: no answer for the selected row, nothing sent")
                return
            }
            let now = QueueStatus(playerID: asked.playerID, result: result)
            guard now.timestamp == snapshot.status.timestamp, now.trackCount == snapshot.status.trackCount,
                  now.firstRow == track else {
                os_log(.info, log: self.logger, "Queue: row %d is another track now, loading the rows again", index)
                self.rowsAreCurrent = false
                self.reload()
                return
            }
            os_log(.info, log: self.logger, "⏭️ Queue: jumping to track %d (%{public}s)", index, track.title)
            // The server's track change moves the highlight (title, status poll).
            self.send(to: asked.playerID, ["playlist", "index", index]) { _ in }
        }
    }

    // MARK: - Requests

    /// Asks for the current row alone and moves the highlight if the rows are still the queue.
    private func check() {
        guard let snapshot else { return }
        requests += 1
        let request = requests
        newestCheck = request
        checkInFlight = true
        let asked = scope()
        send(to: asked.playerID, ["status", "-", 1, Self.tags]) { [weak self] result in
            guard let self, request == self.newestCheck else { return }
            self.checkInFlight = false
            guard self.checkScope(), asked.isSameQueue(as: self.scope()),
                  self.rowsAreCurrent, self.snapshot?.id == snapshot.id else { return }
            let status = result.map { QueueStatus(playerID: asked.playerID, result: $0) }
            guard let status, let index = status.currentIndex,
                  status.confirms(rows: self.tracks, loadedWith: snapshot.status, highlighted: self.currentIndex) else {
                self.rowsAreCurrent = false
                self.reload()
                return
            }
            if self.currentIndex != index { self.currentIndex = index }
            os_log(.info, log: self.logger, "✅ Queue: unchanged, current=%d", index)
        }
    }

    /// Loads all rows. The newest load wins; its reply is the only one applied.
    private func reload() {
        requests += 1
        let request = requests
        newestReload = request
        reloadInFlight = true
        if !isLoading { isLoading = true }
        let asked = scope()
        // start=0: the rows from index 0 ("-" would start at the current track).
        send(to: asked.playerID, ["status", 0, Self.rowLimit, Self.tags]) { [weak self] result in
            guard let self, request == self.newestReload else { return }
            self.reloadInFlight = false
            self.isLoading = false
            guard asked.isSameQueue(as: self.scope()) else {
                // Asked of another server or player than the one we have now.
                self.dropRows()
                self.reload()
                return
            }
            guard let result else {
                os_log(.error, log: self.logger, "❌ Queue fetch: invalid response, trying again")
                self.rowsAreCurrent = false
                self.retryLater()
                return
            }
            let rows = PlaylistTrack.parseLoop(result["playlist_loop"] as? [[String: Any]] ?? [])
            let status = QueueStatus(playerID: asked.playerID, result: result)
            self.snapshots += 1
            self.snapshot = Snapshot(id: self.snapshots, scope: asked, status: status,
                                     isComplete: status.trackCount == rows.count)
            self.tracks = rows
            self.currentIndex = status.currentIndex ?? 0
            self.rowsAreCurrent = true
            os_log(.info, log: self.logger, "✅ Queue: %d tracks, current=%d", rows.count, self.currentIndex)
            let loaded = self.whenLoaded
            self.whenLoaded = nil
            loaded?()
        }
    }

    private func retryLater() {
        guard isActive, !retryScheduled else { return }
        retryScheduled = true
        schedule(retryDelay) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            guard self.isActive, !self.rowsAreCurrent, !self.reloadInFlight else { return }
            self.reload()
        }
    }

    private func dropRows() {
        snapshot = nil
        rowsAreCurrent = false
        tracks = []
        currentIndex = 0
    }

    /// `reply` gets the `result`, nil when there was no usable answer. On the main thread.
    private func send(to playerID: String, _ command: [Any], reply: @escaping ([String: Any]?) -> Void) {
        let request: [String: Any] = ["id": 1, "method": "slim.request", "params": [playerID, command]]
        runner.sendJSONRPCCommandDirect(request) { response in
            DispatchQueue.main.async { reply(response["result"] as? [String: Any]) }
        }
    }
}
