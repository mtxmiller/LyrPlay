import SwiftUI
import os.log

struct QueueView: View {
    @ObservedObject var nowPlaying: NowPlayingManager
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager
    let accentColor: Color
    /// Queue of the chosen player (bd 9dtq): this Apple TV or another one.
    @ObservedObject var controlled: ControlledPlayer = .shared

    @State private var tracks: [PlaylistTrack] = []
    @State private var currentIndex: Int = 0
    @State private var isLoading: Bool = false
    @State private var scrollWorkItem: DispatchWorkItem?
    /// The status reply `tracks` came with, nil until the first one.
    @State private var loadedStatus: QueueStatus?
    /// Requests are numbered so a late reply can't replace a newer one.
    @State private var lastRequest = 0
    @State private var lastApplied = 0

    private let logger = OSLog(subsystem: "com.lmsstream", category: "QueueView")

    var body: some View {
        TVScreen(artwork: controlled.isRemote ? controlled.artwork : nowPlaying.currentArtwork) {
            ScrollViewReader { proxy in
                QueueList(
                    tracks: tracks,
                    currentIndex: $currentIndex,
                    showsEmptyState: tracks.isEmpty && !isLoading,
                    accentColor: accentColor,
                    serverURL: settings.buildURLString(path: ""),
                    artworkURL: artworkURL(for:),
                    onSelect: jumpToTrack
                )
                .equatable()
                // No navigationTitle — on a tvOS List root it renders as a large
                // title floating over the scrolled content (same pattern that
                // dropped the "Settings" title in 5cecb18). The user opened
                // this view via the Up Next button on NowPlayingView and
                // already knows where they are.
                // Queue is presented via .fullScreenCover from NowPlayingView, so its
                // responder chain is rooted at the cover (NOT the TabView). ContentView's
                // TabView-level .onPlayPauseCommand never sees presses from inside the
                // cover. Local handler restores resume-from-paused here. See ContentView
                // for the tvOS-asymmetric-MPRC explanation.
                .onPlayPauseCommand {
                    if controlled.isRemote {
                        controlled.togglePlayPause()
                    } else {
                        coordinator.toggleLockScreenPlayPause()
                    }
                }
                .onAppear {
                    fetchPlaylist {
                        scrollToCurrent(proxy: proxy, animated: false)
                    }
                }
                .onChange(of: nowPlaying.currentTrackTitle) { _, _ in
                    // Refresh contents + indicator on track change, but don't yank scroll
                    // away from a user who is browsing past rows. Indicator moves on its own.
                    guard !controlled.isRemote else { return }
                    refreshAfterTrackChange()
                }
                // Another player: its polled status says when the track moves.
                .onChange(of: controlled.status?.title) { _, _ in
                    guard controlled.isRemote else { return }
                    refreshAfterTrackChange()
                }
            }
        }
    }

    // MARK: - Artwork URL

    private func artworkURL(for track: PlaylistTrack) -> URL? {
        // Remote/plugin tracks (Bandcamp, radio) carry the real cover in
        // `artwork_url`; their synthetic negative `coverid` only resolves to
        // the LMS placeholder on /music/<id>/cover. `absoluteServerURL`
        // resolves the (already percent-encoded) `/imageproxy/…` path via
        // URL(string:) without re-encoding — the same resolver `JiveItem`
        // uses, which is why Library shelves render plugin art correctly.
        if let remote = track.remoteArtworkURL {
            return settings.absoluteServerURL(remote)
        }
        return LMSArtworkURL.cover(coverID: track.artworkURL, fallbackID: track.id, settings: settings)
    }

    // MARK: - Auto-scroll

    private func scrollToCurrent(proxy: ScrollViewProxy, animated: Bool) {
        // Find the array offset whose track matches the server's current playlist index.
        // Direct use of currentIndex would be wrong if parseLoop skipped any entries.
        guard let target = tracks.firstIndex(where: { $0.playlistIndex == currentIndex }) else { return }
        // Cancel any in-flight scroll so rapid re-appears don't stack scroll closures.
        scrollWorkItem?.cancel()
        let work = DispatchWorkItem {
            if animated {
                withAnimation { proxy.scrollTo(target, anchor: .center) }
            } else {
                proxy.scrollTo(target, anchor: .center)
            }
        }
        scrollWorkItem = work
        // Defer a tick to give List rows time to mount before scrolling.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    // MARK: - Fetch

    /// Usually only the highlight moves on a track change, so ask for the
    /// current row alone. All rows (hundreds of KB for a long queue) are loaded
    /// again only when they may no longer be the server's.
    private func refreshAfterTrackChange() {
        guard loadedStatus != nil, !tracks.isEmpty else {
            fetchPlaylist()
            return
        }
        lastRequest += 1
        let request = lastRequest
        let playerID = ControlledPlayer.shared.targetID
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            // Same tags as the full list: the row is compared with the loaded one.
            "params": [playerID, ["status", "-", 1, "tags:dalcK"]]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { response in
            DispatchQueue.main.async {
                guard request > lastApplied else { return }
                guard let result = response["result"] as? [String: Any] else {
                    os_log(.error, log: logger, "❌ Queue status: invalid response (keep prior list)")
                    return
                }
                let status = QueueStatus(playerID: playerID, result: result)
                guard let index = status.currentIndex,
                      status.confirms(rows: tracks, loadedWith: loadedStatus, highlighted: currentIndex) else {
                    fetchPlaylist()
                    return
                }
                lastApplied = request
                currentIndex = index
                os_log(.info, log: logger, "✅ Queue: unchanged, current=%d", index)
            }
        }
    }

    private func fetchPlaylist(completion: (() -> Void)? = nil) {
        isLoading = true
        lastRequest += 1
        let request = lastRequest
        let playerID = ControlledPlayer.shared.targetID
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            // start=0 returns the full playlist from index 0 so array index aligns with playlist_cur_index.
            // Using "-" as start returns tracks from the current track forward, which would offset all indices.
            // tags: d=duration, a=artist, l=album, c=coverid (lowercase — uppercase C silently
            // returns nothing), K=artwork_url (the real cover for remote/plugin tracks).
            "params": [playerID, ["status", 0, 9999, "tags:dalcK"]]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { response in
            DispatchQueue.main.async {
                isLoading = false
                guard let result = response["result"] as? [String: Any] else {
                    os_log(.error, log: logger, "❌ Queue fetch: invalid response (keep prior list)")
                    completion?()
                    return
                }
                guard request > lastApplied else {
                    completion?()
                    return
                }
                lastApplied = request

                if let loop = result["playlist_loop"] as? [[String: Any]] {
                    tracks = PlaylistTrack.parseLoop(loop)
                } else {
                    tracks = []
                }

                let status = QueueStatus(playerID: playerID, result: result)
                loadedStatus = status
                currentIndex = status.currentIndex ?? 0

                os_log(.info, log: logger, "✅ Queue: %d tracks, current=%d", tracks.count, currentIndex)
                completion?()
            }
        }
    }

    // MARK: - Tap-to-jump

    private func jumpToTrack(_ track: PlaylistTrack) {
        guard let index = track.playlistIndex else {
            os_log(.error, log: logger, "❌ Queue: track has no playlist index, cannot jump")
            return
        }
        guard index != currentIndex else { return }

        os_log(.info, log: logger, "⏭️ Queue: jumping to track %d (%{public}s)", index, track.title)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [ControlledPlayer.shared.targetID, ["playlist", "index", index]]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in
            // Server broadcasts track-change; .onChange(currentTrackTitle) refetches and re-scrolls.
        }
    }
}

// MARK: - List

/// The rows, apart from QueueView and Equatable: the status of another player
/// publishes every second, and evaluating thousands of rows blocks the main thread.
/// Only the row bodies read `currentIndex`, so a song change updates the rows on
/// screen and not the whole list; that is also why `==` leaves it out.
private struct QueueList: View, Equatable {
    let tracks: [PlaylistTrack]
    @Binding var currentIndex: Int
    let showsEmptyState: Bool
    let accentColor: Color
    /// The server the artwork URLs point at. Only compared, `artworkURL` uses it.
    let serverURL: String
    let artworkURL: (PlaylistTrack) -> URL?
    let onSelect: (PlaylistTrack) -> Void

    static func == (lhs: QueueList, rhs: QueueList) -> Bool {
        lhs.showsEmptyState == rhs.showsEmptyState
            && lhs.accentColor == rhs.accentColor
            && lhs.serverURL == rhs.serverURL
            && lhs.tracks == rhs.tracks
    }

    var body: some View {
        TVList {
            if showsEmptyState {
                emptyState
                    .tvListRow()
            } else {
                // Identity by array offset (not track.id): LMS playlists may contain
                // the same track at multiple positions, which would collide on .id.
                // Highlight by playlistIndex (server's absolute position): if parseLoop
                // skips a malformed entry, array offsets diverge from server indices.
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    Button {
                        onSelect(track)
                    } label: {
                        QueueRow(
                            track: track,
                            currentIndex: $currentIndex,
                            accentColor: accentColor,
                            artworkURL: artworkURL(track)
                        )
                    }
                    .buttonStyle(.plain)
                    .id(index)
                    .tvListRow()
                }
            }
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note.list")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("Queue is empty")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 400)
    }
}

// MARK: - Queue status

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
        // LMS sends these as numbers or as strings.
        func number(_ key: String) -> Double? {
            (result[key] as? Double) ?? (result[key] as? String).flatMap(Double.init)
        }
        self.playerID = playerID
        timestamp = number("playlist_timestamp")
        trackCount = number("playlist_tracks").flatMap { Int(exactly: $0) }
        currentIndex = number("playlist_cur_index").flatMap { Int(exactly: $0) }
        isShuffled = number("playlist shuffle") != 0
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
        // A skip past the end can reshuffle the queue without a new timestamp
        // (playlistJumpCommand with reshuffleOnRepeat).
        if isShuffled && currentIndex < highlighted { return false }
        // New radio titles and redirected streams don't change the timestamp either.
        return firstRow == rows[currentIndex] && firstRow?.playlistIndex == currentIndex
    }
}

// MARK: - Row

private struct QueueRow: View {
    let track: PlaylistTrack
    @Binding var currentIndex: Int
    let accentColor: Color
    let artworkURL: URL?

    private var isCurrent: Bool { track.playlistIndex == currentIndex }

    var body: some View {
        MediaRow(
            primary: track.title,
            secondary: track.artist,
            artworkURL: artworkURL,
            isHighlighted: isCurrent,
            accentColor: accentColor,
            trailing: { trailing }
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if isCurrent { parts.append("Now playing") }
        parts.append(track.title)
        if let artist = track.artist { parts.append(artist) }
        if let dur = track.duration, dur > 0 { parts.append(formatTime(dur)) }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var trailing: some View {
        if isCurrent {
            Image(systemName: "speaker.wave.2.fill")
                .font(.title3)
                .foregroundStyle(accentColor)
        } else if let dur = track.duration, dur > 0 {
            Text(formatTime(dur))
                .font(.system(size: 26, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        } else {
            EmptyView()
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let mm = total / 60
        let ss = total % 60
        return String(format: "%d:%02d", mm, ss)
    }
}
