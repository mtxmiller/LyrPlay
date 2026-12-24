// File: StatusPollGateTests.swift
// The 3 s status poll has a 5 s timeout, so two replies can be in flight and
// land reversed; a reply can also outlive a server switch or a reconnect
// (bd LMS_StreamTest-92bz.8).
import Foundation
import Testing
@testable import LMS_StreamTest

struct StatusPollGateTests {
    private let server = "http://192.168.1.8:9000/jsonrpc.js"
    private let connection = Date(timeIntervalSince1970: 1_000)

    @Test func repliesInOrderAreAllAdmitted() {
        var gate = StatusPollGate()
        let first = gate.stamp(server: server, connection: connection)
        let admitted1 = gate.admit(first, server: server, connection: connection)
        #expect(admitted1)
        let second = gate.stamp(server: server, connection: connection)
        let admitted2 = gate.admit(second, server: server, connection: connection)
        #expect(admitted2)
    }

    @Test func olderReplyAfterNewerIsDropped() {
        var gate = StatusPollGate()
        var shownTime = 0.0
        let older = gate.stamp(server: server, connection: connection)   // LMS at 10 s
        let newer = gate.stamp(server: server, connection: connection)   // LMS at 13 s
        if gate.admit(newer, server: server, connection: connection) { shownTime = 13 }
        if gate.admit(older, server: server, connection: connection) { shownTime = 10 }
        #expect(shownTime == 13)
    }

    @Test func earlierReplyStillLandsWhenTheNewerPollFailed() {
        var gate = StatusPollGate()
        let earlier = gate.stamp(server: server, connection: connection)
        _ = gate.stamp(server: server, connection: connection)  // timed out: never reaches the gate
        let admitted3 = gate.admit(earlier, server: server, connection: connection)
        #expect(admitted3)
    }

    @Test func replyFromBeforeAServerChangeIsDropped() {
        var gate = StatusPollGate()
        let old = gate.stamp(server: server, connection: connection)
        let admitted4 = gate.admit(old, server: "http://10.0.0.2:9000/jsonrpc.js", connection: connection)
        #expect(!admitted4)
    }

    @Test func replyFromBeforeAReconnectIsDropped() {
        var gate = StatusPollGate()
        let old = gate.stamp(server: server, connection: connection)
        let admitted5 = gate.admit(old, server: server, connection: connection.addingTimeInterval(20))
        #expect(!admitted5)
        // The next poll on the new connection is taken.
        let next = gate.stamp(server: server, connection: connection.addingTimeInterval(20))
        let admitted6 = gate.admit(next, server: server, connection: connection.addingTimeInterval(20))
        #expect(admitted6)
    }

    @Test func pollSentBeforeTheFirstConnectIsDroppedOnceConnected() {
        var gate = StatusPollGate()
        let old = gate.stamp(server: server, connection: nil)
        let admitted7 = gate.admit(old, server: server, connection: connection)
        #expect(!admitted7)
    }
}
