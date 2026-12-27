import XCTest
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Choosing a song in a saved playlist starts that song, with shuffle on too.
/// The commands were checked against LMS 9.2; here a server on 127.0.0.1
/// notes which one is sent. The shared SettingsManager's server address is
/// changed in memory only and put back.
final class SavedPlaylistPlayTests: XCTestCase {

    private let settings = SettingsManager.shared
    private var saved: (host: String, port: Int, https: Bool, active: SettingsManager.ServerType)?
    private var web: WebServer!
    private var coordinator: SlimProtoCoordinator!

    override func setUp() async throws {
        try await super.setUp()
        saved = (settings.serverHost, settings.serverWebPort, settings.serverWebUseHTTPS, settings.currentActiveServer)
        web = try WebServer()
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false
        coordinator = SlimProtoCoordinator(audioManager: AudioManager.shared)
    }

    override func tearDown() async throws {
        coordinator = nil
        web?.stop()
        if let saved {
            settings.serverHost = saved.host
            settings.serverWebPort = saved.port
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
        }
        try await super.tearDown()
    }

    /// The commands sent for the fourth song of playlist 7, on a player with this shuffle setting.
    private func commands(shuffle: String) throws -> [NSArray] {
        let mark = web.requestCount
        web.respond { $0.contains("shuffle") ? (200, #"{"result":{"_shuffle":\#(shuffle)}}"#) : nil }
        let answered = expectation(description: "answered")
        coordinator.playSavedPlaylist(id: "7", at: 3, player: "02:00:00:00:00:01") { _ in answered.fulfill() }
        wait(for: [answered], timeout: 10)
        return try sent(since: mark)
    }

    private func sent(since mark: Int) throws -> [NSArray] {
        try web.requests(since: mark).compactMap { body in
            let json = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            let params = json?["params"] as? [Any]
            return params?.first as? String == "02:00:00:00:00:01" ? params?.last as? NSArray : nil
        }
    }

    /// Only the question comes before the load: the shuffle setting stays as it is.
    func testWithShuffleOnTheChosenSongStarts() throws {
        for shuffle in ["1", "\"1\"", "\"2\""] {
            XCTAssertEqual(try commands(shuffle: shuffle), [
                ["playlist", "shuffle", "?"],
                ["browselibrary", "playlist", "playall", "mode:playlistTracks", "playlist_id:7", "library_id:-1", "playIndex:3"],
            ])
        }
    }

    func testWithShuffleOffThePlaylistKeepsItsName() throws {
        XCTAssertEqual(try commands(shuffle: "\"0\""), [
            ["playlist", "shuffle", "?"],
            ["playlist", "loadtracks", "playlist.id=7", "", "", 3],
        ])
    }

    /// The other server has another playlist under the same id.
    func testNothingIsLoadedAfterAServerSwitch() throws {
        let other = try WebServer()
        defer { other.stop() }
        web.holdRequests(containing: "shuffle")
        let answered = expectation(description: "answered")
        coordinator.playSavedPlaylist(id: "7", at: 3, player: "02:00:00:00:00:01") { response in
            XCTAssertTrue(response.isEmpty)
            answered.fulfill()
        }
        let deadline = Date().addingTimeInterval(4)
        while web.heldCount == 0, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        settings.serverWebPort = other.port
        web.releaseHeld(with: #"{"result":{"_shuffle":"0"}}"#)
        wait(for: [answered], timeout: 10)
        XCTAssertFalse(other.requests(since: 0).contains { $0.contains("loadtracks") })
    }

    #if os(tvOS)
    /// The list shows songs the player's virtual library hides, so the queue
    /// must be loaded with them: `play_index` counts them.
    func testAnAlbumSongIsPlayedFromTheWholeAlbum() throws {
        BuiltinTrackListView.Source.album(id: "5", title: "").play(at: 3, player: "02:00:00:00:00:01", on: coordinator)
        let deadline = Date().addingTimeInterval(5)
        while try sent(since: 0).isEmpty, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(try sent(since: 0), [["playlistcontrol", "cmd:load", "album_id:5", "play_index:3", "library_id:-1"]])
    }
    #endif
}
