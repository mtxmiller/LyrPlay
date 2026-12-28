// File: RemotePlayLogTests.swift
// Which Now Playing lines a remote Play puts in the log (bd usy5), and that
// normal playback adds none.
import Foundation
import Testing
@testable import LMS_StreamTest

struct RemotePlayLogTests {
    private let play = Date(timeIntervalSince1970: 1_000)

    @Test func everyWriteJustAfterAPlayThenOnlyRateChanges() {
        let log = RemotePlayLog()
        log.playPressed(at: play)
        #expect(log.logsWrite(rate: 0, at: play.addingTimeInterval(1)))
        #expect(log.logsWrite(rate: 1, at: play.addingTimeInterval(2)))
        #expect(log.logsWrite(rate: 1, at: play.addingTimeInterval(14)))
        #expect(!log.logsWrite(rate: 1, at: play.addingTimeInterval(16)))
        #expect(log.logsWrite(rate: 0, at: play.addingTimeInterval(3_600)))
        #expect(!log.logsWrite(rate: 0, at: play.addingTimeInterval(3_601)))
        #expect(log.logsWrite(rate: nil, at: play.addingTimeInterval(3_602)))   // cleared
    }

    @Test func normalPlaybackWithoutAPlayLogsOnce() {
        let log = RemotePlayLog()
        let lines = (0..<3_600).filter { log.logsWrite(rate: 1, at: play.addingTimeInterval(Double($0))) }
        #expect(lines.count == 1)
    }

    @Test func aBurstOfWritesIsBounded() {
        let log = RemotePlayLog()
        log.playPressed(at: play)
        let lines = (0..<500).filter { log.logsWrite(rate: 1, at: play.addingTimeInterval(Double($0) / 100)) }
        #expect(lines.count == RemotePlayLog.maxWrites)
    }

    @Test func eachReplyOutcomeOncePerPlay() {
        let log = RemotePlayLog()
        #expect(log.logsReply("accepted", at: play) == nil)   // no Play yet
        log.playPressed(at: play)
        #expect(log.logsReply("recovery window", at: play.addingTimeInterval(2)) == 2)
        #expect(log.logsReply("recovery window", at: play.addingTimeInterval(3)) == nil)
        #expect(log.logsReply("accepted", at: play.addingTimeInterval(5)) == 5)
        #expect(log.logsReply("accepted", at: play.addingTimeInterval(8)) == nil)
        log.playPressed(at: play.addingTimeInterval(60))
        #expect(log.logsReply("accepted", at: play.addingTimeInterval(61)) == 1)
    }
}
