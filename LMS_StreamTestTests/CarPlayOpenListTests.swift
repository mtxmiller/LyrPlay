import XCTest
import CarPlay
@testable import LMS_StreamTest

/// Opening an album or a playlist in CarPlay only shows it: nothing but a tap
/// that means play may replace the queue. The server and the screen stack are
/// faked; the scene delegate, coordinator and lists are real.
@MainActor
final class CarPlayOpenListTests: XCTestCase {

    private let settings = SettingsManager.shared
    private var saved: (host: String, web: Int, https: Bool, active: SettingsManager.ServerType)!
    private var web: WebServer!
    private var otherServers: [WebServer] = []
    private var carPlay: FakeInterfaceController!
    private var scene: CarPlaySceneDelegate!

    private let playlist = Playlist(id: "7", name: "Mix", originalNumericId: 7)
    private let album = Album(id: "9", name: "Blue", artist: "Someone", artworkTrackId: nil, artwork: nil)

    override func setUp() async throws {
        try await super.setUp()
        if AudioManager.shared.slimClient == nil {
            AudioManager.shared.setSlimClient(SlimProtoCoordinator(audioManager: AudioManager.shared))
        }
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        saved = (settings.serverHost, settings.serverWebPort, settings.serverWebUseHTTPS, settings.currentActiveServer)
        web = try WebServer()
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false
        carPlay = FakeInterfaceController.make(root: CPListTemplate(title: "Home", sections: []))
        scene = CarPlaySceneDelegate()
        scene.interfaceController = carPlay
        scene.coverFetch = { _, _ in { } }
    }

    override func tearDown() async throws {
        web?.stop()
        otherServers.forEach { $0.stop() }
        if let saved {
            settings.serverHost = saved.host
            settings.serverWebPort = saved.web
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
        }
        try await super.tearDown()
    }

    private func answer(_ json: String, status: Int = 200) {
        web.respond { _ in (status, json) }
    }

    /// Runs `open`, waits for the screen it leads to and returns that screen's row texts.
    private func rows(after open: () -> Void) throws -> [String] {
        let before = carPlay.topTemplate
        open()
        let deadline = Date().addingTimeInterval(8)
        while carPlay.topTemplate === before, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        // A queue load would follow the answer at once.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(carPlay.topTemplate === before, "no screen was shown")
        XCTAssertEqual(queueCommands, [], "the queue was changed")
        return shownRows.compactMap { $0.text }
    }

    /// Every command sent to any server that plays or changes the queue.
    private var queueCommands: [String] {
        let bodies = web.requests(since: 0) + otherServers.flatMap { $0.requests(since: 0) }
        return bodies.filter { body in
            let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
            guard let command = (json?["params"] as? [Any])?.last as? [Any], let name = command.first as? String else { return false }
            return ["playlistcontrol", "playlist", "play", "button", "stop", "hitsplaylist"].contains(name) && command.last as? String != "?"
        }
    }

    /// Another server becomes the active one. It has a list for every id.
    private func switchServer() throws {
        let other = try WebServer()
        otherServers.append(other)
        other.respond { _ in (200, #"{"result":{"count":1,"titles_loop":[{"id":1,"title":"Wrong"}],"playlisttracks_loop":[{"id":1,"title":"Wrong","playlist index":0}]}}"#) }
        settings.serverWebPort = other.port
    }

    private var shownRows: [CPListItem] {
        ((carPlay.topTemplate as? CPListTemplate)?.sections ?? []).flatMap { $0.items }.compactMap { $0 as? CPListItem }
    }

    private func tap(_ text: String, completion: @escaping () -> Void = {}) {
        guard let row = shownRows.first(where: { $0.text == text }) else { return XCTFail("no row \(text)") }
        row.handler?(row, completion)
    }

    /// The command a tap that plays sends to LMS.
    private func commandAfterTapping(_ text: String) -> NSArray? {
        let mark = queueCommands.count
        tap(text)
        let deadline = Date().addingTimeInterval(5)
        while queueCommands.count == mark, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard queueCommands.count > mark,
              let json = try? JSONSerialization.jsonObject(with: Data(queueCommands[mark].utf8)) as? [String: Any] else { return nil }
        return (json["params"] as? [Any])?.last as? NSArray
    }

    func testAPlaylistThatFailsToLoadCanBeTriedAgain() throws {
        answer("busy", status: 503)
        XCTAssertEqual(try rows { scene.handlePlaylistSelection(playlist: playlist) }, ["Couldn't load"])

        answer(#"{"result":{"count":1,"playlisttracks_loop":[{"id":1,"title":"One","playlist index":0}]}}"#)
        XCTAssertEqual(try rows { tap("Couldn't load") }, ["Play All", "One"])
        XCTAssertEqual(carPlay.templates.count, 2, "the list takes the failed page's place")
    }

    func testAnEmptyPlaylistSaysSo() throws {
        answer(#"{"result":{"count":0}}"#)
        XCTAssertEqual(try rows { scene.handlePlaylistSelection(playlist: playlist) }, ["No tracks"])
    }

    func testAnAlbumThatFailsToLoadCanBeTriedAgain() throws {
        answer("busy", status: 503)
        XCTAssertEqual(try rows { scene.playAlbum(album) }, ["Couldn't load"])

        answer(#"{"result":{"count":1,"titles_loop":[{"id":1,"title":"One"}]}}"#)
        XCTAssertEqual(try rows { tap("Couldn't load") }, ["Go to Artist", "One"])
        XCTAssertEqual(carPlay.templates.count, 2, "the list takes the failed page's place")
    }

    func testAnAlbumWithoutTracksSaysSo() throws {
        answer(#"{"result":{"count":0}}"#)
        XCTAssertEqual(try rows { scene.playAlbum(album) }, ["No tracks"])
    }

    func testACountWithoutTracksIsAFailure() throws {
        answer(#"{"result":{"count":12}}"#)
        XCTAssertEqual(try rows { scene.handlePlaylistSelection(playlist: playlist) }, ["Couldn't load"])
        XCTAssertEqual(try rows { scene.playAlbum(album) }, ["Couldn't load"])
    }

    /// The list shows songs the player's virtual library hides, so the queue
    /// must be loaded with them: the song's place counts them.
    func testAnAlbumSongIsPlayedFromTheWholeAlbum() throws {
        answer(#"{"result":{"count":2,"titles_loop":[{"id":1,"title":"One"},{"id":2,"title":"Two"}]}}"#)
        _ = try rows { scene.playAlbum(album) }
        XCTAssertEqual(commandAfterTapping("Two"),
                       ["playlistcontrol", "cmd:load", "album_id:9", "play_index:1", "library_id:-1"])
    }

    func testAPlaylistSongIsPlayedFromTheWholePlaylist() throws {
        answer(#"{"result":{"count":2,"playlisttracks_loop":[{"id":1,"title":"One","playlist index":0},{"id":2,"title":"Two","playlist index":1}]}}"#)
        _ = try rows { scene.handlePlaylistSelection(playlist: playlist) }
        XCTAssertEqual(commandAfterTapping("Two"), ["playlist", "loadtracks", "playlist.id=7", "", "", 1])
    }

    func testAPlaylistWhoseIdIsTextOpensToItsTracks() throws {
        answer(#"{"result":{"count":1,"playlisttracks_loop":[{"id":1,"title":"One","playlist index":0}]}}"#)
        let playlist = try XCTUnwrap(Playlist.parseLoop([["id": "7", "playlist": "Mix", "url": "file:///mix.m3u"]]).first)
        XCTAssertEqual(try rows { scene.handlePlaylistSelection(playlist: playlist) }, ["Play All", "One"])
    }

    func testAPlaylistWithoutAUsableIdDoesNotStart() throws {
        let playlist = Playlist(id: "file:///mix.m3u", name: "Mix", url: "file:///mix.m3u")
        XCTAssertEqual(try rows { scene.handlePlaylistSelection(playlist: playlist) }, ["Couldn't load"])
    }

    func testTryingAgainAfterAServerSwitchShowsNothingOfTheOtherServer() throws {
        answer("busy", status: 503)
        for open in [{ self.scene.playAlbum(self.album) }, { self.scene.handlePlaylistSelection(playlist: self.playlist) }] {
            settings.serverWebPort = web.port
            XCTAssertEqual(try rows(after: open), ["Couldn't load"])
            try switchServer()
            XCTAssertEqual(try rows { tap("Couldn't load") }, ["The server changed"])
        }
    }

    func testTapsInAListOfAnotherServerNeitherPlayNorShow() throws {
        answer(#"{"result":{"count":9,"titles_loop":[{"id":1,"title":"One"}],"playlisttracks_loop":[{"id":1,"title":"One","playlist index":0}]}}"#)
        for text in ["Play All", "One", "More (8 remaining)"] {
            settings.serverWebPort = web.port
            _ = try rows { scene.handlePlaylistSelection(playlist: playlist) }
            try switchServer()
            XCTAssertEqual(try rows { tap(text) }, ["The server changed"], text)
            carPlay.popToRootTemplate(animated: false, completion: nil)
        }
        settings.serverWebPort = web.port
        _ = try rows { scene.playAlbum(album) }
        try switchServer()
        XCTAssertEqual(try rows { tap("One") }, ["The server changed"])
    }

    /// Shows an artist's albums, with the Hits rows, from the first server.
    private func openArtist() throws {
        settings.serverWebPort = web.port
        web.respond { body in
            if body.contains(#""can""#) { return (200, #"{"result":{"_can":1}}"#) }
            if body.contains("artistinfo") {
                return (200, #"{"result":{"item_loop":[{"text":"Hits","actions":{"go":{"params":{"item_id":"5"}}}}]}}"#)
            }
            return (200, #"{"result":{"count":0}}"#)
        }
        let shown = try rows { scene.showArtistAlbums(artist: Artist(id: "3", name: "Someone", albumCount: nil), server: settings.serverToken) }
        XCTAssertTrue(shown.contains("Play Hits + Similar"), "precondition: \(shown)")
    }

    private func waitForHeldRequest(at server: WebServer) {
        let deadline = Date().addingTimeInterval(4)
        while server.heldCount == 0, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(server.heldCount, 1, "precondition: the request is waiting for its answer")
    }

    func testHitsOfAnotherServersArtistAreNotPlayed() throws {
        for text in ["Play Hits", "Play Hits + Similar"] {
            try openArtist()
            try switchServer()
            XCTAssertEqual(try rows { tap(text) }, ["The server changed"], text)
            carPlay.popToRootTemplate(animated: false, completion: nil)
        }

        // Between the requests of Hits + Similar.
        try openArtist()
        web.holdRequests(containing: "artistinfo")
        tap("Play Hits + Similar")
        waitForHeldRequest(at: web)
        try switchServer()
        let menu = #"{"result":{"item_loop":[{"text":"Hits","actions":{"go":{"params":{"item_id":"5"}}}}]}}"#
        XCTAssertEqual(try rows { web.releaseHeld(with: menu) }, ["The server changed"])
        carPlay.popToRootTemplate(animated: false, completion: nil)

        // While the artist's screen still asks for the plugin.
        settings.serverWebPort = web.port
        web.holdRequests(containing: #""can""#)
        scene.showArtistAlbums(artist: Artist(id: "3", name: "Someone", albumCount: nil), server: settings.serverToken)
        waitForHeldRequest(at: web)
        try switchServer()
        XCTAssertEqual(try rows { web.releaseHeld(with: #"{"result":{"_can":1}}"#) }, ["The server changed"])

        XCTAssertEqual(otherServers.flatMap { $0.requests(since: 0) }.filter { $0.contains("artist_id") }, [], "the other server was asked")
    }

    func testAListIsNotAskedFromAnotherServerEvenIfTheFirstOneReturns() throws {
        let opens = [
            ("More (8 remaining)", "tracks", { self.scene.handlePlaylistSelection(playlist: self.playlist) }),
            ("Couldn't load", "tracks", { self.scene.handlePlaylistSelection(playlist: self.playlist) }),
            ("Couldn't load", "titles", { self.scene.playAlbum(self.album) })
        ]
        for (text, marker, open) in opens {
            settings.serverWebPort = web.port
            if text == "Couldn't load" {
                answer("busy", status: 503)
            } else {
                answer(#"{"result":{"count":9,"playlisttracks_loop":[{"id":1,"title":"One","playlist index":0}]}}"#)
            }
            XCTAssertTrue(try rows(after: open).contains(text), "precondition")
            try switchServer()
            let other = try XCTUnwrap(otherServers.last)
            XCTAssertEqual(try rows {
                other.holdRequests(containing: marker)
                tap(text)
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                settings.serverWebPort = web.port
                other.releaseHeld(with: #"{"result":{"count":1,"titles_loop":[{"id":1,"title":"Wrong"}],"playlisttracks_loop":[{"id":1,"title":"Wrong","playlist index":0}]}}"#)
            }, ["The server changed"], text)
            carPlay.popToRootTemplate(animated: false, completion: nil)
        }

        // A reload nobody asked for leaves the page alone.
        settings.serverWebPort = web.port
        answer(#"{"result":{"count":1,"playlisttracks_loop":[{"id":1,"title":"One","playlist index":0}]}}"#)
        XCTAssertEqual(try rows { scene.handlePlaylistSelection(playlist: playlist) }, ["Play All", "One"])
        try switchServer()
        scene.sessionConfiguration(CPSessionConfiguration(delegate: scene), limitedUserInterfacesChanged: .lists)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(shownRows.map { $0.text }, ["Play All", "One"])

        XCTAssertEqual(otherServers.flatMap { $0.requests(since: 0) }.filter { $0.contains("tracks") || $0.contains("titles") }, [], "the other server was asked")
    }

    func testTheTryAgainRowIsBusyUntilTheAnswer() throws {
        answer("busy", status: 503)
        _ = try rows { scene.playAlbum(album) }
        web.holdRequests(containing: "titles")
        var done = false
        tap("Couldn't load") { done = true }
        let deadline = Date().addingTimeInterval(4)
        while web.heldCount == 0, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(done)
        web.releaseHeld(with: #"{"result":{"count":0}}"#)
        while !done, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done)
    }

    // MARK: - Pictures of artists and playlists

    /// Answers like a server with one artist that has its own picture and one without.
    private func answerArtists(plugin: Int) {
        web.respond { body in
            if body.contains(#""can""#) { return (200, #"{"result":{"_can":\#(plugin)}}"#) }
            return (200, #"{"result":{"count":2,"artists_loop":[{"id":1,"artist":"Own","portraitid":"ab12"},{"id":2,"artist":"Plain"}]}}"#)
        }
    }

    /// The Home load asks for the plugin, before any artist list opens.
    private func askForPlugin(expecting plugin: Bool) {
        let mark = web.requests(since: 0).count
        scene.checkArtistPhotoPlugin()
        let deadline = Date().addingTimeInterval(4)
        while web.requests(since: 0).count == mark || scene.hasArtistPhotoPlugin != plugin, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(scene.hasArtistPhotoPlugin, plugin, "precondition")
    }

    private var coverPaths: [String?] {
        shownRows.map { ($0.userInfo as? CarPlayRowCover).map { $0.url.path } }
    }

    func testArtistListsShowPhotosWithThePlugin() throws {
        answerArtists(plugin: 1)
        askForPlugin(expecting: true)
        let photos = ["/contributor/ab12/image_200x200_f", "/imageproxy/mai/artist/2/image_200x200_f"]
        XCTAssertEqual(try rows { scene.fetchArtistsForRange(offset: 0, count: 2, title: "A") }, ["Own", "Plain"])
        XCTAssertEqual(coverPaths, photos)
        XCTAssertFalse(shownRows.contains { $0.image == nil }, "a row has no placeholder")

        _ = try rows { scene.showRandomArtists() }
        XCTAssertEqual(Set(coverPaths), Set(photos))
        XCTAssertEqual(web.requests(since: 0).filter { $0.contains("musicartistinfo") }.count, 1, "asked once")
    }

    func testArtistsWithoutAPhotoKeepThePlaceholderWithoutThePlugin() throws {
        answerArtists(plugin: 0)
        askForPlugin(expecting: false)
        _ = try rows { scene.fetchArtistsForRange(offset: 0, count: 2, title: "A") }
        XCTAssertEqual(coverPaths, ["/contributor/ab12/image_200x200_f", nil])
        XCTAssertFalse(shownRows.contains { $0.image == nil }, "a row has no placeholder")
    }

    func testPluginIsAskedAgainOnAnotherServer() throws {
        answerArtists(plugin: 1)
        askForPlugin(expecting: true)
        _ = try rows { scene.fetchArtistsForRange(offset: 0, count: 2, title: "A") }
        let other = try WebServer()
        otherServers.append(other)
        web = { otherServers.append(web); return other }()
        settings.serverWebPort = other.port
        answerArtists(plugin: 0)
        askForPlugin(expecting: false)
        _ = try rows { scene.fetchArtistsForRange(offset: 0, count: 2, title: "A") }
        XCTAssertEqual(coverPaths, ["/contributor/ab12/image_200x200_f", nil])
    }

    func testArtistListsDoNotWaitForThePluginAnswer() throws {
        answerArtists(plugin: 1)
        web.holdRequests(containing: #""can""#)
        XCTAssertEqual(try rows { scene.fetchArtistsForRange(offset: 0, count: 2, title: "A") }, ["Own", "Plain"])
        XCTAssertEqual(web.heldCount, 1, "the plugin was not asked for")
        XCTAssertEqual(coverPaths, ["/contributor/ab12/image_200x200_f", nil])
        web.releaseHeld(with: #"{"result":{"_can":1}}"#)
    }

    func testOnlyTheFirstRowsOfALargePlaylistCollectionLoadCovers() throws {
        for (count, all) in [(100, true), (101, false)] {
            let playlists = (1...count).map { Playlist(id: "\($0)", name: "P\($0)") }
            _ = try rows { scene.displayPlaylists(playlists, server: settings.serverToken) }
            XCTAssertEqual((shownRows.first?.userInfo as? CarPlayRowCover)?.ignoresCap, all, "\(count)")
        }
    }

    func testPlaylistsShowTheirCovers() throws {
        XCTAssertEqual(try rows { scene.displayPlaylists([playlist], server: settings.serverToken) }, ["Mix"])
        XCTAssertEqual(coverPaths, ["/material/playlists/Mix"])
        XCTAssertNotNil(shownRows.first?.image)
    }
}
