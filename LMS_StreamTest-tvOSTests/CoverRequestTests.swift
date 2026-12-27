import Testing
import UIKit
import Network
@testable import LMS_StreamTest_tvOS

/// One cover download per distinct cover id (or fallback track id) per load.
@MainActor
struct CoverRequestTests {

    /// LMS: `c` is coverid, `C` is compilation. With `C` every row fell back to
    /// its track id, a different URL for the same picture.
    @Test func trackListsAskForCoverID() {
        for tags in [BuiltinTrackListView.albumTags, BuiltinTrackListView.playlistTags] {
            #expect(tags.hasPrefix("tags:"))
            #expect(tags.dropFirst(5).contains("c"))
            #expect(!tags.contains("C"))
        }
    }

    // MARK: - Rows sharing one download

    /// The in-flight downloads are process-wide and keyed by URL: every test
    /// has its own.
    private let url = URL(string: "http://127.0.0.1/music/\(UUID().uuidString)/cover_200x200_o.jpg")!

    /// Waits (up to 5 s) for `condition` and returns whether it came true.
    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<5000 where !condition() { try? await Task.sleep(nanoseconds: 1_000_000) }
        return condition()
    }

    /// Fetches that end when the test says so, or when they are cancelled.
    @MainActor private final class Fetches {
        var count = 0
        var cancelled = 0
        var open = false
        let picture = UIImage()
        func fetch(_ result: UIImage?) async -> UIImage? {
            count += 1
            while !open {
                if Task.isCancelled {
                    cancelled += 1
                    return nil
                }
                await Task.yield()
            }
            return result
        }
    }

    /// `count` rows asking for `url`, all waiting before this returns.
    private func startRows(_ count: Int, _ fetches: Fetches, result: @escaping @MainActor () -> UIImage?) async -> [Task<UIImage?, Never>] {
        var rows: [Task<UIImage?, Never>] = []
        for waiting in 1...count {
            rows.append(Task { await SharedImageFetch.image(for: url) { await fetches.fetch(result()) } })
            #expect(await until { SharedImageFetch.waiting(for: url) == waiting })
        }
        return rows
    }

    @Test func rowsShowingTogetherShareOneRequest() async {
        let fetches = Fetches()
        let rows = await startRows(8, fetches) { fetches.picture }
        #expect(fetches.count == 1)
        fetches.open = true
        for row in rows { #expect(await row.value === fetches.picture) }
        #expect(fetches.count == 1)
        #expect(SharedImageFetch.waiting(for: url) == 0)
    }

    @Test func differentCoversAreFetchedSeparately() async {
        let fetches = Fetches()
        fetches.open = true
        for i in 0..<3 {
            _ = await SharedImageFetch.image(for: url.appendingPathComponent("\(i)")) { await fetches.fetch(fetches.picture) }
        }
        #expect(fetches.count == 3)
    }

    /// The row that asked first scrolls away: the download the other rows
    /// still need goes on, and is not sent again.
    @Test func theFirstRowLeavingDoesNotStopTheDownload() async {
        let fetches = Fetches()
        let rows = await startRows(4, fetches) { fetches.picture }
        rows[0].cancel()
        #expect(await rows[0].value == nil)
        #expect(await until { SharedImageFetch.waiting(for: url) == 3 })
        #expect(fetches.cancelled == 0)
        fetches.open = true
        for row in rows.dropFirst() { #expect(await row.value === fetches.picture) }
        #expect(fetches.count == 1)
    }

    /// Every row scrolled away: the download stops, and a row that appears
    /// later starts a new one.
    @Test func theLastRowLeavingStopsTheDownload() async {
        let fetches = Fetches()
        let rows = await startRows(3, fetches) { fetches.picture }
        for row in rows { row.cancel() }
        for row in rows { #expect(await row.value == nil) }
        #expect(await until { fetches.cancelled == 1 })
        #expect(SharedImageFetch.waiting(for: url) == 0)
        fetches.open = true
        let later = await SharedImageFetch.image(for: url) { await fetches.fetch(fetches.picture) }
        #expect(later === fetches.picture)
        #expect(fetches.count == 2)
    }

    /// One dropped reply: the download is sent once more and every row gets
    /// the cover, the row that asked first included.
    @Test func aDroppedReplyIsRetriedForEveryRow() async {
        let fetches = Fetches()
        // The result is chosen before the fetch is counted.
        let rows = await startRows(8, fetches) { fetches.count == 0 ? nil : fetches.picture }
        fetches.open = true
        for row in rows { #expect(await row.value === fetches.picture) }
        #expect(fetches.count == 2)
    }

    /// A server that fails is asked twice, not once per waiting row; the next
    /// remount asks again.
    @Test func aFailureIsSharedAndNotRemembered() async {
        let fetches = Fetches()
        let rows = await startRows(8, fetches) { nil }
        fetches.open = true
        for row in rows { #expect(await row.value == nil) }
        #expect(fetches.count == 2)
        let again = await SharedImageFetch.image(for: url) { await fetches.fetch(fetches.picture) }
        #expect(again === fetches.picture)
    }

    // MARK: - Real requests: track list reply -> rows -> cover URLs -> downloads

    /// Cover ids no other test (or run) has used: the decoded-image cache is
    /// process-wide.
    private let album = UUID().uuidString.prefix(8).lowercased()

    /// The cover URL of each row of a track list reply, as the list builds
    /// it, pointed at `server`.
    private func coverURLs(_ loop: [[String: Any]], on server: CoverServer) -> [URL] {
        loop.compactMap { BuiltinTrackListView.parseTrack($0, index: 0) }.compactMap { track in
            LMSArtworkURL.cover(coverID: track.coverID, fallbackID: track.id, settings: .shared)
                .flatMap { URL(string: "http://127.0.0.1:\(server.port)\($0.path)") }
        }
    }

    /// All rows ask at once, as when the list appears.
    /// `lms`: the server that is the app's LMS server; nil: the one in settings.
    private func load(_ urls: [URL], lms: CoverServer? = nil) async -> [UIImage?] {
        let server = lms.map { ArtworkRequest.Server(useHTTPS: false, host: "127.0.0.1", port: $0.port, authHeader: nil) }
            ?? ArtworkRequest.Server()
        let rows = urls.map { url in Task { await SharedImageFetch.image(for: url, server: server) } }
        var images: [UIImage?] = []
        for row in rows { images.append(await row.value) }
        return images
    }

    @Test func thirteenTracksOfOneAlbumSendOneRequest() async throws {
        let server = try CoverServer()
        defer { server.stop() }
        let loop: [[String: Any]] = (1...13).map { ["id": $0, "title": "Track \($0)", "coverid": "\(album)a1"] }
        let urls = coverURLs(loop, on: server)
        #expect(urls.count == 13)
        #expect(await load(urls).allSatisfy { $0 != nil })
        #expect(server.paths == ["/music/\(album)a1/cover_200x200_o.jpg"])
        // Rows that come back after scrolling: nothing is sent.
        #expect(await load(urls).allSatisfy { $0 != nil })
        #expect(server.paths.count == 1)
    }

    @Test func tracksWithDifferentCoversSendOneRequestEach() async throws {
        let server = try CoverServer()
        defer { server.stop() }
        // 6 tracks, 3 covers.
        let loop: [[String: Any]] = (1...6).map { ["id": $0, "title": "Track \($0)", "coverid": "\(album)b\($0 % 3)"] }
        #expect(await load(coverURLs(loop, on: server)).allSatisfy { $0 != nil })
        #expect(server.paths.sorted() == (0..<3).map { "/music/\(album)b\($0)/cover_200x200_o.jpg" })
    }

    /// No cover id, an empty one, or one LMS sent as a number: the row asks
    /// with its own track id, one request per track.
    @Test func tracksWithoutACoverIDAskWithTheirTrackID() async throws {
        let server = try CoverServer()
        defer { server.stop() }
        let first = Int.random(in: 1_000_000...2_000_000_000)
        let loop: [[String: Any]] = [
            ["id": first, "title": "no cover id"],
            ["id": "\(first + 1)", "title": "id as text"],
            ["id": first + 2, "title": "empty", "coverid": ""],
            ["id": first + 3, "title": "number", "coverid": 12345678]
        ]
        #expect(await load(coverURLs(loop, on: server)).allSatisfy { $0 != nil })
        #expect(server.paths.sorted() == (0..<4).map { "/music/\(first + $0)/cover_200x200_o.jpg" })
    }

    /// LMS answers a missing cover with its generic picture, marked no-cache
    /// (Slim/Web/Graphics.pm:272-303). It is shown, and asked for again when
    /// the row comes back, so a cover that arrives later replaces it.
    @Test func theNoCoverPictureIsNotRemembered() async throws {
        let server = try CoverServer(cacheControl: "no-cache")
        defer { server.stop() }
        let urls = coverURLs([["id": 1, "title": "a", "coverid": "\(album)c1"]], on: server)
        #expect(await load(urls, lms: server) != [nil])
        #expect(await load(urls, lms: server) != [nil])
        #expect(server.paths.count == 2)
    }

    /// A picture from another host (a radio logo) that says no-cache is kept:
    /// its row does not show the placeholder each time it scrolls back.
    @Test func aNoCachePictureFromAnotherHostIsRemembered() async throws {
        let server = try CoverServer(cacheControl: "no-cache")
        defer { server.stop() }
        let urls = [try #require(URL(string: "http://127.0.0.1:\(server.port)/logos/\(album).png"))]
        #expect(await load(urls) != [nil])
        #expect(await load(urls) != [nil])
        #expect(server.paths.count == 1)
    }

    @Test func anErrorReplyWithAPictureIsNotRemembered() async throws {
        // max-age=0: URLSession would keep a 404 that says it may be kept.
        let server = try CoverServer(status: 404, cacheControl: "max-age=0")
        defer { server.stop() }
        let urls = coverURLs([["id": 1, "title": "a", "coverid": "\(album)d1"]], on: server)
        // From the LMS server and from another host alike.
        _ = await load(urls, lms: server)
        _ = await load(urls)
        #expect(server.paths.count == 2)
    }
}

/// Answers every GET with one small picture and keeps the paths asked for.
final class CoverServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "CoverRequestTests.server")
    private let lock = NSLock()
    private var asked: [String] = []
    private let reply: Data

    @MainActor
    init(status: Int = 200, cacheControl: String = "max-age=31536000") throws {
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: image/png\r\n"
            + "Content-Length: \(picture.count)\r\nCache-Control: \(cacheControl)\r\nConnection: close\r\n\r\n"
        reply = Data(head.utf8) + picture
        listener = try loopbackListener()
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            connection.start(queue: self.queue)
            self.read(connection, soFar: Data())
        }
        try startAndWait(listener, on: queue)
    }

    var port: Int { Int(listener.port?.rawValue ?? 0) }

    var paths: [String] {
        lock.lock(); defer { lock.unlock() }
        return asked
    }

    func stop() {
        listener.cancel()
    }

    private func read(_ connection: NWConnection, soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            var buffer = soFar
            if let data = data { buffer.append(data) }
            guard buffer.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if !isComplete && error == nil { self.read(connection, soFar: buffer) }
                return
            }
            let line = String(decoding: buffer, as: UTF8.self).components(separatedBy: "\r\n")[0]
            let parts = line.components(separatedBy: " ")
            self.lock.lock()
            self.asked.append(parts.count > 1 ? parts[1] : line)
            self.lock.unlock()
            connection.send(content: self.reply, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
