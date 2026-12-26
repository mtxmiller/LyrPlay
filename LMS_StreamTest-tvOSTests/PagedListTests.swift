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
        let rows: [[String: Any]]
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
            let page = Array(rows.dropFirst(numbers[0]).prefix(numbers[1]))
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

    @Test func aFailedLaterPageKeepsTheRowsAndIsAskedForAgain() async {
        let server = ListServer(loopKey: "genres_loop", rows: (0..<250).map { ["id": $0, "genre": "Genre \($0)"] })
        let list = genres(server)
        list.loadFirstPage()
        await drainMainQueue()
        server.failing = true
        await scrollToEnd(list)
        #expect(list.items.count == 200 && !list.failed)
        server.failing = false
        await scrollToEnd(list)
        #expect(list.items.count == 250)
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
}
