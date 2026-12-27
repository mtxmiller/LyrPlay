import SwiftUI
import os.log

// MARK: - Favorites folder drill (LMS_StreamTest-5bs)

/// Drill destination for a favorites folder.
///
/// Pushed onto `HomeExtraShelvesView`'s browse cover stack as
/// `BrowseDestination.favoritesFolder` when a folder tile on the Favorites
/// shelf is selected. Fetches the folder's children with the same wire call
/// CarPlay's folder drill uses (`CarPlaySceneDelegate.fetchFavorites(itemID:)`):
/// `["favorites", "items", 0, 100, "item_id:<id>", "want_url:1"]`. Child
/// folders append another `.favoritesFolder` to the same path — recursive,
/// folder-of-folders supported; Menu pops one level natively (pd1 contract).
/// Playable leaves fire the player-targeted `favorites playlist play`.
struct FavoritesFolderView: View {
    /// The folder's favorites `item_id` — a tree position ("3.0"), not a db id.
    let itemID: String
    let coordinator: SlimProtoCoordinator
    @ObservedObject var settings: SettingsManager
    /// The enclosing browse cover's `NavigationStack` path — child-folder
    /// drill appends to it.
    @Binding var path: [BrowseDestination]

    @State private var items: [FavoriteItem] = []
    @State private var isLoading: Bool = true
    @State private var loadFailed: Bool = false
    @State private var fetchToken: Int = 0

    private let logger = OSLog(subsystem: "com.lmsstream", category: "FavoritesFolderView")

    var body: some View {
        TVScreen {
            Group {
                if isLoading {
                    ProgressView()
                        .scaleEffect(2.0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loadFailed {
                    errorState
                } else if items.isEmpty {
                    emptyState
                } else {
                    listView
                }
            }
        }
        // No navigationTitle — same rationale as BuiltinTrackListView: on a
        // tvOS List root it renders as a large title floating over scrolled
        // content. The user just drilled into this folder.
        .task(id: fetchToken) { await fetch() }
    }

    // MARK: - States

    private var errorState: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 96))
                .foregroundStyle(.secondary)
            Text("Couldn't load")
                .font(.largeTitle)
            Button("Retry") { fetchToken += 1 }
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "folder")
                .font(.system(size: 96))
                .foregroundStyle(.secondary)
            Text("Folder is empty")
                .font(.largeTitle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var listView: some View {
        // Identity by array offset (favorite ids are
        // tree positions and aren't guaranteed unique across mixed sources).
        TVList {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Button {
                    if item.isFolder {
                        path.append(.favoritesFolder(itemID: item.id, title: item.name))
                    } else {
                        playFavorite(item)
                    }
                } label: {
                    MediaRow(
                        primary: item.name,
                        // Favorites carry no artist field — `type` is wire
                        // taxonomy ("audio", "playlist", "link"). "audio" on a
                        // song row reads as a bogus artist name, so hide it;
                        // rarer types ("playlist", "link") stay as a useful hint.
                        secondary: (item.isFolder || item.type == "audio") ? nil : item.type,
                        artworkURL: LMSArtworkURL.favoriteIcon(item.icon, settings: settings),
                        placeholderSymbol: item.isFolder ? "folder.fill" : "star.fill"
                    )
                }
                .buttonStyle(.plain)
                .tvListRow()
            }
        }
    }

    // MARK: - Fetch

    @MainActor
    private func fetch() async {
        isLoading = true
        loadFailed = false
        // System-scoped, id-keyed children of this folder. Do NOT pass
        // "feedMode:1" — the OPML shape has no per-item id, which breaks
        // both drill and play.
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", ["favorites", "items", 0, 100, "item_id:\(itemID)", "want_url:1"]]
        ]
        let response = await coordinator.sendJSONRPCCommand(cmd)
        guard let result = response["result"] as? [String: Any] else {
            os_log(.error, log: logger, "❌ Favorites folder %{public}s: invalid response", itemID)
            isLoading = false
            loadFailed = true
            return
        }
        let loop = result["loop_loop"] as? [[String: Any]] ?? []
        // Folders retained — their rows drill another level.
        items = FavoriteItem.parseLoop(loop)
        isLoading = false
        os_log(.info, log: logger, "✅ Favorites folder %{public}s: %d items", itemID, items.count)
    }

    // MARK: - Tap-to-play

    private func playFavorite(_ item: FavoriteItem) {
        os_log(.info, log: logger, "▶️ Play favorite from folder: %{public}s", item.name)
        let cmd: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": [ControlledPlayer.shared.targetID, ["favorites", "playlist", "play", "item_id:\(item.id)"]]
        ]
        coordinator.sendJSONRPCCommandDirect(cmd) { _ in }
    }
}
