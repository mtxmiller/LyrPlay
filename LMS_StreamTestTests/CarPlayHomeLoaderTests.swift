import XCTest
import UIKit
@testable import LMS_StreamTest

/// `CarPlayHomeLoader` — one CarPlay Home load from request to "what Home
/// shows", with the network, the timer and the active server faked (bd 92bz.9).
/// What the delegate does with the outputs (building templates, setting row
/// images) is not covered here.
final class CarPlayHomeLoaderTests: XCTestCase {

    /// Stands in for LMS, the clock and the settings.
    private final class Rig {
        var server = "a:9000:"
        var maxImagesPerRow = 6
        /// Pending album replies per sort, oldest load first.
        var albumReplies: [String: [([Album]) -> Void]] = [:]
        var playlistReplies: [([Playlist]) -> Void] = []
        var artworkReplies: [(album: Album, reply: (UIImage?) -> Void)] = []
        var timers: [(due: TimeInterval, block: () -> Void)] = []
        var now: TimeInterval = 0

        /// What the owner was told, in order: "rows", "error", "thumbnails", "server".
        var events: [String] = []
        var shown = CarPlayHomeLoader.Content()
        var thumbnailParts: [Set<CarPlayHomeLoader.Part>] = []

        lazy var loader: CarPlayHomeLoader = {
            let loader = CarPlayHomeLoader(environment: .init(
                fetchAlbums: { [unowned self] sort, completion in
                    self.albumReplies[sort, default: []].append(completion)
                },
                fetchPlaylists: { [unowned self] completion in
                    self.playlistReplies.append(completion)
                },
                fetchArtwork: { [unowned self] album, completion in
                    self.artworkReplies.append((album, completion))
                },
                currentServer: { [unowned self] in self.server },
                after: { [unowned self] delay, block in
                    self.timers.append((self.now + delay, block))
                },
                maxImagesPerRow: maxImagesPerRow
            ))
            loader.onShowRows = { [unowned self] content in
                self.events.append("rows")
                self.shown = content
            }
            loader.onShowError = { [unowned self] in self.events.append("error") }
            loader.onThumbnails = { [unowned self] parts, content in
                self.events.append("thumbnails")
                self.thumbnailParts.append(parts)
                self.shown = content
            }
            loader.onServerChanged = { [unowned self] in self.events.append("server") }
            return loader
        }()

        func advance(_ seconds: TimeInterval) {
            now += seconds
            let due = timers.filter { $0.due <= now }
            timers.removeAll { $0.due <= now }
            due.forEach { $0.block() }
        }

        /// Answers the oldest pending request of each kind.
        func replyNew(_ albums: [Album]) { albumReplies["new"]!.removeFirst()(albums) }
        func replyRandom(_ albums: [Album]) { albumReplies["random"]!.removeFirst()(albums) }
        func replyPlaylists(_ playlists: [Playlist]) { playlistReplies.removeFirst()(playlists) }

        func replyArtwork(for albumID: String, _ image: UIImage? = UIImage()) {
            let index = artworkReplies.firstIndex { $0.album.id == albumID }!
            artworkReplies.remove(at: index).reply(image)
        }
    }

    private func album(_ id: String, year: Int? = nil) -> Album {
        Album(id: id, name: "Album \(id)", artist: "Artist", artworkTrackId: "t\(id)", artwork: nil, year: year)
    }

    private func playlist(_ id: String) -> Playlist {
        Playlist(id: id, name: "Playlist \(id)")
    }

    // MARK: Rows, then thumbnails

    func testRowsAreShownBeforeAnyArtworkIsAskedFor() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1"), album("2")])
        rig.replyRandom([album("3")])
        XCTAssertEqual(rig.events, [])
        XCTAssertTrue(rig.artworkReplies.isEmpty)

        rig.replyPlaylists([playlist("p")])
        XCTAssertEqual(rig.events, ["rows"])
        XCTAssertEqual(rig.shown.newMusic.map(\.id), ["1", "2"])
        XCTAssertEqual(rig.shown.randomReleases.map(\.id), ["3"])
        XCTAssertEqual(rig.shown.playlists.map(\.id), ["p"])
        XCTAssertTrue(rig.shown.newMusic.allSatisfy { $0.artwork == nil })
        XCTAssertEqual(rig.artworkReplies.map(\.album.id), ["1", "2", "3"])
    }

    func testThumbnailsLandingTogetherGiveOneUpdateWithoutNewRows() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1", year: 1999), album("2")])
        rig.replyRandom([album("3")])
        rig.replyPlaylists([])

        rig.replyArtwork(for: "2")
        rig.replyArtwork(for: "3")
        XCTAssertEqual(rig.events, ["rows"])           // nothing until the window closes

        rig.advance(CarPlayHomeLoader.thumbnailUpdateDelay)
        XCTAssertEqual(rig.events, ["rows", "thumbnails"])
        XCTAssertEqual(rig.thumbnailParts, [[.newMusic, .randomReleases]])
        XCTAssertNil(rig.shown.newMusic[0].artwork)
        XCTAssertNotNil(rig.shown.newMusic[1].artwork)
        XCTAssertNotNil(rig.shown.randomReleases[0].artwork)

        // A later one gets its own update, and the album keeps its other fields.
        rig.replyArtwork(for: "1")
        rig.advance(CarPlayHomeLoader.thumbnailUpdateDelay)
        XCTAssertEqual(rig.thumbnailParts.last, [.newMusic])
        XCTAssertNotNil(rig.shown.newMusic[0].artwork)
        XCTAssertEqual(rig.shown.newMusic[0].year, 1999)
        XCTAssertEqual(rig.shown.newMusic[0].artworkTrackId, "t1")
    }

    func testAFailedThumbnailChangesNothing() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        rig.replyArtwork(for: "1", nil)
        rig.advance(1)
        XCTAssertEqual(rig.events, ["rows"])
    }

    func testNoArtworkIsFetchedPastWhatARowShows() {
        let rig = Rig()
        rig.maxImagesPerRow = 2
        rig.loader.start()
        rig.replyNew([album("1"), album("2"), album("3")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        XCTAssertEqual(rig.artworkReplies.map(\.album.id), ["1", "2"])
    }

    // MARK: Deadline

    func testNothingByTheDeadlineShowsTheError() {
        let rig = Rig()
        rig.loader.start()
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["error"])
    }

    func testPartialDataAtTheDeadlineIsShownAndALateReplyAddsToIt() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1")])
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["rows"])
        XCTAssertEqual(rig.artworkReplies.map(\.album.id), ["1"])

        rig.replyRandom([album("2")])
        XCTAssertEqual(rig.events, ["rows", "rows"])
        XCTAssertEqual(rig.shown.randomReleases.map(\.id), ["2"])
        // Album 1's thumbnail is not asked for twice.
        XCTAssertEqual(rig.artworkReplies.map(\.album.id), ["1", "2"])
    }

    func testLateEmptyRepliesLeaveTheErrorScreen() {
        let rig = Rig()
        rig.loader.start()
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        rig.replyNew([])
        rig.replyRandom([])
        rig.replyPlaylists([])
        XCTAssertEqual(rig.events, ["error"])
    }

    // MARK: An older load

    /// The reviewer's case: load B must not show what load A fetched.
    func testANewLoadShowsNothingOfTheOldOne() {
        let rig = Rig()
        rig.loader.start()                                  // load A
        rig.replyNew([album("a1"), album("a2")])            // one section of A

        rig.loader.start()                                  // load B
        rig.advance(CarPlayHomeLoader.metadataDeadline)     // nothing arrives for B
        XCTAssertEqual(rig.events, ["error"])
        XCTAssertTrue(rig.artworkReplies.isEmpty, "no artwork request for A's albums")

        rig.replyRandom([album("a3")])                      // the rest of A
        rig.replyPlaylists([playlist("ap")])
        XCTAssertEqual(rig.events, ["error"])
        XCTAssertTrue(rig.artworkReplies.isEmpty)
        XCTAssertTrue(rig.loader.content.isEmpty)

        rig.replyNew([album("b1")])                         // B's own data, late
        XCTAssertEqual(rig.events, ["error", "rows"])
        XCTAssertEqual(rig.shown.newMusic.map(\.id), ["b1"])
        XCTAssertTrue(rig.shown.randomReleases.isEmpty)
        XCTAssertTrue(rig.shown.playlists.isEmpty)
        XCTAssertEqual(rig.artworkReplies.map(\.album.id), ["b1"])
    }

    func testAnOldLoadsThumbnailAndTimersDoNothing() {
        let rig = Rig()
        rig.loader.start()                                  // load A, shown
        rig.replyNew([album("1")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        rig.replyArtwork(for: "1")                          // schedules A's row update

        rig.loader.start()                                  // load B, same album
        rig.replyNew([album("1")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        XCTAssertEqual(rig.events, ["rows", "rows"])

        rig.advance(CarPlayHomeLoader.thumbnailUpdateDelay) // A's row update
        XCTAssertEqual(rig.events, ["rows", "rows"])
        XCTAssertNil(rig.loader.content.newMusic[0].artwork)

        rig.advance(CarPlayHomeLoader.metadataDeadline)     // A's and B's deadlines
        XCTAssertEqual(rig.events, ["rows", "rows"])
    }

    // MARK: Retry and disconnect

    /// Retry while disconnected cancels the load: an old reply must not
    /// replace the Connecting screen.
    func testACancelledLoadNeverReportsAnything() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1")])
        rig.loader.invalidate()                             // Retry tapped / CarPlay gone

        rig.replyRandom([album("2")])
        rig.replyPlaylists([playlist("p")])
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, [])
        XCTAssertTrue(rig.artworkReplies.isEmpty)
        XCTAssertTrue(rig.loader.content.isEmpty)
        XCTAssertFalse(rig.loader.isForAnotherServer)
    }

    // MARK: Another server

    func testAReplyFromAnotherServerIsDropped() {
        let rig = Rig()
        rig.loader.start()                                  // against server a
        rig.replyNew([album("a1")])
        rig.server = "b:9000:"                              // failover / switch

        rig.replyRandom([album("a2")])
        XCTAssertEqual(rig.events, ["server"])              // told once, load cancelled
        XCTAssertTrue(rig.loader.content.isEmpty)

        rig.replyPlaylists([playlist("ap")])
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["server"])
        XCTAssertTrue(rig.artworkReplies.isEmpty)
    }

    func testAThumbnailFromAnotherServerIsDropped() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        rig.server = "b:9000:"

        rig.replyArtwork(for: "1")
        rig.advance(CarPlayHomeLoader.thumbnailUpdateDelay)
        XCTAssertEqual(rig.events, ["rows", "server"])
        XCTAssertTrue(rig.thumbnailParts.isEmpty)
    }

    func testAReplacementLoadForTheNewServerShowsOnlyItsData() {
        let rig = Rig()
        rig.loader.onServerChanged = { [unowned rig] in
            rig.events.append("server")
            rig.loader.start()                              // what the delegate does
        }
        rig.loader.start()
        rig.server = "b:9000:"
        rig.replyNew([album("a1")])                         // A's reply: dropped, B starts
        XCTAssertEqual(rig.events, ["server"])

        rig.replyRandom([album("a2")])                      // still A's
        rig.replyPlaylists([])
        XCTAssertEqual(rig.events, ["server"])

        rig.replyNew([album("b1")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        XCTAssertEqual(rig.events, ["server", "rows"])
        XCTAssertEqual(rig.shown.newMusic.map(\.id), ["b1"])
        XCTAssertTrue(rig.shown.randomReleases.isEmpty)
    }

    func testAFinishedLoadKnowsWhenTheServerChangedUnderIt() {
        let rig = Rig()
        rig.loader.start()
        rig.replyNew([album("1")])
        rig.replyRandom([])
        rig.replyPlaylists([])
        XCTAssertFalse(rig.loader.isForAnotherServer)
        rig.server = "b:9000:"
        XCTAssertTrue(rig.loader.isForAnotherServer)
    }
}
