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

/// `duration` in a status playlist_loop entry: a number for library tracks, a
/// string for some remote sources (bd wma2; Radio Paradise and SomaFM on lms-test).
final class DurationValueTests: XCTestCase {
    func testNumber() {
        XCTAssertEqual(SlimProtoCoordinator.durationValue(228.893), 228.893)
        XCTAssertEqual(SlimProtoCoordinator.durationValue(227), 227)
    }

    func testStringFromRemoteSource() {
        XCTAssertEqual(SlimProtoCoordinator.durationValue("227"), 227)
        XCTAssertEqual(SlimProtoCoordinator.durationValue("0"), 0)
    }

    func testFromParsedJSON() throws {
        let json = #"{"a": 228.893, "b": "227", "c": 312}"#.data(using: .utf8)!
        let d = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(SlimProtoCoordinator.durationValue(d["a"]), 228.893)
        XCTAssertEqual(SlimProtoCoordinator.durationValue(d["b"]), 227)
        XCTAssertEqual(SlimProtoCoordinator.durationValue(d["c"]), 312)
    }

    func testMissingOrJunk() {
        XCTAssertNil(SlimProtoCoordinator.durationValue(nil))
        XCTAssertNil(SlimProtoCoordinator.durationValue(""))
        XCTAssertNil(SlimProtoCoordinator.durationValue("n/a"))
    }
}
