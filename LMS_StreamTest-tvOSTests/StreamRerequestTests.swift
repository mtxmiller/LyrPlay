// File: StreamRerequestTests.swift
// A superseded stream request can take the next strm's stream (LMS serves a
// player's stream to whichever connection asks). The open that finds nothing
// is then not the song's fault: the app asks LMS for the stream again instead
// of reporting STMn (bd LMS_StreamTest-92bz.30). The two decisions, pure.
import Foundation
import Testing
@testable import LMS_StreamTest_tvOS

struct StreamRerequestTests {

    private func lost(error: Int32 = 41, gapless: Bool = false,
                      began: TimeInterval = 100, supersededEnded: TimeInterval? = 99.9) -> Bool {
        AudioStreamDecoder.openLostStreamToSupersededOpen(error: error, wasGaplessStart: gapless,
                                                          openBegan: began, supersededOpenEnded: supersededEnded)
    }

    @Test func noStartOfTheSongRightAfterASupersededOpen() {
        #expect(lost())
        #expect(lost(supersededEnded: 100))   // the next open starts at once
        #expect(lost(supersededEnded: 100 - AudioStreamDecoder.supersededOpenWindow))
    }

    @Test func noSupersededOpenBeforeIt() {
        #expect(!lost(supersededEnded: nil))
    }

    @Test func aSupersededOpenLongBeforeIt() {
        #expect(!lost(supersededEnded: 100 - AudioStreamDecoder.supersededOpenWindow - 0.1))
    }

    @Test func otherErrorsAreNotThisMark() {
        // Codes from bass.h: BASS_ERROR_FILEFORM 41 is the mark.
        #expect(!lost(error: 40))   // BASS_ERROR_TIMEOUT: LMS did not answer
        #expect(!lost(error: 2))    // BASS_ERROR_FILEOPEN: no connection
        #expect(!lost(error: 8))    // BASS_ERROR_INIT
    }

    @Test func aGaplessNextSongIsReportedAsBefore() {
        #expect(!lost(gapless: true))
    }

    @Test func askingAgainIsBounded() {
        let now = Date()
        let window = SlimProtoCoordinator.streamRerequestWindow
        #expect(SlimProtoCoordinator.mayRerequestStream(earlier: [], now: now))
        #expect(SlimProtoCoordinator.mayRerequestStream(earlier: [now.addingTimeInterval(-1)], now: now))
        #expect(!SlimProtoCoordinator.mayRerequestStream(
            earlier: [now.addingTimeInterval(-2), now.addingTimeInterval(-1)], now: now))
        #expect(SlimProtoCoordinator.mayRerequestStream(
            earlier: [now.addingTimeInterval(-window - 1), now.addingTimeInterval(-1)], now: now))
    }
}
