import XCTest
@testable import LMS_StreamTest

/// `CarPlaySceneDelegate.pushAction` — what a push does at CarPlay's
/// 5-template cap. `true` in a stack is Now Playing.
final class CarPlayStackCapTests: XCTestCase {

    private func action(_ stack: [Bool], inFlight: Int = 0, nowPlaying: Bool = false,
                        replace: Bool = true) -> CarPlaySceneDelegate.PushAction {
        CarPlaySceneDelegate.pushAction(stack: stack, inFlight: inFlight,
                                        pushingNowPlaying: nowPlaying, replaceAtCap: replace)
    }

    func testRoomLeftPushes() {
        XCTAssertEqual(action([false, false, false]), .push)
        XCTAssertEqual(action([false, false, false, true]), .push)       // Now Playing in stack: cap 5
    }

    func testArtistsBToAlbumReplacesTheArtist() {
        // Home, Artists, B, Benson Boone → album tracks
        XCTAssertEqual(action([false, false, false, false]), .replaceTop)
    }

    func testFullStackWithNowPlayingBelowReplaces() {
        XCTAssertEqual(action([false, false, true, false, false]), .replaceTop)
    }

    func testNeverPopsNowPlayingIntoACrashShape() {
        // Popping Now Playing leaves 4 lists with the cap back at 4: no room.
        XCTAssertEqual(action([false, false, false, false, true]), .refuse)
    }

    func testNowPlayingPushNeverReplaces() {
        XCTAssertEqual(action([false, false, false, false], nowPlaying: true), .push)
        XCTAssertEqual(action([false, false, false, false, false], nowPlaying: true), .refuse)
    }

    func testNoReplaceWhileAPushIsInFlight() {
        XCTAssertEqual(action([false, false, false], inFlight: 1), .refuse)
    }

    func testRetryAfterReplaceDoesNotReplaceAgain() {
        XCTAssertEqual(action([false, false, false, false], replace: false), .refuse)
    }

    func testNowPlayingJustUnderTheTopReplaces() {
        XCTAssertEqual(action([false, false, false, true, false]), .replaceTop)
    }

    func testNowPlayingInStackWithAPushInFlight() {
        XCTAssertEqual(action([false, true, false, false], inFlight: 1), .refuse)
    }

    func testRetryThatFitsPushes() {
        XCTAssertEqual(action([false, false, false], replace: false), .push)
    }

    func testOnlyThePushOpenedFromTheTopScreenMayReplace() {
        let artist = NSObject(), other = NSObject()
        XCTAssertTrue(CarPlaySceneDelegate.mayReplace(top: artist, from: artist))
        XCTAssertFalse(CarPlaySceneDelegate.mayReplace(top: other, from: artist))   // late reply
        XCTAssertFalse(CarPlaySceneDelegate.mayReplace(top: artist, from: nil))     // error screens, retries
    }
}
