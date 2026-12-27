import XCTest
@testable import LMS_StreamTest

/// `CarPlayHomeRefresh` — which replies of a CarPlay Home load may touch the
/// screen, and when rows, the error and thumbnails are shown (bd 92bz.9).
final class CarPlayHomeRefreshTests: XCTestCase {

    // MARK: Rows

    func testRowsShowWhenTheLastMetadataReplyLands() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        XCTAssertEqual(refresh.metadataArrived(.newMusic, isEmpty: false, id: id), .store)
        XCTAssertEqual(refresh.metadataArrived(.playlists, isEmpty: false, id: id), .store)
        XCTAssertEqual(refresh.metadataArrived(.randomReleases, isEmpty: false, id: id), .showRows)
    }

    func testAnEmptyLibraryStillShowsHome() {
        // All three answered in time with nothing: Home without album rows, as before.
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.metadataArrived(.newMusic, isEmpty: true, id: id)
        _ = refresh.metadataArrived(.randomReleases, isEmpty: true, id: id)
        XCTAssertEqual(refresh.metadataArrived(.playlists, isEmpty: true, id: id), .showRows)
    }

    func testASecondReplyForTheSamePartIsIgnored() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.metadataArrived(.newMusic, isEmpty: false, id: id)
        XCTAssertEqual(refresh.metadataArrived(.newMusic, isEmpty: false, id: id), .ignore)
    }

    // MARK: Deadline

    func testDeadlineWithNothingShowsTheError() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: false), .showError)
    }

    func testDeadlineWithSomeContentShowsRows() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.metadataArrived(.newMusic, isEmpty: false, id: id)
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: true), .showRows)
    }

    func testDeadlineAfterAllRepliesDoesNothing() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        for part in CarPlayHomeRefresh.Part.allCases {
            _ = refresh.metadataArrived(part, isEmpty: false, id: id)
        }
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: true), .ignore)
    }

    func testDeadlineFiresOnce() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.metadataDeadlinePassed(id: id, haveContent: false)
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: false), .ignore)
    }

    func testLateReplyWithContentUpdatesTheRows() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.metadataArrived(.newMusic, isEmpty: false, id: id)
        _ = refresh.metadataDeadlinePassed(id: id, haveContent: true)
        XCTAssertEqual(refresh.metadataArrived(.playlists, isEmpty: false, id: id), .showRows)
    }

    func testLateReplyWithContentReplacesTheError() {
        // Same load, real data: the server answered after all.
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: false), .showError)
        XCTAssertEqual(refresh.metadataArrived(.newMusic, isEmpty: false, id: id), .showRows)
    }

    func testLateEmptyReplyLeavesTheErrorScreenAlone() {
        // The reported bug: after the timeout the old worker carried on and
        // replaced the error screen with an empty Home.
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: false), .showError)
        for part in CarPlayHomeRefresh.Part.allCases {
            XCTAssertEqual(refresh.metadataArrived(part, isEmpty: true, id: id), .ignore)
        }
    }

    func testLateEmptyReplyDoesNotEmptyAShownRow() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.metadataArrived(.newMusic, isEmpty: false, id: id)
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: true), .showRows)
        XCTAssertEqual(refresh.metadataArrived(.randomReleases, isEmpty: true, id: id), .ignore)
    }

    // MARK: Stale loads

    func testAnOlderLoadMayNotTouchAnything() {
        var refresh = CarPlayHomeRefresh()
        let old = refresh.begin()
        let new = refresh.begin()
        XCTAssertFalse(refresh.isCurrent(old))
        XCTAssertTrue(refresh.isCurrent(new))
        XCTAssertEqual(refresh.metadataArrived(.newMusic, isEmpty: false, id: old), .ignore)
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: old, haveContent: false), .ignore)
        XCTAssertEqual(refresh.thumbnailArrived(for: .newMusic, id: old), .ignore)
        XCTAssertEqual(refresh.takeRowsNeedingImages(id: old), [])
    }

    func testAStaleReplyDoesNotCountForTheNewLoad() {
        var refresh = CarPlayHomeRefresh()
        let old = refresh.begin()
        let new = refresh.begin()
        _ = refresh.metadataArrived(.newMusic, isEmpty: false, id: new)
        _ = refresh.metadataArrived(.randomReleases, isEmpty: false, id: new)
        XCTAssertEqual(refresh.metadataArrived(.playlists, isEmpty: false, id: old), .ignore)
        XCTAssertEqual(refresh.metadataArrived(.playlists, isEmpty: false, id: new), .showRows)
    }

    func testAStaleDeadlineDoesNotEndTheNewLoad() {
        var refresh = CarPlayHomeRefresh()
        let old = refresh.begin()
        let new = refresh.begin()
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: old, haveContent: false), .ignore)
        // The new load still waits for all three.
        XCTAssertEqual(refresh.metadataArrived(.newMusic, isEmpty: true, id: new), .store)
    }

    func testDisconnectMakesTheLoadStale() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        refresh.invalidate()
        XCTAssertFalse(refresh.isCurrent(id))
        XCTAssertEqual(refresh.metadataArrived(.newMusic, isEmpty: false, id: id), .ignore)
        XCTAssertEqual(refresh.metadataDeadlinePassed(id: id, haveContent: false), .ignore)
        XCTAssertEqual(refresh.thumbnailArrived(for: .newMusic, id: id), .ignore)
    }

    // MARK: Thumbnails

    func testThumbnailsLandingTogetherShareOneRowUpdate() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        XCTAssertEqual(refresh.thumbnailArrived(for: .newMusic, id: id), .storeAndScheduleUpdate)
        XCTAssertEqual(refresh.thumbnailArrived(for: .newMusic, id: id), .store)
        XCTAssertEqual(refresh.thumbnailArrived(for: .randomReleases, id: id), .store)
        XCTAssertEqual(refresh.takeRowsNeedingImages(id: id), [.newMusic, .randomReleases])
    }

    func testAThumbnailAfterAnUpdateSchedulesTheNext() {
        var refresh = CarPlayHomeRefresh()
        let id = refresh.begin()
        _ = refresh.thumbnailArrived(for: .newMusic, id: id)
        _ = refresh.takeRowsNeedingImages(id: id)
        XCTAssertEqual(refresh.thumbnailArrived(for: .randomReleases, id: id), .storeAndScheduleUpdate)
        XCTAssertEqual(refresh.takeRowsNeedingImages(id: id), [.randomReleases])
    }

    func testANewLoadDropsTheOldLoadsScheduledUpdate() {
        var refresh = CarPlayHomeRefresh()
        let old = refresh.begin()
        _ = refresh.thumbnailArrived(for: .newMusic, id: old)
        let new = refresh.begin()
        XCTAssertEqual(refresh.takeRowsNeedingImages(id: old), [])
        // The new load schedules its own.
        XCTAssertEqual(refresh.thumbnailArrived(for: .newMusic, id: new), .storeAndScheduleUpdate)
    }
}
