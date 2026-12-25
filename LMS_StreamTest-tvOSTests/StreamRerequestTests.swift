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

    // MARK: - Who may be asked, and when (review of PR #185)

    private typealias Origin = SlimProtoCoordinator.StreamRerequestOrigin
    private static let connected = Date(timeIntervalSince1970: 1_000)
    private static let origin = Origin(streamCommands: 7, connectedAt: connected, server: "http://lms:9000/jsonrpc.js")

    private func step(now: Origin = origin, live: Bool = true, copies: Bool = false,
                      sync: Bool = false, recovering: Bool = false) -> SlimProtoCoordinator.StreamRerequestStep {
        SlimProtoCoordinator.streamRerequestStep(origin: Self.origin, now: now, connectionLive: live,
                                                 playingCopies: copies, inSyncGroup: sync, recovering: recovering)
    }

    @Test func theSameLiveSessionIsAsked() {
        #expect(step() == .ask)
    }

    @Test func aSyncGroupIsNotAsked() {
        // `time` would stop and restart every player in the group: STMn as before.
        #expect(step(sync: true) == .reportFailedOpen)
    }

    @Test func aRecoveryIsNotAsked() {
        // Silent, app-open or forgotten-player recovery owns the mute and its jump.
        #expect(step(recovering: true) == .reportFailedOpen)
    }

    @Test func aNewerStreamCommandSendsNothing() {
        let later = Origin(streamCommands: 8, connectedAt: Self.connected, server: Self.origin.server)
        #expect(step(now: later) == .drop)                     // no time +0 and no late STMn
        #expect(step(now: later, sync: true) == .drop)
    }

    @Test func aDisconnectSendsNothing() {
        #expect(step(live: false) == .drop)
        let reconnected = Origin(streamCommands: 7, connectedAt: Self.connected.addingTimeInterval(30),
                                 server: Self.origin.server)
        #expect(step(now: reconnected) == .drop)               // not on the new socket either
        #expect(step(now: Origin(streamCommands: 7, connectedAt: nil, server: Self.origin.server)) == .drop)
    }

    @Test func aSavedCopyTakingOverSendsNothing() {
        #expect(step(copies: true) == .drop)
        #expect(step(copies: true, recovering: true) == .drop)
    }

    @Test func aServerChangeSendsNothing() {
        let other = Origin(streamCommands: 7, connectedAt: Self.connected, server: "http://other:9000/jsonrpc.js")
        #expect(step(now: other) == .drop)
    }

    private func allowed(_ changes: [String: Any?] = [:]) -> Bool {
        var result: [String: Any] = ["player_connected": 1, "mode": "play", "waitingToPlay": 1,
                                     "time": 0, "playlist_cur_index": "2"]
        for (key, value) in changes { result[key] = value }
        return SlimProtoCoordinator.statusAllowsStreamRerequest(result)
    }

    @Test func lmsWaitingForTheSongFromItsStartIsAsked() {
        #expect(allowed())
        #expect(allowed(["time": "0.4", "player_connected": "1"]))   // LMS sends numbers as text too
    }

    @Test func aStatusThatDoesNotMatchIsNotAsked() {
        #expect(!allowed(["waitingToPlay": nil]))          // already playing: a newer song would restart
        #expect(!allowed(["mode": "pause"]))
        #expect(!allowed(["mode": "stop"]))
        #expect(!allowed(["player_connected": 0]))
        #expect(!allowed(["time": 37.2]))                  // a seek, or a stale elapsed: +0 would land there
        #expect(!allowed(["time": nil]))                   // no playing song
        #expect(!allowed(["sync_master": "aa:bb:cc:dd:ee:ff"]))
        #expect(!allowed(["sync_slaves": "aa:bb:cc:dd:ee:ff"]))
        #expect(!SlimProtoCoordinator.statusAllowsStreamRerequest([:]))   // no answer
    }
}
