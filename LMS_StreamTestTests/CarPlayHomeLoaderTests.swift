import XCTest
import UIKit
import CarPlay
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
        var albumReplies: [String: [([Album]?) -> Void]] = [:]
        var playlistReplies: [([Playlist]?) -> Void] = []
        var artworkReplies: [(album: Album, reply: (UIImage?) -> Void)] = []
        var timers: [(due: TimeInterval, block: () -> Void)] = []
        var now: TimeInterval = 0

        /// What the owner was told, in order: "rows", "error", "refresh failed",
        /// "thumbnails", "server".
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
            loader.onRefreshFailed = { [unowned self] in self.events.append("refresh failed") }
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

        /// Answers the oldest pending request of each kind. nil: the request failed.
        func replyNew(_ albums: [Album]?) { albumReplies["new"]!.removeFirst()(albums) }
        func replyRandom(_ albums: [Album]?) { albumReplies["random"]!.removeFirst()(albums) }
        func replyPlaylists(_ playlists: [Playlist]?) { playlistReplies.removeFirst()(playlists) }

        func replyArtwork(for albumID: String, _ image: UIImage? = UIImage()) {
            let index = artworkReplies.firstIndex { $0.album.id == albumID }!
            artworkReplies.remove(at: index).reply(image)
        }
    }

    private func album(_ id: String) -> Album {
        Album(id: id, name: "Album \(id)", artist: "Artist", artworkTrackId: "t\(id)", artwork: nil)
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
        rig.replyNew([album("1"), album("2")])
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

    // MARK: A slow or failed Refresh

    private func loadedHome(_ rig: Rig) {
        rig.loader.start()
        rig.replyNew([album("1")])
        rig.replyRandom([album("2")])
        rig.replyPlaylists([playlist("p")])
        rig.artworkReplies.removeAll()
        rig.events.removeAll()
    }

    func testASlowRefreshOnTheSameServerKeepsTheRows() {
        let rig = Rig()
        loadedHome(rig)
        rig.loader.start()                                  // Refresh
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["refresh failed"])      // no error screen, no new rows
        XCTAssertEqual(rig.shown.newMusic.map(\.id), ["1"])
        XCTAssertEqual(rig.loader.shownServer, "a:9000:")

        rig.replyNew([album("9")])                          // it answers after all
        XCTAssertEqual(rig.events, ["refresh failed", "rows"])
        XCTAssertEqual(rig.shown.newMusic.map(\.id), ["9"])
    }

    func testAFailedRefreshOnTheSameServerKeepsTheRows() {
        let rig = Rig()
        loadedHome(rig)
        rig.loader.start()
        rig.replyNew(nil)                                   // three failed requests
        rig.replyRandom(nil)
        rig.replyPlaylists(nil)
        XCTAssertEqual(rig.events, ["refresh failed"])
        XCTAssertEqual(rig.shown.newMusic.map(\.id), ["1"])
    }

    func testOneFailedRequestAmongEmptyAnswersKeepsTheRows() {
        let rig = Rig()
        loadedHome(rig)
        rig.loader.start()
        rig.replyNew([])
        rig.replyRandom(nil)
        rig.replyPlaylists([])
        XCTAssertEqual(rig.events, ["refresh failed"])
    }

    /// The library was emptied: three real, empty answers replace Home.
    func testAnEmptiedLibraryClearsTheRows() {
        let rig = Rig()
        loadedHome(rig)
        rig.loader.start()
        rig.replyNew([])
        rig.replyRandom([])
        rig.replyPlaylists([])
        XCTAssertEqual(rig.events, ["rows"])
        XCTAssertTrue(rig.shown.isEmpty)
        XCTAssertTrue(rig.artworkReplies.isEmpty)
    }

    // MARK: A → B → A

    /// Home showed A, B connected (the owner swapped Home for the loading
    /// rows), then A came back before B's metadata. A's rows are not on
    /// screen any more, so a failure must not "keep" them.
    private func backOnAAfterB(_ rig: Rig) {
        loadedHome(rig)
        rig.server = "b:9000:"
        rig.loader.start()                                  // B's load, never answered
        rig.server = "a:9000:"
        rig.loader.start()                                  // A again
    }

    func testBackOnTheFirstServerATimeoutShowsTheError() {
        let rig = Rig()
        backOnAAfterB(rig)
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["error"])               // Retry is reachable
    }

    func testBackOnTheFirstServerThreeFailedRequestsShowAUsableHome() {
        let rig = Rig()
        backOnAAfterB(rig)
        rig.albumReplies["new"]!.removeFirst()              // B's requests, unanswered
        rig.albumReplies["random"]!.removeFirst()
        rig.playlistReplies.removeFirst()
        rig.replyNew(nil)
        rig.replyRandom(nil)
        rig.replyPlaylists(nil)
        XCTAssertEqual(rig.events, ["rows"])                // Home with Refresh, not Loading
        XCTAssertTrue(rig.shown.isEmpty)
    }

    func testRowsTakenOffHomeAreNotKept() {
        let rig = Rig()
        loadedHome(rig)
        rig.loader.rowsRemoved()                            // the owner shows the loading rows
        rig.loader.start()
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["error"])
    }

    func testAfterAServerSwitchASlowLoadShowsTheError() {
        let rig = Rig()
        loadedHome(rig)
        rig.server = "b:9000:"
        rig.loader.start()                                  // the load for server b
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["error"])
        XCTAssertNil(rig.loader.shownServer)
    }

    func testAfterRetryASlowLoadShowsTheError() {
        // Retry put the Connecting screen up: there is no Home to keep.
        let rig = Rig()
        loadedHome(rig)
        rig.loader.invalidate()
        rig.loader.start()
        rig.advance(CarPlayHomeLoader.metadataDeadline)
        XCTAssertEqual(rig.events, ["error"])
    }

    // MARK: Tapping a row of the old server

    @MainActor
    private func anyRow() -> CPListImageRowItem {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        if #available(iOS 26.0, *) {
            return CPListImageRowItem(text: "Row",
                                      elements: [CPListImageRowItemRowElement(image: image, title: nil, subtitle: nil)],
                                      allowsMultipleLines: false)
        }
        return CPListImageRowItem(text: "Row", images: [image])
    }

    /// The reviewer's case: A's row is still on screen after the switch to B,
    /// B's metadata has not arrived, the driver taps an A cover.
    @MainActor
    func testATapOnTheOldServersRowPlaysNothing() {
        let rig = Rig()
        loadedHome(rig)
        var played: [String] = []
        var completions = 0
        // The handler the delegate puts on the row, built as the delegate builds it.
        let handler = CarPlaySceneDelegate.albumRowHandler(
            albums: rig.shown.newMusic,
            rowServer: rig.loader.shownServer,
            activeServer: { [unowned rig] in rig.server },
            play: { played.append($0.id) }
        )
        let row = anyRow()

        handler(row, 0, { completions += 1 })               // same server: plays
        XCTAssertEqual(played, ["1"])
        XCTAssertEqual(completions, 1)

        rig.server = "b:9000:"                              // failover
        rig.loader.start()                                  // B's load, replies held
        handler(row, 0, { completions += 1 })
        XCTAssertEqual(played, ["1"], "no request for A's album on server B")
        XCTAssertEqual(completions, 2, "completion called exactly once per tap")
        XCTAssertTrue(rig.artworkReplies.isEmpty)
    }

    @MainActor
    func testATapOutsideTheRowCompletesOnce() {
        var played = 0
        var completions = 0
        let handler = CarPlaySceneDelegate.albumRowHandler(
            albums: [album("1")], rowServer: "a", activeServer: { "a" }, play: { _ in played += 1 })
        handler(anyRow(), 5, { completions += 1 })
        handler(anyRow(), -1, { completions += 1 })
        XCTAssertEqual(played, 0)
        XCTAssertEqual(completions, 2)
    }

    @MainActor
    func testARowWithNoServerPlaysNothing() {
        var played = 0
        let handler = CarPlaySceneDelegate.albumRowHandler(
            albums: [album("1")], rowServer: nil, activeServer: { "a" }, play: { _ in played += 1 })
        handler(anyRow(), 0, {})
        XCTAssertEqual(played, 0)
    }
}

/// `CarPlayHomeConnection` — which connection loads Home after a Retry, and
/// which Retry timer may still act. The delegate's own use of it (the
/// notification observer, the 5 s timer) is not covered here.
final class CarPlayHomeConnectionTests: XCTestCase {

    /// Home had loaded, then timed out, the coordinator dropped, Retry tapped.
    func testReconnectBeforeTheRetryTimerLoadsAtOnceAndOnlyOnce() {
        var connection = CarPlayHomeConnection()
        connection.loadStarted()                            // the earlier good Home
        let attempt = connection.retryBegan()

        XCTAssertEqual(connection.connected(hasLoadedHome: true, homeIsForAnotherServer: false), .startLoad)
        connection.loadStarted()                            // the delegate starts the load
        XCTAssertFalse(connection.timerMayAct(attempt), "the 5 s timer must not start a second load")
        XCTAssertEqual(connection.connected(hasLoadedHome: true, homeIsForAnotherServer: false), .none)
    }

    func testReconnectAfterTheRetryTimerStillLoads() {
        var connection = CarPlayHomeConnection()
        connection.loadStarted()
        let attempt = connection.retryBegan()

        XCTAssertTrue(connection.timerMayAct(attempt))      // 5 s: not connected, error shown
        XCTAssertTrue(connection.retryPending, "recovery stays armed")
        XCTAssertEqual(connection.connected(hasLoadedHome: true, homeIsForAnotherServer: false), .startLoad)
    }

    func testANewerRetrySupersedesTheOlderTimer() {
        var connection = CarPlayHomeConnection()
        let first = connection.retryBegan()
        let second = connection.retryBegan()
        XCTAssertFalse(connection.timerMayAct(first))
        XCTAssertTrue(connection.timerMayAct(second))
    }

    func testACarPlayDisconnectDropsThePendingRetry() {
        var connection = CarPlayHomeConnection()
        let attempt = connection.retryBegan()
        connection.sceneChanged()
        XCTAssertFalse(connection.timerMayAct(attempt))
        XCTAssertEqual(connection.connected(hasLoadedHome: false, homeIsForAnotherServer: false), .none)
    }

    func testAConnectionWithNoRetryOnlyReloadsForAnotherServer() {
        let connection = CarPlayHomeConnection()
        XCTAssertEqual(connection.connected(hasLoadedHome: true, homeIsForAnotherServer: false), .none)
        XCTAssertEqual(connection.connected(hasLoadedHome: true, homeIsForAnotherServer: true), .reloadForNewServer)
        // Before the first load the first-connect path loads Home.
        XCTAssertEqual(connection.connected(hasLoadedHome: false, homeIsForAnotherServer: true), .none)
    }
}

/// How the Home metadata replies are read: a failed request (nil) against a
/// real, empty answer ([]). Reply shapes are what LMS sends.
final class CarPlayHomeReplyTests: XCTestCase {

    private func json(_ text: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    @MainActor
    func testAnAlbumsReplyParses() {
        let reply = json(#"{"method":"slim.request","id":1,"result":{"count":22,"albums_loop":[{"id":23,"year":0,"artist":"AlcxProbe","album":"AlcxProbe"},{"id":"22","album":"DSDProbe","artist":"extra","artwork_track_id":"ab12"}]}}"#)
        let albums = CarPlaySceneDelegate.homeAlbums(fromResponse: reply)
        XCTAssertEqual(albums?.map(\.id), ["23", "22"])
        XCTAssertEqual(albums?.map(\.name), ["AlcxProbe", "DSDProbe"])
        XCTAssertEqual(albums?.last?.artworkTrackId, "ab12")
    }

    @MainActor
    func testAnEmptyAnswerHasNoLoopKeyAndIsNotAFailure() {
        // LMS: albums with no match, playlists with none.
        XCTAssertEqual(CarPlaySceneDelegate.homeAlbums(fromResponse: json(#"{"id":1,"result":{"count":0}}"#))?.count, 0)
        XCTAssertEqual(CarPlaySceneDelegate.loop("playlists_loop", in: json(#"{"id":1,"result":{}}"#))?.count, 0)
    }

    @MainActor
    func testAReplyWithoutAResultIsAFailure() {
        // What sendJSONRPCCommandDirect hands back on a network / HTTP / JSON error.
        XCTAssertNil(CarPlaySceneDelegate.homeAlbums(fromResponse: [:]))
        XCTAssertNil(CarPlaySceneDelegate.loop("playlists_loop", in: [:]))
        XCTAssertNil(CarPlaySceneDelegate.loop("playlists_loop", in: json(#"{"id":1,"error":"nope"}"#)))
    }

    @MainActor
    func testAPlaylistsReplyKeepsItsRows() {
        let reply = json(#"{"id":1,"result":{"count":1,"playlists_loop":[{"id":5,"playlist":"Mix"}]}}"#)
        XCTAssertEqual(CarPlaySceneDelegate.loop("playlists_loop", in: reply)?.count, 1)
    }
}
