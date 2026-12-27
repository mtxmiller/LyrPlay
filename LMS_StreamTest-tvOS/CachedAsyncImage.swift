import SwiftUI

/// Async image view with a process-wide in-memory cache.
///
/// SwiftUI's `AsyncImage` re-fetches and re-decodes every time its view
/// remounts. On tvOS, `List` recycles off-screen rows aggressively, so
/// scrolling a long list and back made already-loaded artwork flash to the
/// placeholder and re-hit the network (mherger beta feedback — cover art
/// disappearing on scroll; `LMS_StreamTest-8uq`).
///
/// `CachedAsyncImage` keeps decoded images in a shared `NSCache` keyed by URL —
/// a row that has loaded its artwork once shows it instantly on every later
/// remount, with no network round-trip and no placeholder frame.
struct CachedAsyncImage<Placeholder: View>: View {
    private let url: URL?
    @ViewBuilder private let placeholder: () -> Placeholder
    @State private var image: UIImage?

    init(url: URL?, @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.placeholder = placeholder
        // Seed from cache so a cache hit renders instantly — no placeholder
        // frame when already-loaded artwork remounts during row recycling.
        _image = State(initialValue: url.flatMap { ImageCache.shared.object(forKey: $0 as NSURL) })
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder()
            }
        }
        // Re-runs when the row is recycled to a different URL.
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else {
            image = nil
            return
        }
        if let cached = ImageCache.shared.object(forKey: url as NSURL) {
            image = cached
            return
        }
        // Genuine miss — drop any stale image, fetch, decode, cache.
        image = nil
        let loaded = await SharedImageFetch.image(for: url)
        guard !Task.isCancelled else { return }
        image = loaded
    }
}

/// One request per URL at a time. An album's rows appear together and all want
/// the same cover before the first reply is cached: they share one download.
/// The download belongs to all of them: it goes on until the last waiting row
/// has scrolled away, is sent once more if it fails, and every row still
/// waiting gets what it ends with.
@MainActor
enum SharedImageFetch {
    private final class Download {
        var waiting: [UUID: CheckedContinuation<UIImage?, Never>] = [:]
        var task: Task<Void, Never>?
    }

    private static var running: [URL: Download] = [:]

    /// The picture at `url`: from the cache, or downloaded once for every row
    /// that is waiting for it.
    static func image(for url: URL, server: ArtworkRequest.Server = ArtworkRequest.Server()) async -> UIImage? {
        if let cached = ImageCache.shared.object(forKey: url as NSURL) { return cached }
        return await image(for: url) { await download(url, server) }
    }

    private static func download(_ url: URL, _ server: ArtworkRequest.Server) async -> UIImage? {
        let artwork = ArtworkRequest(url: url, server: server)
        guard let (data, response) = try? await artwork.session.data(for: artwork.request, delegate: artwork.redirectGuard),
              !Task.isCancelled, let decoded = UIImage(data: data) else { return nil }
        if mayRemember(response, fromLMS: server.owns(url)) {
            ImageCache.shared.setObject(decoded, forKey: url as NSURL)
        }
        return decoded
    }

    /// LMS answers a missing cover with its generic picture and marks it
    /// no-cache (Slim/Web/Graphics.pm): shown, but asked for again next time,
    /// so the real cover replaces it once the server has one. Only for the LMS
    /// server itself: a radio logo from another host that says no-cache is
    /// kept, or its row would show the placeholder every time it scrolls back.
    /// A picture that comes with an error status is not kept from any host.
    private static func mayRemember(_ response: URLResponse, fromLMS: Bool) -> Bool {
        guard let http = response as? HTTPURLResponse else { return true }
        guard (200..<300).contains(http.statusCode) else { return false }
        let cacheControl = http.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        return !fromLMS || !(cacheControl.contains("no-cache") || cacheControl.contains("no-store"))
    }

    /// Rows waiting for `url` (tests).
    static func waiting(for url: URL) -> Int { running[url]?.waiting.count ?? 0 }

    static func image(for url: URL, fetch: @escaping @MainActor () async -> UIImage?) async -> UIImage? {
        let row = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                let download = running[url] ?? start(url, fetch)
                download.waiting[row] = continuation
            }
        } onCancel: {
            Task { @MainActor in leave(url, row) }
        }
    }

    private static func start(_ url: URL, _ fetch: @escaping @MainActor () async -> UIImage?) -> Download {
        let download = Download()
        running[url] = download
        download.task = Task {
            var image = await fetch()
            // One dropped reply does not leave the whole album without a cover.
            if image == nil && !Task.isCancelled { image = await fetch() }
            if running[url] === download { running[url] = nil }
            let waiting = download.waiting
            download.waiting = [:]
            for row in waiting.values { row.resume(returning: image) }
        }
        return download
    }

    /// A row scrolled away. The download stops when no row is left.
    private static func leave(_ url: URL, _ row: UUID) {
        guard let download = running[url], let continuation = download.waiting.removeValue(forKey: row) else { return }
        continuation.resume(returning: nil)
        if download.waiting.isEmpty {
            running[url] = nil
            download.task?.cancel()
        }
    }
}

/// Process-wide decoded-image cache shared by every `CachedAsyncImage`.
/// `NSCache` evicts under memory pressure on its own.
private enum ImageCache {
    static let shared: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 300  // generous — list artwork thumbnails are small
        return cache
    }()
}
