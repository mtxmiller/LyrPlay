import XCTest
@testable import LMS_StreamTest

/// `CarPlaySceneDelegate.primaryArtistID(_:)` decides whether the Now Playing
/// artist line is tappable and which artist it opens (bd 40ab).
final class CarPlayNowPlayingArtistTests: XCTestCase {

    func testNumberAndString() {
        XCTAssertEqual(CarPlaySceneDelegate.primaryArtistID(42), "42")
        XCTAssertEqual(CarPlaySceneDelegate.primaryArtistID("42"), "42")
    }

    func testSeveralArtistsOpensTheFirst() {
        XCTAssertEqual(CarPlaySceneDelegate.primaryArtistID("12,7"), "12")
        XCTAssertEqual(CarPlaySceneDelegate.primaryArtistID(" 12 , 7"), "12")
    }

    func testNoArtistForStreams() {
        XCTAssertNil(CarPlaySceneDelegate.primaryArtistID(nil))
        XCTAssertNil(CarPlaySceneDelegate.primaryArtistID(""))
        XCTAssertNil(CarPlaySceneDelegate.primaryArtistID("0"))
        XCTAssertNil(CarPlaySceneDelegate.primaryArtistID(0))
    }
}
