import UIKit
import CarPlay

/// The cover a CarPlay row should show. The row carries it in `userInfo`, so
/// the list itself knows which covers it still lacks.
final class CarPlayRowCover {
    let url: URL
    /// Loads wherever the row is on the page, also past `rowsPerPage` (album
    /// lists: every row has its own cover).
    let ignoresCap: Bool
    /// Set once the cover has loaded.
    fileprivate(set) var image: UIImage?

    init(url: URL, ignoresCap: Bool = false) {
        self.url = url
        self.ignoresCap = ignoresCap
    }
}

/// Fills in the covers of the CarPlay list on screen after its rows are shown.
/// Main thread only.
///
/// One list at a time: loading another list, or `stop`, cancels the covers of
/// the last one. Only a few covers load at once, because covers and commands
/// share the few connections URLSession opens to the server: without the limit
/// a server slow with covers holds up the next tap instead.
final class CarPlayRowCovers {

    /// CarPlay has no lazy loading on scroll, so track lists and Favorites
    /// load the covers of a page's first rows only; the rest keep the placeholder.
    static let rowsPerPage = 16
    static let maxAtOnce = 3

    /// Starts one download and returns how to cancel it. The completion must
    /// come later, on main; nil when there is no image.
    typealias Fetch = (_ url: URL, _ completion: @escaping (UIImage?) -> Void) -> (() -> Void)

    private let fetch: Fetch
    private weak var list: CPTemplate?
    /// Bumped whenever the covers change lists: a cover from before does nothing.
    private var generation = 0
    private var waiting: [URL] = []
    private var running: [URL: () -> Void] = [:]
    private var rows: [URL: [(item: CPListItem, cover: CarPlayRowCover)]] = [:]

    init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    /// `template` is on screen: load the covers its rows still lack. Does
    /// nothing if it is the list being loaded already.
    func load(_ template: CPTemplate) {
        guard list !== template else { return }
        cancel()
        list = template

        // The cap goes by a row's place on its page (in its section), cover or not.
        let sections = (template as? CPListTemplate)?.sections ?? []
        let placed = sections.flatMap { $0.items.enumerated() }.compactMap { place, row -> (place: Int, item: CPListItem, cover: CarPlayRowCover)? in
            guard let item = row as? CPListItem, let cover = item.userInfo as? CarPlayRowCover else { return nil }
            return (place, item, cover)
        }
        let covered = placed.map { (item: $0.item, cover: $0.cover) }
        // Rows that share a cover share the download, also those past the cap.
        for (place, _, cover) in placed
        where (place < Self.rowsPerPage || cover.ignoresCap) && cover.image == nil && !waiting.contains(cover.url) {
            waiting.append(cover.url)
        }
        rows = Dictionary(grouping: covered.filter { $0.cover.image == nil }, by: { $0.cover.url })
        startNext()
    }

    /// `template` left the screen or its rows were replaced.
    func stop(_ template: CPTemplate) {
        guard list === template else { return }
        cancel()
    }

    /// Cancels everything (also when CarPlay disconnects).
    func cancel() {
        generation += 1
        list = nil
        waiting = []
        rows = [:]
        let cancels = running.values
        running = [:]
        cancels.forEach { $0() }
    }

    private func startNext() {
        while running.count < Self.maxAtOnce, !waiting.isEmpty {
            let url = waiting.removeFirst()
            let generation = self.generation
            running[url] = fetch(url) { [weak self] image in
                guard let self = self, generation == self.generation else { return }
                self.running[url] = nil
                // The list is gone and its "did disappear" never came: stop here.
                guard self.list != nil else { return self.cancel() }
                if let image = image {
                    for (item, cover) in self.rows[url] ?? [] {
                        cover.image = image
                        item.setImage(image)
                    }
                }
                self.startNext()
            }
        }
    }
}
