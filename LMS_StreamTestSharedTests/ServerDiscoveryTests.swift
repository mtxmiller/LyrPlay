//
//  ServerDiscoveryTests.swift
//  Server search against a localhost responder: servers are listed as they
//  answer, once each, and stop/restart leave nothing of the old search.
//

import Combine
import Foundation
import Testing
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

@MainActor
@Suite(.serialized)
struct ServerDiscoveryTests {
    /// Fake server on a free localhost port. `replies` gets the number of the
    /// request (0, 1, …) and returns what to send back and after how long.
    private final class Responder {
        struct Reply { var delay: TimeInterval = 0; let data: Data }

        let port: UInt16
        private(set) var requests = 0
        private let source: DispatchSourceRead

        init(replies: @escaping (Int) -> [Reply]) {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    precondition(bind(fd, $0, length) == 0)
                    precondition(getsockname(fd, $0, &length) == 0)
                }
            }
            port = UInt16(bigEndian: addr.sin_port)
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 1024)
                var from = sockaddr_in()
                var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &fromLength)
                    }
                }
                guard let self, count > 0 else { return }
                let request = self.requests
                self.requests += 1
                for reply in replies(request) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + reply.delay) { [weak self] in
                        guard self != nil else { return }
                        var to = from
                        _ = withUnsafePointer(to: &to) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                                reply.data.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, address, fromLength) }
                            }
                        }
                    }
                }
            }
            source.resume()
        }

        deinit { source.cancel() }
    }

    private static func answer(_ name: String, _ port: Int) -> Data {
        var data = Data("E".utf8)
        for (tag, value) in [("NAME", name), ("JSON", String(port))] {
            data += Data(tag.utf8) + [UInt8(value.utf8.count)] + Data(value.utf8)
        }
        return data
    }

    /// The searches here run at this share of the app's times.
    private static let pace = 0.3

    private func search(_ responder: Responder, targets: [String] = ["127.0.0.1"], pace: Double = Self.pace) -> ServerDiscoveryManager {
        ServerDiscoveryManager(targets: targets, port: responder.port, pace: pace)
    }

    /// Seconds until `condition` holds, or nil after `limit`.
    private func wait(_ limit: TimeInterval, until condition: () -> Bool) async -> TimeInterval? {
        let start = Date()
        while !condition() {
            guard Date().timeIntervalSince(start) < limit else { return nil }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return Date().timeIntervalSince(start)
    }

    private func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    @Test func theAppsOwnTimes() {
        #expect(ServerDiscoveryManager().pace == 1)
        #expect(ServerDiscoveryManager.sendTimes == [0, 0.5, 1.5, 3, 5])
        #expect(ServerDiscoveryManager.listenTime == 6)
        #expect(ServerDiscoveryManager.maxListenTime == 10)
    }

    @Test func aServerIsListedWhileTheSearchGoesOn() async {
        let responder = Responder { _ in [.init(data: Self.answer("A", 9010))] }
        // Several addresses reaching the same server, and every resend: one row.
        let discovery = search(responder, targets: ["127.0.0.1", "127.0.0.1"])
        discovery.startDiscovery()
        #expect(discovery.isDiscovering)
        let first = await wait(2) { !discovery.discoveredServers.isEmpty }
        #expect(first != nil)
        #expect(discovery.isDiscovering)
        let id = discovery.discoveredServers.first?.id

        let end = await wait(8) { !discovery.isDiscovering }
        #expect((end ?? 0) > 4 * Self.pace)
        #expect(responder.requests >= 8)
        #expect(discovery.discoveredServers.map(\.name) == ["A"])
        #expect(discovery.discoveredServers.first?.id == id)
    }

    @Test func aLostFirstPacketIsAskedAgain() async {
        let responder = Responder { $0 == 0 ? [] : [.init(data: Self.answer("A", 9010))] }
        let discovery = search(responder)
        discovery.startDiscovery()
        #expect(await wait(2) { !discovery.discoveredServers.isEmpty } != nil)
        discovery.stopDiscovery()
    }

    @Test(arguments: [0.3 * pace, 3.0 * pace])
    func aLateReplyIsListed(delay: TimeInterval) async {
        let responder = Responder { $0 == 0 ? [.init(delay: delay, data: Self.answer("A", 9010))] : [] }
        let discovery = search(responder)
        discovery.startDiscovery()
        let first = await wait(delay + 1.5) { !discovery.discoveredServers.isEmpty }
        #expect((first ?? 0) >= delay * 0.9)
        discovery.stopDiscovery()
    }

    /// Asleep for the search's normal time: only the last request is answered.
    @Test func aServerThatWakesAfterTheNormalTimeIsStillFound() async {
        let responder = Responder { $0 == 4 ? [.init(delay: Self.pace, data: Self.answer("A", 9010))] : [] }
        let discovery = search(responder)
        discovery.startDiscovery()
        #expect(await wait(9) { !discovery.discoveredServers.isEmpty } != nil)
        #expect(discovery.isDiscovering)
        #expect(await wait(3) { !discovery.isDiscovering } != nil)
        #expect(discovery.discoveredServers.count == 1)
    }

    @Test func aSecondServerIsAddedBelowTheFirst() async {
        // Same host, other port: two servers. "A" sorts first but answers last.
        let responder = Responder { _ in [
            .init(data: Self.answer("B", 9010)),
            .init(delay: 0.2, data: Self.answer("A", 9020)),
        ] }
        let discovery = search(responder)
        discovery.startDiscovery()
        // Every published list, so the state with one row cannot be missed.
        var lists: [[DiscoveredServer]] = []
        let watch = discovery.$discoveredServers.sink { lists.append($0) }
        defer { watch.cancel() }
        #expect(await wait(2) { discovery.discoveredServers.count == 2 } != nil)
        #expect(lists.map { $0.map(\.name) } == [[], ["B"], ["B", "A"]])
        #expect(lists.last?.first == lists.dropLast().last?.first)
        discovery.stopDiscovery()
    }

    /// The first server answers at once; the second hears only the last request.
    @Test func aServerThatOnlyHearsTheLastRequestIsListed() async {
        let responder = Responder { request in
            [.init(data: Self.answer("A", 9010))] + (request == 4 ? [.init(data: Self.answer("B", 9020))] : [])
        }
        let discovery = search(responder)
        discovery.startDiscovery()
        #expect(await wait(9) { !discovery.isDiscovering } != nil)
        #expect(responder.requests == 5)
        #expect(discovery.discoveredServers.map(\.name) == ["A", "B"])
    }

    @Test func junkRepliesAreIgnored() async {
        let junk = [Data(), Data("E".utf8), Data("hello".utf8), Data("ENAME".utf8) + [200, 65],
                    Data("EJSON".utf8) + [4] + Data("9010".utf8), Data(repeating: 0xFF, count: 1400)]
        let responder = Responder { _ in
            junk.map { .init(data: $0) } + [.init(delay: 0.2, data: Self.answer("A", 9010))]
        }
        let discovery = search(responder)
        discovery.startDiscovery()
        #expect(await wait(2) { !discovery.discoveredServers.isEmpty } != nil)
        #expect(discovery.discoveredServers.map(\.name) == ["A"])
        discovery.stopDiscovery()
    }

    @Test func aSearchWithoutAnswerEnds() async {
        let responder = Responder { _ in [] }
        let discovery = search(responder)
        discovery.startDiscovery()
        let end = await wait(13) { !discovery.isDiscovering }
        #expect((end ?? 0) > 9 * Self.pace)
        #expect(discovery.discoveredServers.isEmpty)
        #expect(responder.requests == 5)
    }

    @Test func aSearchThatCanSendNothingEndsAtOnce() {
        let discovery = ServerDiscoveryManager(targets: [], port: 1)
        discovery.startDiscovery()
        #expect(!discovery.isDiscovering)
    }

    @Test func stopEndsTheSearch() async {
        let responder = Responder { _ in [.init(delay: 0.3, data: Self.answer("A", 9010))] }
        let discovery = search(responder, pace: 1)
        discovery.startDiscovery()
        #expect(await wait(2) { responder.requests == 1 } != nil)
        discovery.stopDiscovery()
        #expect(!discovery.isDiscovering)
        await pause(1)
        #expect(discovery.discoveredServers.isEmpty)
        #expect(responder.requests == 1)   // no resend at 0.5 s
    }

    @Test func aRestartDoesNotMixWithTheOldSearch() async {
        final class Flag { var restarted = false }
        let flag = Flag()
        // The old search is answered at once, and again 3 of the app's seconds later: after the restart.
        let responder = Responder { _ in
            flag.restarted ? [.init(data: Self.answer("New", 9020))]
                           : [.init(data: Self.answer("Old", 9010)), .init(delay: 3 * Self.pace, data: Self.answer("Late", 9030))]
        }
        let discovery = search(responder)
        let started = Date()
        discovery.startDiscovery()
        // The old search has an answer, so its end time is set.
        #expect(await wait(2) { discovery.discoveredServers.map(\.name) == ["Old"] } != nil)
        await pause(2 * Self.pace - Date().timeIntervalSince(started))
        discovery.stopDiscovery()
        flag.restarted = true
        let restarted = Date()
        discovery.startDiscovery()
        #expect(discovery.isDiscovering)
        #expect(discovery.discoveredServers.isEmpty)
        #expect(await wait(2) { !discovery.discoveredServers.isEmpty } != nil)

        // Past the old search's end time: this one still runs, with only its own server.
        await pause((ServerDiscoveryManager.listenTime + 0.5) * Self.pace - Date().timeIntervalSince(started))
        #expect(discovery.isDiscovering)
        #expect(discovery.discoveredServers.map(\.name) == ["New"])

        // It ends at its own time.
        #expect(await wait(ServerDiscoveryManager.listenTime) { !discovery.isDiscovering } != nil)
        #expect(Date().timeIntervalSince(restarted) > (ServerDiscoveryManager.listenTime - 0.3) * Self.pace)
        #expect(discovery.discoveredServers.map(\.name) == ["New"])
    }

    @Test func aSearchWhoseScreenIsGoneSendsNoMore() async {
        let responder = Responder { _ in [] }
        var discovery: ServerDiscoveryManager? = search(responder, pace: 1)
        weak let released = discovery
        discovery?.startDiscovery()
        #expect(await wait(2) { responder.requests == 1 } != nil)
        discovery = nil
        #expect(released == nil)
        await pause(0.8)
        #expect(responder.requests == 1)
    }
}
