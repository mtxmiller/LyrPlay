import XCTest
@testable import LMS_StreamTest

final class VisualizerPresetTests: XCTestCase {

    // MARK: - Forward cycle (RIGHT swipe)

    func testNextCyclesForwardWithWrap() {
        XCTAssertEqual(VisualizerPreset.bloom.next(),       .ledHiFi)
        XCTAssertEqual(VisualizerPreset.ledHiFi.next(),     .winamp)
        XCTAssertEqual(VisualizerPreset.winamp.next(),      .iTunesClean)
        // wrap: iTunesClean → bloom
        XCTAssertEqual(VisualizerPreset.iTunesClean.next(), .bloom)
    }

    // MARK: - Backward cycle (LEFT swipe)

    func testPreviousCyclesBackwardWithWrap() {
        // wrap: bloom → iTunesClean
        XCTAssertEqual(VisualizerPreset.bloom.previous(),       .iTunesClean)
        XCTAssertEqual(VisualizerPreset.iTunesClean.previous(), .winamp)
        XCTAssertEqual(VisualizerPreset.winamp.previous(),      .ledHiFi)
        XCTAssertEqual(VisualizerPreset.ledHiFi.previous(),     .bloom)
    }

    // MARK: - Enum stability guard

    func testRawValuesAreContiguousFromZero() {
        // Guards against accidental .case = 5 explicit assignment. Persistence
        // depends on 0..3 being stable forever.
        XCTAssertEqual(VisualizerPreset.bloom.rawValue,       0)
        XCTAssertEqual(VisualizerPreset.ledHiFi.rawValue,     1)
        XCTAssertEqual(VisualizerPreset.winamp.rawValue,      2)
        XCTAssertEqual(VisualizerPreset.iTunesClean.rawValue, 3)
    }
}
