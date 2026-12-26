import SwiftUI

struct QueueView: View {
    @ObservedObject var nowPlaying: NowPlayingManager
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager
    let accentColor: Color
    /// Queue of the chosen player (bd 9dtq): this Apple TV or another one.
    @ObservedObject var controlled: ControlledPlayer = .shared

    @StateObject private var model: QueueModel
    /// The model's current index as view state. The rows read it through a
    /// binding and the list is not evaluated again for it (`QueueList`): only a
    /// binding to @State reaches the rows then, one into the model does not.
    @State private var highlightedIndex: Int = 0
    @State private var scrollWorkItem: DispatchWorkItem?

    init(nowPlaying: NowPlayingManager, coordinator: SlimProtoCoordinator, settings: SettingsManager, accentColor: Color) {
        self.nowPlaying = nowPlaying
        self.coordinator = coordinator
        self.settings = settings
        self.accentColor = accentColor
        // Read when a request is sent and again when its reply arrives.
        _model = StateObject(wrappedValue: QueueModel(runner: coordinator) {
            QueueScope(server: settings.buildURLString(path: ""),
                       identity: coordinator.verifiedServerIdentity,
                       playerID: ControlledPlayer.shared.targetID)
        })
    }

    var body: some View {
        TVScreen(artwork: controlled.isRemote ? controlled.artwork : nowPlaying.currentArtwork) {
            ScrollViewReader { proxy in
                QueueList(
                    tracks: model.tracks,
                    currentIndex: $highlightedIndex,
                    showsEmptyState: model.tracks.isEmpty && !model.isLoading,
                    accentColor: accentColor,
                    serverURL: settings.buildURLString(path: ""),
                    artworkURL: artworkURL(for:),
                    onSelect: model.select
                )
                .equatable()
                // Dimmed while the rows are being loaded again: selecting one does nothing then.
                .opacity(model.rowsAreCurrent || model.tracks.isEmpty ? 1 : 0.5)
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
                    model.start {
                        scrollToCurrent(proxy: proxy, animated: false)
                    }
                }
                .onDisappear { model.stop() }
                .onReceive(model.$currentIndex) { index in
                    if highlightedIndex != index { highlightedIndex = index }
                }
                .onChange(of: nowPlaying.currentTrackTitle) { _, _ in
                    // Move the indicator on a track change, but don't yank scroll
                    // away from a user who is browsing past rows.
                    guard !controlled.isRemote else { return }
                    model.trackMayHaveChanged()
                }
                // Another player: its polled status says when the track moves.
                .onChange(of: controlled.status?.title) { _, _ in
                    guard controlled.isRemote else { return }
                    model.trackMayHaveChanged()
                }
                // The queue itself, from the status polls that already run: an
                // edit from another controller changes no title.
                .onReceive(controlled.queuePolled) { model.queueSeen($0) }
                .onReceive(NotificationCenter.default.publisher(for: .lmsPlayerStatusPolled)) { note in
                    guard !controlled.isRemote, let result = note.userInfo?["result"] as? [String: Any] else { return }
                    model.queueSeen(QueueStamp(playerID: settings.playerMACAddress, result: result))
                }
                .onChange(of: settings.buildURLString(path: "")) { _, _ in model.checkScope() }
                .onChange(of: controlled.targetID) { _, _ in model.checkScope() }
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
        guard let target = model.tracks.firstIndex(where: { $0.playlistIndex == model.currentIndex }) else { return }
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
