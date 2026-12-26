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
            return ["playlistcontrol", "playlist", "play", "button", "stop"].contains(name) && command.last as? String != "?"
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
}
