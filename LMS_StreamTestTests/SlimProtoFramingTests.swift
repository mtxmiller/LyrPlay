import XCTest
@testable import LMS_StreamTest

/// bd LMS_StreamTest-433.1.3: an invalid (over-cap) frame length must not
/// desync the framing state machine. The bogus frame's payload has to be
/// consumed from the TCP stream before the next 2-byte header is read —
/// re-reading a header immediately would parse payload bytes as headers,
/// cascading garbage lengths until the connection dies.
final class SlimProtoFramingTests: XCTestCase {

    private func header(_ length: UInt16) -> Data {
        Data([UInt8(length >> 8), UInt8(length & 0xFF)])
    }

    func testValidLengthReadsMessage() {
        XCTAssertEqual(
            SlimProtoFraming.action(forHeader: header(28)),
            .readMessage(length: 28)
        )
    }

    func testZeroLengthReadsNextHeader() {
        XCTAssertEqual(
            SlimProtoFraming.action(forHeader: header(0)),
            .readNextHeader
        )
    }

    func testOversizedLengthDiscardsPayloadInsteadOfRereadingHeader() {
        XCTAssertEqual(
            SlimProtoFraming.action(forHeader: header(20000)),
            .discardPayload(length: 20000)
        )
        // Boundary: the cap itself is invalid, one below is valid
        XCTAssertEqual(
            SlimProtoFraming.action(forHeader: header(SlimProtoFraming.maxMessageLength)),
            .discardPayload(length: SlimProtoFraming.maxMessageLength)
        )
        XCTAssertEqual(
            SlimProtoFraming.action(forHeader: header(SlimProtoFraming.maxMessageLength - 1)),
            .readMessage(length: SlimProtoFraming.maxMessageLength - 1)
        )
    }
}
