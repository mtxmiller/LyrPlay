import XCTest
@testable import LMS_StreamTest

/// The lock screen / CarPlay / tvOS text built from a `status` playlist_loop entry
/// (GH PR #169). Field shapes match what LMS 9.2 returns for each source.
final class NowPlayingTextTests: XCTestCase {

    private func text(_ track: [String: Any]) -> (title: String, artist: String, album: String) {
        SlimProtoCoordinator.nowPlayingText(from: track)
    }

    func testLocalTrackUsesItsTags() {
        let t = text(["title": "Silent Night", "albumartist": "Michael Bublé", "album": "Christmas"])
        XCTAssertEqual(t.title, "Silent Night")
        XCTAssertEqual(t.artist, "Michael Bublé")
        XCTAssertEqual(t.album, "Christmas")
    }

    func testArtistPreferredOverAlbumArtist() {
        XCTAssertEqual(text(["title": "x", "artist": "A", "albumartist": "B"]).artist, "A")
    }

    func testUntaggedFileShowsNoPlaceholders() {
        let t = text(["title": "01 Track"])
        XCTAssertEqual(t.artist, "")
        XCTAssertEqual(t.album, "")
    }

    func testRadioShowsStationNameAsAlbum() {
        // Station sends "Artist - Song"; LMS splits it and adds the station as remote_title.
        let t = text(["title": "Song", "artist": "Artist", "remote_title": "Radio Station", "remote": 1])
        XCTAssertEqual(t.album, "Radio Station")
    }

    func testRadioStationNameNotRepeatedWhenItIsTheTitle() {
        let t = text(["title": "Radio Station", "remote_title": "Radio Station", "remote": 1])
        XCTAssertEqual(t.title, "Radio Station")
        XCTAssertEqual(t.album, "")
    }

    func testRealAlbumWinsOverStationName() {
        XCTAssertEqual(text(["title": "x", "album": "Album", "remote_title": "Station"]).album, "Album")
    }

    func testRadioWithoutStreamTitleShowsStationOnce() {
        // No stream metadata: LMS omits remote_title and the title is the station name.
        let t = text(["title": "Radio Station", "remote": 1])
        XCTAssertEqual(t.title, "Radio Station")
        XCTAssertEqual(t.artist, "")
        XCTAssertEqual(t.album, "")
    }

    func testTitleFallsBackWhenMissing() {
        XCTAssertEqual(text([:]).title, "LyrPlay")
        XCTAssertEqual(text(["track": "T"]).title, "T")
    }
}
