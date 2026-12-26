import SwiftUI

/// Alphabetical artist list — used by the Library tab's fallback path
/// (Material absent). Tap an artist → push `ArtistDetailView`, which wraps
/// `AlbumListView(sort: .byArtist)` and lists that artist's albums.
///
/// Fetches `["artists", start, 200, "tags:s"]` (the `s` tag adds sortable_name
/// which the server uses for proper alpha ordering across "The X" variants).
/// Pages in 200 at a time as the user scrolls near the end, up to the
/// server's `count` (bd zxy7 — the full list is reachable from the Material
/// shelves screen's Browse row now, so it must not stop at 200).
struct ArtistListView: View {
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager

    @StateObject private var list: PagedList<Artist>
    @State private var selectedArtist: Artist? = nil

    init(coordinator: SlimProtoCoordinator, settings: SettingsManager) {
        self.coordinator = coordinator
        self.settings = settings
        // tags:s adds sortable_name — server-side LMS uses it for alpha sort
        // (handles "The Beatles" → "Beatles" correctly).
        _list = StateObject(wrappedValue: PagedList(
            runner: coordinator, command: ["artists"], filters: ["tags:s"], loopKey: "artists_loop", pageSize: 200
        ) { rows, _ in Artist.parseLoop(rows) })
    }

    var body: some View {
        PagedListContent(list: list) {
            emptyState
        } rows: {
            listView
        }
        // No navigationTitle — on a tvOS List root it renders as a large
        // title floating over the scrolled rows (same as BuiltinTrackListView).
        .navigationDestination(item: $selectedArtist) { artist in
            ArtistDetailView(
                artist: artist,
                coordinator: coordinator,
                settings: settings
            )
        }
    }

    // MARK: - States

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.fill")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("No artists")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Add music to your LMS library to see it here.")
                .font(.body)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var listView: some View {
        TVList {
            ForEach(Array(list.items.enumerated()), id: \.element.id) { index, artist in
                Button {
                    selectedArtist = artist
                } label: {
                    MediaRow(
                        primary: artist.name,
                        secondary: nil,
                        artworkURL: LMSArtworkURL.maiArtist(id: artist.id, settings: settings),
                        placeholderSymbol: "person.fill"
                    )
                }
                .buttonStyle(.plain)
                .tvListRow()
                .onAppear { list.loadMoreIfNeeded(at: index) }
            }
            PagedListMoreRow(list: list)
        }
    }
}
