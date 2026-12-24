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

    // MARK: - Server strings Foundation rewrites (PR #180 review)

    /// What the coordinator stamps a poll with and checks its reply against:
    /// the string from buildURLString, built again when the reply lands.
    private func pollServer(host: String) -> String {
        LMSConnections.buildURLString(useHTTPS: false, host: host, port: 9000, path: "/jsonrpc.js")
    }

    @Test(arguments: ["192.168.1.8", "müsik.example", "[fe80::1%en0]"])
    func repliesAreAdmittedWhateverFoundationDoesToTheHost(host: String) {
        var gate = StatusPollGate()
        var shownTime = 0.0
        // Three polls in a row, each reply checked against a freshly built string.
        for time in [3.0, 6.0, 9.0] {
            let stamp = gate.stamp(server: pollServer(host: host), connection: connection)
            if gate.admit(stamp, server: pollServer(host: host), connection: connection) { shownTime = time }
        }
        #expect(shownTime == 9)

        // A reversed pair: the newer reply stays.
        let older = gate.stamp(server: pollServer(host: host), connection: connection)
        let newer = gate.stamp(server: pollServer(host: host), connection: connection)
        if gate.admit(newer, server: pollServer(host: host), connection: connection) { shownTime = 15 }
        if gate.admit(older, server: pollServer(host: host), connection: connection) { shownTime = 12 }
        #expect(shownTime == 15)

        // A reconnect: the reply sent before it is dropped, the next poll is taken.
        let reconnected = connection.addingTimeInterval(30)
        let beforeReconnect = gate.stamp(server: pollServer(host: host), connection: connection)
        if gate.admit(beforeReconnect, server: pollServer(host: host), connection: reconnected) { shownTime = 18 }
        #expect(shownTime == 15)
        let afterReconnect = gate.stamp(server: pollServer(host: host), connection: reconnected)
        if gate.admit(afterReconnect, server: pollServer(host: host), connection: reconnected) { shownTime = 21 }
        #expect(shownTime == 21)

        // A server change: the old server's reply is dropped.
        let oldServer = gate.stamp(server: pollServer(host: host), connection: reconnected)
        if gate.admit(oldServer, server: pollServer(host: "10.0.0.2"), connection: reconnected) { shownTime = 24 }
        #expect(shownTime == 21)
    }

    /// Why the stamp is not URL.absoluteString: for these hosts it differs from
    /// the string the reply side builds, and every reply was dropped.
    @Test(arguments: ["müsik.example", "[fe80::1%en0]"])
    func absoluteStringIsNotTheStampedString(host: String) throws {
        let server = pollServer(host: host)
        let url = try #require(URL(string: server))
        #expect(url.absoluteString != server)
    }
}
