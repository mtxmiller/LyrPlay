//
//  SiriIntegrationTests.swift
//  LMS_StreamTestTests
//
//  Tests for Siri voice command integration:
//  - Media identifier parsing and validation
//  - Finding a song by its title
//

import Intents
import Testing
import XCTest
@testable import LMS_StreamTest

struct SiriIntegrationTests {

    // MARK: - Identifier Parsing Tests

    @Test func identifierParsing_artist() {
        let identifier = "artist_id:42"
        #expect(identifier.contains(":"))

        let parts = identifier.split(separator: ":", maxSplits: 1)
        #expect(parts.count == 2)
        #expect(parts[0] == "artist_id")
        #expect(parts[1] == "42")
    }

    @Test func identifierParsing_album() {
        let identifier = "album_id:123"
        #expect(identifier.contains(":"))

        let parts = identifier.split(separator: ":", maxSplits: 1)
        #expect(parts.count == 2)
        #expect(parts[0] == "album_id")
        #expect(parts[1] == "123")
    }

    @Test func identifierParsing_track() {
        let identifier = "track_id:789"
        #expect(identifier.contains(":"))

        let parts = identifier.split(separator: ":", maxSplits: 1)
        #expect(parts.count == 2)
        #expect(parts[0] == "track_id")
        #expect(parts[1] == "789")
    }

    @Test func identifierParsing_invalid() {
        let invalidIdentifiers = ["", "garbage", "no-colon-here", "   "]
        for identifier in invalidIdentifiers {
            #expect(!identifier.contains(":"),
                    "Expected '\(identifier)' to be rejected as invalid")
        }
    }
}

/// A song whose title matches no artist or album is found. The server is local
/// and answers as LMS does: `tracks` comes back as `titles_loop`.
final class SiriSongSearchTests: XCTestCase {

    func testASongIsFoundByItsTitle() throws {
        let settings = SettingsManager.shared
        let saved = (settings.serverHost, settings.serverWebPort, settings.serverWebUseHTTPS, settings.currentActiveServer)
        let web = try WebServer()
        defer {
            web.stop()
            (settings.serverHost, settings.serverWebPort, settings.serverWebUseHTTPS, settings.currentActiveServer) = saved
        }
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false
        web.respond { body in
            body.contains(#"["tracks""#) ? (200, #"{"result":{"count":1,"titles_loop":[{"id":117,"title":"The Ferry Home"}]}}"#)
                                         : (200, #"{"result":{"count":0}}"#)
        }

        let search = INMediaSearch(mediaType: .song, sortOrder: .unknown, mediaName: "The Ferry Home", artistName: nil,
                                   albumName: nil, genreNames: nil, moodNames: nil, releaseDate: nil,
                                   reference: .unknown, mediaIdentifier: nil)
        let intent = INPlayMediaIntent(mediaItems: nil, mediaContainer: nil, playShuffled: nil, playbackRepeatMode: .unknown,
                                       resumePlayback: nil, playbackQueueLocation: .unknown, playbackSpeed: nil, mediaSearch: search)
        let answered = expectation(description: "Siri is answered")
        var results: [INPlayMediaMediaItemResolutionResult] = []
        let handler = SiriMediaHandler()   // kept until it answers, as the system does
        handler.resolveMediaItems(for: intent) {
            results = $0
            answered.fulfill()
        }
        withExtendedLifetime(handler) { wait(for: [answered], timeout: 10) }
        // The resolution result has no public reader; its description holds the item it resolved to.
        XCTAssertTrue(results.map { String(describing: $0) }.joined().contains("track_id:117"), "\(results)")
    }
}
