import SwiftUI
import os.log

/// Library tab → Playlists sub-view.
///
/// Fetches `["playlists", start, 200, "tags:su"]` (tags s=name, u=url), a page at a
/// time as the user scrolls near the end.
///
/// Tap loads + plays the playlist via `playlistcontrol cmd:load playlist_id:N` (CarPlay
/// pattern at CarPlaySceneDelegate.swift:338). User stays on Library per D6.
struct PlaylistsView: View {
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager

    @StateObject private var list: PagedList<Playlist>
    /// E1 revised: Select drills into the playlist's tracks. Stored as
    /// `BuiltinTrackListView.Source` so the destination view receives it
    /// directly; .album case is unused here, harmless.
    @State private var selectedDrill: BuiltinTrackListView.Source? = nil

    private let logger = OSLog(subsystem: "com.lmsstream", category: "PlaylistsView")

    init(coordinator: SlimProtoCoordinator, settings: SettingsManager) {
        self.coordinator = coordinator
        self.settings = settings
        _list = StateObject(wrappedValue: PagedList(
            runner: coordinator, command: ["playlists"], filters: ["tags:su"], loopKey: "playlists_loop", pageSize: 200
        ) { rows, _ in Playlist.parseLoop(rows) })
    }

    var body: some View {
        PagedListContent(list: list) {
            emptyState
        } rows: {
            listView
        }
        .navigationDestination(item: $selectedDrill) { source in
            BuiltinTrackListView(
                source: source,
                coordinator: coordinator,
                settings: settings
            )
        }
    }

    // MARK: - States

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note.list")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("No playlists")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Create playlists in LMS Material to see them here.")
                .font(.body)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var listView: some View {
        // Identity by playlist.id: stable, no dupes possible (LMS playlist names are unique).
        TVList {
            ForEach(Array(list.items.enumerated()), id: \.element.id) { index, playlist in
                Button {
                    // E1 revised: Select drills into the playlist's tracks
                    // so the user can start from a song.
                    selectedDrill = .playlist(id: playlistDrillID(playlist), title: playlist.name)
                } label: {
                    MediaRow(
                        primary: playlist.name,
                        secondary: secondaryText(for: playlist),
                        artworkURL: LMSArtworkURL.materialPlaylist(name: playlist.name, settings: settings),
                        placeholderSymbol: "music.note.list"
                    )
                }
                .buttonStyle(.plain)
                .contextMenu { playlistContextMenu(for: playlist) }
                .tvListRow()
                .onAppear { list.loadMoreIfNeeded(at: index) }
            }
            PagedListMoreRow(list: list)
        }
    }

    /// Press-and-hold menu — Play all / Add all. The default tap drills.
    @ViewBuilder
    private func playlistContextMenu(for playlist: Playlist) -> some View {
        Button {
            playPlaylist(playlist)
        } label: {
            Label("Play All", systemImage: "play.fill")
        }
        Button {
            addPlaylist(playlist)
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }
    }

    /// Numeric playlist_id when LMS gave one; falls back to id. Mirrors the
    /// existing `playPlaylist` resolution.
    private func playlistDrillID(_ playlist: Playlist) -> String {
        playlist.originalNumericId.map(String.init) ?? playlist.id
    }

    private func secondaryText(for playlist: Playlist) -> String? {
        let display = playlist.trackCountDisplay
        return display.isEmpty ? nil : display
    }

    // MARK: - Whole-playlist actions (press-and-hold menu only)

    private func playPlaylist(_ playlist: Playlist) {
        let playlistID = playlistDrillID(playlist)
        os_log(.info, log: logger, "▶️ Play playlist (Play All): %{public}s (id=%{public}s)", playlist.name, playlistID)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [ControlledPlayer.shared.targetID, ["playlistcontrol", "cmd:load", "playlist_id:\(playlistID)"]]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in }
    }

    private func addPlaylist(_ playlist: Playlist) {
        let playlistID = playlistDrillID(playlist)
        os_log(.info, log: logger, "➕ Add playlist: %{public}s (id=%{public}s)", playlist.name, playlistID)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [ControlledPlayer.shared.targetID, ["playlistcontrol", "cmd:add", "playlist_id:\(playlistID)"]]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in }
    }
}
