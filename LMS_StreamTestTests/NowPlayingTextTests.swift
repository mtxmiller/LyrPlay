import XCTest
@testable import LMS_StreamTest

/// The lock screen / CarPlay / tvOS text built from a `status` playlist_loop entry
/// (GH PR #169). Field shapes match what LMS 9.2 returns for our status request
/// (`tags:cdegilopqrstuyAABEGIKNPSTV`): no `remote` field (no `x` tag), and a
/// radio duration that arrives as the string "0".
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
        // Real SomaFM Groove Salad status from lms-test, 2026-12-19.
        let t = text(["title": "Bam", "artist": "Aes Dana", "remote_title": "Groove Salad", "duration": "0"])
        XCTAssertEqual(t.title, "Bam")
        XCTAssertEqual(t.artist, "Aes Dana")
        XCTAssertEqual(t.album, "Groove Salad")
    }

    func testRadioStationNameNotRepeatedWhenItIsTheTitle() {
        let t = text(["title": "Radio Station", "remote_title": "Radio Station", "duration": "0"])
        XCTAssertEqual(t.title, "Radio Station")
        XCTAssertEqual(t.album, "")
    }

    func testRealAlbumWinsOverStationName() {
        XCTAssertEqual(text(["title": "x", "album": "Album", "remote_title": "Station"]).album, "Album")
    }

    func testRadioWithoutStreamTitleShowsStationOnce() {
        // No stream metadata: LMS omits remote_title and the title is the station name.
        let t = text(["title": "Radio Station", "duration": "0"])
        XCTAssertEqual(t.title, "Radio Station")
        XCTAssertEqual(t.artist, "")
        XCTAssertEqual(t.album, "")
    }

    func testEmptyAlbumFallsBackToStation() {
        XCTAssertEqual(text(["title": "x", "album": "", "remote_title": "Station"]).album, "Station")
    }

    func testEmptyStationIgnored() {
        XCTAssertEqual(text(["title": "x", "remote_title": ""]).album, "")
    }

    func testTitleFallsBackWhenMissing() {
        XCTAssertEqual(text([:]).title, "LyrPlay")
        XCTAssertEqual(text(["track": "T"]).title, "T")
    }
}
