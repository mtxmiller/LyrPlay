import XCTest
@testable import LMS_StreamTest

/// One cover download per album, not one per track, in CarPlay's track lists.
final class CoverRequestTests: XCTestCase {

    /// LMS: `c` is coverid, `C` is compilation. With `C` every row fell back to
    /// its track id, a different URL for the same picture.
    func testTrackListsAskForCoverID() {
        for tags in [CarPlaySceneDelegate.playlistTrackTags, CarPlaySceneDelegate.upNextTags,
                     CarPlaySceneDelegate.albumTrackTags] {
            XCTAssertTrue(tags.hasPrefix("tags:"))
            XCTAssertTrue(tags.dropFirst(5).contains("c"), tags)
            XCTAssertFalse(tags.contains("C"), tags)
        }
    }

    /// The cover key of a row is `artworkURL ?? id`.
    func testCoverKeyForEachCoverIDShape() {
        let rows: [[String: Any]] = [
            ["id": 1, "title": "a", "coverid": "0a1b2c3d"],
            ["id": 2, "title": "b", "coverid": "0a1b2c3d"],
            ["id": 3, "title": "own embedded cover", "coverid": "4e5f6071"],
            ["id": 4, "title": "no cover"],
            ["id": 5, "title": "empty", "coverid": ""],
            ["id": 6, "title": "number", "coverid": 12345678],
            ["id": -7, "title": "remote", "coverid": "-7"],
            ["id": "-8", "title": "remote, number", "coverid": -8]
        ]
        XCTAssertEqual(PlaylistTrack.parseLoop(rows).map { $0.artworkURL ?? $0.id },
                       ["0a1b2c3d", "0a1b2c3d", "4e5f6071", "4", "5", "6", "-7", "-8"])
    }
}
