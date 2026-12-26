import SwiftUI

/// Alphabetical genre list — used by the Library tab's fallback path
/// (Material absent). Tap a genre → push `AlbumListView(sort: .byGenre)`
/// which lists albums tagged with that genre.
///
/// Pages in 200 at a time as the user scrolls near the end.
struct GenreListView: View {
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager

    @StateObject private var list: PagedList<Genre>
    @State private var selectedGenre: Genre? = nil

    init(coordinator: SlimProtoCoordinator, settings: SettingsManager) {
        self.coordinator = coordinator
        self.settings = settings
        _list = StateObject(wrappedValue: PagedList(
            runner: coordinator, command: ["genres"], loopKey: "genres_loop", pageSize: 200
        ) { rows, _ in Genre.parseLoop(rows) })
    }

    var body: some View {
        PagedListContent(list: list) {
            emptyState
        } rows: {
            listView
        }
        // No navigationTitle — on a tvOS List root it renders as a large
        // title floating over the scrolled rows (same as BuiltinTrackListView).
        .navigationDestination(item: $selectedGenre) { genre in
            AlbumListView(
                coordinator: coordinator,
                settings: settings,
                sort: .byGenre(id: genre.id, name: genre.name)
            )
        }
    }

    // MARK: - States

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("No genres")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var listView: some View {
        TVList {
            ForEach(Array(list.items.enumerated()), id: \.element.id) { index, genre in
                Button {
                    selectedGenre = genre
                } label: {
                    MediaRow(
                        primary: genre.name,
                        secondary: nil,
                        artworkURL: nil,
                        placeholderSymbol: "music.note"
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
