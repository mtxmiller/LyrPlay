import Combine
import SwiftUI
import os.log

/// One LMS list query for the library list screens, fetched a page at a time
/// as the user scrolls.
///
/// Main-thread only, like `SearchResultsModel`.
final class PagedList<Item>: ObservableObject {
    @Published private(set) var items: [Item] = []
    /// A reply has arrived: an empty `items` is an empty list.
    @Published private(set) var hasFetched = false
    /// The last request could not be loaded: the whole screen's before the
    /// first reply, the last row's after it.
    @Published private(set) var failed = false

    /// Rows the server has sent. Not `items.count`: `parse` may skip a row.
    private var loaded = 0
    /// The server's `count`.
    private var total = 0
    private var isLoading = false

    private let command: [Any]
    private let filters: [String]
    private let loopKey: String
    private let pageSize: Int
    private let pages: Bool
    /// Rows and the list position of the first one.
    private let parse: ([[String: Any]], Int) -> [Item]
    private let runner: any SlimProtoJSONRPCRunner
    private let logger = OSLog(subsystem: "com.lmsstream", category: "PagedList")

    /// Sends `command, start, pageSize, filters`. `pages` false: the first page is the whole list.
    init(runner: any SlimProtoJSONRPCRunner, command: [Any], filters: [String] = [], loopKey: String,
         pageSize: Int, pages: Bool = true, parse: @escaping ([[String: Any]], Int) -> [Item]) {
        self.runner = runner
        self.command = command
        self.filters = filters
        self.loopKey = loopKey
        self.pageSize = pageSize
        self.pages = pages
        self.parse = parse
    }

    /// More rows exist than are shown.
    var hasMore: Bool { pages && hasFetched && loaded < total }

    func loadFirstPage() {
        guard !hasFetched else { return }
        fetch()
    }

    /// The last row's Retry.
    func loadNextPage() {
        guard hasMore else { return }
        fetch()
    }

    /// Called as row `index` appears: starts the next page before focus
    /// reaches the last row. A page that failed is asked for again here.
    func loadMoreIfNeeded(at index: Int) {
        guard index >= items.count - 40 else { return }
        loadNextPage()
    }

    private func fetch() {
        guard !isLoading else { return }
        isLoading = true
        if failed { failed = false }
        let start = loaded
        let request: [String: Any] = [
            "id": 1,
            "method": "slim.request",
            "params": ["", command + [start, pageSize] + filters]
        ]
        runner.sendJSONRPCCommandDirect(request) { [weak self] response in
            DispatchQueue.main.async { self?.received(response["result"] as? [String: Any], start: start) }
        }
    }

    private func received(_ result: [String: Any]?, start: Int) {
        isLoading = false
        guard let result else {
            os_log(.error, log: logger, "❌ %{public}s (start %d): invalid response", loopKey, start)
            failed = true
            return
        }
        var rows = result[loopKey] as? [[String: Any]] ?? []
        let count = (result["count"] as? Int) ?? Int(result["count"] as? String ?? "") ?? start + rows.count
        // The list got shorter: LMS answers a start past its end with the first row.
        if start >= count { rows = [] }
        items += parse(rows, start)
        loaded += rows.count
        // Stop paging on a short page even if `count` says more.
        total = rows.count < pageSize ? loaded : count
        hasFetched = true
        os_log(.info, log: logger, "✅ %{public}s: %d of %d", loopKey, loaded, total)
    }
}

/// The states of a `PagedList` screen: loading, failed with Retry, empty, rows.
struct PagedListContent<Item, Empty: View, Rows: View>: View {
    @ObservedObject var list: PagedList<Item>
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        Group {
            if !list.hasFetched, list.failed {
                errorState
            } else if !list.hasFetched {
                ProgressView()
                    .scaleEffect(2.0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if list.items.isEmpty {
                empty()
            } else {
                rows()
            }
        }
        .onAppear { list.loadFirstPage() }
    }

    private var errorState: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 96))
                .foregroundStyle(.secondary)
            Text("Couldn't load")
                .font(.largeTitle)
            Button("Retry") { list.loadFirstPage() }
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The last row of a `PagedList` that has more: loading, or Retry after a failure.
struct PagedListMoreRow<Item>: View {
    @ObservedObject var list: PagedList<Item>

    var body: some View {
        if list.hasMore {
            Group {
                if list.failed {
                    Button { list.loadNextPage() } label: {
                        HStack(spacing: 24) {
                            Text("Couldn't load")
                                .foregroundStyle(.secondary)
                            Text("Retry")
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            }
            .tvListRow()
        }
    }
}
