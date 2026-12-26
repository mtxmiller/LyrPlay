import SwiftUI
import os.log

/// Drill destination for built-in albums and playlists (round-4 `ejc` fix).
///
/// Renders the tracks of a library album (`["titles", 0, N, "album_id:X",
/// "tags:daltcj"]` — CarPlay `:2235` pattern) or a saved playlist
/// (`["playlists", "tracks", 0, N, "playlist_id:X", "tags:dalcj"]` — CarPlay
/// `:755` pattern). Select on a track plays from that index with one atomic
/// JSON-RPC (`Source.playCommand`); no two-command race.
///
/// Reached from three different push mechanisms (the same view, different
/// hosts):
/// - `HomeExtraShelvesView` plugin-browse cover → `BrowseDestination.albumTracks`
///   / `.playlistTracks` element on `jivePath`.
/// - `AlbumListView` row Select → local `NavigationLink(value: album)` push,
///   resolved by AlbumListView's own `.navigationDestination(item:)`.
/// - `PlaylistsView` row Select → same pattern with `playlist`.
///
/// Each track row has a context menu: "Play from here" (the default tap) and
/// "Add to Queue" (this track only). The parent album / playlist tile's own
/// context menu is where "Play all" / "Add all" live — not here. The user
/// already drilled in; the actions at this level are per-track.
struct BuiltinTrackListView: View {

    /// What we're showing tracks for. The two cases use different JSON-RPC
    /// queries (`titles album_id:` vs `playlists tracks playlist_id:`) and
    /// different `playlistcontrol` keys.
    enum Source: Hashable, Identifiable {
        case album(id: String, title: String)
        case playlist(id: String, title: String)

        var title: String {
            switch self {
            case .album(_, let t), .playlist(_, let t): return t
            }
        }

        /// Param key used by `playlistcontrol cmd:load` for this source.
        var idParam: String {
            switch self {
            case .album(let id, _): return "album_id:\(id)"
            case .playlist(let id, _): return "playlist_id:\(id)"
            }
        }

        /// Replaces the queue and starts at `index` of the list shown. That
        /// list is the whole library's, but `playlistcontrol` leaves out what
        /// the player's virtual library hides, which moves every later song.
        /// `library_id:-1` (all) turns that off for an album; for a playlist
        /// only `loadtracks` does.
        func playCommand(at index: Int) -> [Any] {
            switch self {
            case .album: return ["playlistcontrol", "cmd:load", idParam, "play_index:\(index)", "library_id:-1"]
            case .playlist(let id, _): return ["playlist", "loadtracks", "playlist.id=\(id)", "", "", index]
            }
        }

        /// Identifiable conformance — required for `.fullScreenCover(item:)`
        /// presentation in SearchView. Synthesized from kind + id.
        var id: String {
            switch self {
            case .album(let aid, _): return "album:\(aid)"
            case .playlist(let pid, _): return "playlist:\(pid)"
            }
        }
    }

    /// Local minimal track model. We deliberately do NOT round-trip through
    /// `PlaylistTrack.parseLoop` (Codable + JSONSerialization re-encode) — that
    /// path failed at runtime on `titles_loop` responses (all 10 tracks dropped
    /// with `DecodingError.dataCorrupted`, despite the same data decoding fine
    /// in isolation). Manual dict reads are simpler, bypass whatever the
    /// decoder didn't like, and we only need a handful of fields for display
    /// and play-from-here.
    struct Track {
        /// Position in the album or playlist: the row's identity (a playlist
        /// can hold the same song twice) and the `play_index` it plays from.
        let index: Int
        let id: String
        let title: String
        let artist: String?
        let album: String?
        let coverID: String?
    }

    let source: Source
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager

    @StateObject private var list: PagedList<Track>

    private let logger = OSLog(subsystem: "com.lmsstream", category: "BuiltinTrackListView")

    init(source: Source, coordinator: SlimProtoCoordinator, settings: SettingsManager) {
        self.source = source
        self.coordinator = coordinator
        self.settings = settings
        _list = StateObject(wrappedValue: Self.trackList(source: source, runner: coordinator))
    }

    var body: some View {
        TVScreen {
            PagedListContent(list: list) {
                emptyState
            } rows: {
                listView
            }
        }
        // No navigationTitle — on a tvOS List root it renders as a large
        // title floating over the scrolled content (5cecb18 dropped the
        // same pattern from Settings; the user reported the same
        // overlap-with-track-name issue here in build 12 QA). The user
        // just drilled into this album/playlist and knows where they are.
    }

    // MARK: - States

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "tray")
                .font(.system(size: 96))
                .foregroundStyle(.secondary)
            Text("No tracks")
                .font(.largeTitle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var listView: some View {
        TVList {
            ForEach(Array(list.items.enumerated()), id: \.element.index) { row, track in
                Button {
                    playFromHere(track: track)
                } label: {
                    MediaRow(
                        primary: track.title,
                        secondary: rowSecondary(for: track),
                        artworkURL: LMSArtworkURL.cover(
                            coverID: track.coverID,
                            fallbackID: track.id,
                            settings: settings
                        ),
                        placeholderSymbol: "music.note"
                    )
                }
                .buttonStyle(.plain)
                .contextMenu { trackContextMenu(for: track) }
                .tvListRow()
                .onAppear { list.loadMoreIfNeeded(at: row) }
            }
            PagedListMoreRow(list: list)
        }
    }

    @ViewBuilder
    private func trackContextMenu(for track: Track) -> some View {
        Button {
            playSingleTrack(track: track)
        } label: {
            Label("Play This Track", systemImage: "play.fill")
        }
        Button {
            addToQueue(track: track)
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }
    }

    /// "Artist • Album" if both present and the album name differs from the
    /// source title (avoid "Track 1 — Artist • Album Name" when the user is
    /// already on the Album Name screen). Falls back gracefully.
    private func rowSecondary(for track: Track) -> String? {
        let artist = track.artist
        let album = track.album
        let sourceTitle = source.title
        switch (artist, album) {
        case let (a?, b?) where b != sourceTitle: return "\(a) • \(b)"
        case let (a?, _): return a
        case let (nil, b?) where b != sourceTitle: return b
        default: return nil
        }
    }

    // MARK: - Fetch

    static let albumTags = "tags:daltcj"
    static let playlistTags = "tags:dalcj"

    static func trackList(source: Source, runner: any SlimProtoJSONRPCRunner) -> PagedList<Track> {
        let command: [Any]
        let filters: [String]
        let loopKey: String
        switch source {
        case .album:
            // `titles album_id:X tags:daltcj sort:tracknum` — CarPlay :2235
            // shape plus the explicit sort. Tags d=duration, a=artist,
            // l=album, t=trackNumber, c=coverid (one id for all tracks that
            // share a cover; uppercase C is compilation), j=coverart.
            //
            // `sort:tracknum` is critical: the row's position drives the
            // `play_index:` we send on tap (play-from-here), and the server's
            // `playlistcontrol cmd:load album_id:X play_index:N` loads the
            // album in canonical tracknum order. If our display order
            // differed from the load order (e.g. server returning alphabetical
            // by default on some albums), the wrong track played — verified
            // on hardware 2026-05-23 with "Ultrasonic Studios 1972".
            command = ["titles"]
            filters = [source.idParam, albumTags, "sort:tracknum"]
            loopKey = "titles_loop"
        case .playlist:
            // `playlists tracks playlist_id:X tags:dalcj` — CarPlay :755.
            command = ["playlists", "tracks"]
            filters = [source.idParam, playlistTags]
            loopKey = "playlisttracks_loop"
        }
        return PagedList(runner: runner, command: command, filters: filters, loopKey: loopKey, pageSize: 500) { rows, start in
            rows.enumerated().compactMap { parseTrack($1, index: start + $0) }
        }
    }

    /// Manual dict → `Track` parse. Handles LMS's mixed Int/String id form.
    /// Drops items missing `id` or `title`.
    static func parseTrack(_ raw: [String: Any], index: Int) -> Track? {
        let id: String
        if let s = raw["id"] as? String { id = s }
        else if let n = raw["id"] as? Int { id = String(n) }
        else if let n = raw["id"] as? NSNumber { id = n.stringValue }
        else { return nil }

        guard let title = raw["title"] as? String, !title.isEmpty else { return nil }

        return Track(
            index: index,
            id: id,
            title: title,
            artist: (raw["artist"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            album: (raw["album"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            coverID: (raw["coverid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    // MARK: - Tap-to-play (play-from-here, atomic)

    /// Load the album or playlist and start at the tapped track in one shot.
    private func playFromHere(track: Track) {
        os_log(.info, log: logger, "▶️ Play from here: %{public}s [%d]", track.title, track.index)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [
                ControlledPlayer.shared.targetID,
                source.playCommand(at: track.index)
            ]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in }
    }

    /// Replace the queue with just this one track. Distinct from the tap
    /// behavior (which loads the whole album / playlist from this index).
    /// The use case is plugins like "Don't Stop The Music" or LMS's Random
    /// Mix — they auto-queue follow-on tracks only when the current queue
    /// is short, so a single-track load lets the plugin take over. Without
    /// this, tapping a track loads the whole album / playlist and DSTM has
    /// no room to insert.
    private func playSingleTrack(track: Track) {
        os_log(.info, log: logger, "▶️ Play single track: %{public}s (id=%{public}s)", track.title, track.id)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [
                ControlledPlayer.shared.targetID,
                ["playlistcontrol", "cmd:load", "track_id:\(track.id)"]
            ]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in }
    }

    /// Append this single track to the current queue.
    private func addToQueue(track: Track) {
        os_log(.info, log: logger, "➕ Add to queue: %{public}s", track.title)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [
                ControlledPlayer.shared.targetID,
                ["playlistcontrol", "cmd:add", "track_id:\(track.id)"]
            ]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in }
    }
}
