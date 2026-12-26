import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// The library lists: a failed request is not an empty library, long lists
/// load to the end, and a playlist may hold the same song twice.
@MainActor
struct PagedListTests {

    /// An LMS with `rows` in its list; `failing` drops every request.
    private final class ListServer: SlimProtoJSONRPCRunner {
        let loopKey: String
        var rows: [[String: Any]]
        var failing = false
        private(set) var starts: [Int] = []

        init(loopKey: String, rows: [[String: Any]]) {
            self.loopKey = loopKey
            self.rows = rows
        }

        func sendJSONRPCCommandDirect(_ jsonRPC: [String: Any], completion: @escaping ([String: Any]) -> Void) {
            let command = (jsonRPC["params"] as? [Any])?.last as? [Any] ?? []
            let numbers = command.compactMap { $0 as? Int }
            starts.append(numbers[0])
            guard !failing else { return completion([:]) }
            let page = numbers[0] < rows.count ? Array(rows.dropFirst(numbers[0]).prefix(numbers[1])) : Array(rows.prefix(1))
            completion(["result": ["count": rows.count, loopKey: page]])
        }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Scrolls to the last row until no more rows come.
    private func scrollToEnd<Item>(_ list: PagedList<Item>) async {
        var before = -1
        while list.items.count > before {
            before = list.items.count
            list.loadMoreIfNeeded(at: before - 1)
            await drainMainQueue()
        }
    }

    private func genres(_ server: ListServer) -> PagedList<Genre> {
        PagedList(runner: server, command: ["genres"], loopKey: "genres_loop", pageSize: 200) { rows, _ in Genre.parseLoop(rows) }
    }

    @Test func aFailedRequestCanBeRetriedAndIsNotAnEmptyList() async {
        let server = ListServer(loopKey: "genres_loop", rows: [["id": 1, "genre": "Jazz"]])
        server.failing = true
        let list = genres(server)
        list.loadFirstPage()
        await drainMainQueue()
        #expect(list.failed)
        #expect(!list.hasFetched)

        server.failing = false
        list.loadFirstPage()
        await drainMainQueue()
        #expect(!list.failed)
        #expect(list.items.map(\.name) == ["Jazz"])
    }

    /// One row without a name is skipped: the next page still starts where
    /// the server's rows ended, and the list does not stop early.
    @Test func everyRowIsReachedByScrolling() async {
        var rows: [[String: Any]] = (0..<450).map { ["id": $0, "genre": "Genre \($0)"] }
        rows[5] = ["id": 5]
        let server = ListServer(loopKey: "genres_loop", rows: rows)
        let list = genres(server)
        list.loadFirstPage()
        await drainMainQueue()
        list.loadMoreIfNeeded(at: 0)
        #expect(server.starts == [0], "the next page waits until the end is near")

        await scrollToEnd(list)
        #expect(server.starts == [0, 200, 400])
        #expect(list.items.map(\.id) == rows.indices.filter { $0 != 5 }.map(String.init))
    }

    /// The user may already be at the end: no row appears any more, so only
    /// the last row can tell that songs are missing and ask for them.
    @Test func aFailedLaterPageKeepsTheRowsAndOffersRetry() async {
        let server = ListServer(loopKey: "genres_loop", rows: (0..<250).map { ["id": $0, "genre": "Genre \($0)"] })
        let list = genres(server)
        list.loadFirstPage()
        await drainMainQueue()
        #expect(list.hasMore && !list.failed, "the last row shows loading")
        server.failing = true
        list.loadMoreIfNeeded(at: 199)
        await drainMainQueue()
        #expect(list.items.count == 200)
        #expect(list.hasMore && list.failed, "the last row does not offer Retry")

        server.failing = false
        list.loadNextPage()
        await drainMainQueue()
        #expect(list.items.count == 250)
        #expect(!list.hasMore && !list.failed)
    }

    /// LMS answers a start past the end with the list's first row.
    @Test func aPlaylistThatGotShorterEndsWhereItWas() async {
        let song: [String: Any] = ["id": 1, "title": "Song"]
        let server = ListServer(loopKey: "playlisttracks_loop", rows: Array(repeating: song, count: 700))
        let list = BuiltinTrackListView.trackList(source: .playlist(id: "7", title: "Mix"), runner: server)
        list.loadFirstPage()
        await drainMainQueue()
        server.rows = Array(repeating: song, count: 400)
        await scrollToEnd(list)
        #expect(list.items.count == 500)
        #expect(!list.hasMore)
    }

    /// The row's identity is its place in the playlist, which is also what
    /// `play_index` needs: on a later page and after a skipped row too.
    @Test func playlistRowsAreIdentifiedByTheirPlace() async {
        var rows: [[String: Any]] = (0..<700).map { ["id": $0, "title": "Song \($0)"] }
        rows[3] = rows[1]          // the same song twice
        rows[600] = rows[1]        // and again on the second page
        rows[10] = ["id": 10]      // no title: skipped
        let server = ListServer(loopKey: "playlisttracks_loop", rows: rows)
        let list = BuiltinTrackListView.trackList(source: .playlist(id: "7", title: "Mix"), runner: server)
        list.loadFirstPage()
        await drainMainQueue()
        await scrollToEnd(list)
        #expect(list.items.map(\.index) == rows.indices.filter { $0 != 10 })
        #expect(list.items.filter { $0.id == "1" }.map(\.index) == [1, 3, 600])
    }

    /// The list shows songs the player's virtual library hides, so the queue
    /// must be loaded with them: `play_index` counts them.
    @Test func aSongIsPlayedFromTheWholeAlbumOrPlaylist() {
        let album = BuiltinTrackListView.Source.album(id: "5", title: "").playCommand(at: 3)
        #expect(album as NSArray == ["playlistcontrol", "cmd:load", "album_id:5", "play_index:3", "library_id:-1"] as NSArray)
        let playlist = BuiltinTrackListView.Source.playlist(id: "7", title: "").playCommand(at: 3)
        #expect(playlist as NSArray == ["playlist", "loadtracks", "playlist.id=7", "", "", 3] as NSArray)
    }
}
