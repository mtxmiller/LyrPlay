// File: ServerIdentityTests.swift
// The LMS's own identity (serverstatus `uuid`), the address → identity store
// and the probe that reads it at connect (bd LMS_StreamTest-92bz.3, part 1).
import Foundation
import Testing
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

struct ServerIdentityTests {

    private static let lmsTest = ServerIdentity(uuid: "d71510ba-4436-4eaa-b612-c536c0fe77e9")!
    private static let lmsTest2 = ServerIdentity(uuid: "cbd154e6-251a-41fe-b584-e386ac870b80")!
    private static let mac = "02:cf:b2:dc:e0:ad"

    // MARK: - Identity and endpoint

    @Test func anIdentityIsItsUUIDWhateverTheCase() {
        #expect(ServerIdentity(uuid: " D71510BA-4436-4EAA-B612-C536C0FE77E9\n") == Self.lmsTest)
        #expect(Self.lmsTest != Self.lmsTest2)
    }

    @Test func noUUIDIsNoIdentity() {
        #expect(ServerIdentity(uuid: nil) == nil)
        #expect(ServerIdentity(uuid: "") == nil)
        #expect(ServerIdentity(uuid: "  ") == nil)
    }

    @Test func onlyAStandardUUIDIsAnIdentity() {
        // LMS makes UUID::Tiny's text form; the identity becomes a folder name later.
        for bad in ["../other", "..", "/", "not-a-uuid", "d71510ba44364eaab612c536c0fe77e9",
                    "{d71510ba-4436-4eaa-b612-c536c0fe77e9}", "d71510ba-4436-4eaa-b612-c536c0fe77e",
                    "d71510ba-4436-4eaa-b612-c536c0fe77e99", "g71510ba-4436-4eaa-b612-c536c0fe77e9",
                    "d71510ba-4436-4eaa-b612-c536c0fe77e9/..", "d71510ba_4436_4eaa_b612_c536c0fe77e9",
                    "d71510ba-4436-4eaa-b612-c536c0fe77é9", "d71510ba-4436-4eaa-b612-c536c0fe77e٩"] {
            #expect(ServerIdentity(uuid: bad) == nil, "\(bad)")
        }
        #expect(ServerIdentity(uuid: "D71510BA-4436-4EAA-B612-C536C0FE77E9")?.uuid == "d71510ba-4436-4eaa-b612-c536c0fe77e9")
        #expect(ServerIdentity(uuid: "00000000-0000-0000-0000-000000000000") != nil)
    }

    @Test func anAddressInALogCarriesNoLogin() {
        #expect(ServerEndpoint(host: "alice:secret@server.example", webPort: 9000).logDescription == "server.example:9000")
        #expect(ServerEndpoint(host: "a@b:c@d@Server.Example", webPort: 9000).logDescription == "server.example:9000")
        #expect(ServerEndpoint(host: "192.168.1.8", webPort: 9010).logDescription == "192.168.1.8:9010")
        #expect(ServerEndpoint(host: "fd00::8", webPort: 9000).logDescription == "fd00::8:9000")
        #expect(!ServerEndpoint(host: "alice:secret@", webPort: 9000).logDescription.contains("secret"))
    }

    @Test func anEndpointIsHostAndWebPort() {
        #expect(ServerEndpoint(host: " LMS.local ", webPort: 9000) == ServerEndpoint(host: "lms.local", webPort: 9000))
        #expect(ServerEndpoint(host: "lms.local", webPort: 9000) != ServerEndpoint(host: "lms.local", webPort: 9010))
        #expect(ServerEndpoint(host: "192.168.1.8", webPort: 9010).key == "192.168.1.8:9010")
    }

    @Test func anEndpointComesBackFromItsKey() {
        for endpoint in [ServerEndpoint(host: "192.168.1.8", webPort: 9010),
                         ServerEndpoint(host: "fd00::8", webPort: 9000)] {
            #expect(ServerEndpoint(key: endpoint.key) == endpoint)
        }
        #expect(ServerEndpoint(key: "no-port") == nil)
        #expect(ServerEndpoint(key: ":9000") == nil)
        #expect(ServerEndpoint(key: "host:http") == nil)
    }

    // MARK: - The store

    /// A defaults domain of its own, removed when the test ends.
    private final class Scratch {
        let name = "ServerIdentityTests-\(UUID().uuidString)"
        var defaults: UserDefaults { UserDefaults(suiteName: name)! }
        deinit { UserDefaults.standard.removePersistentDomain(forName: name) }
    }

    private static let lan = ServerEndpoint(host: "192.168.1.8", webPort: 9010)
    private static let vpn = ServerEndpoint(host: "lms.tailnet.example", webPort: 9010)

    @Test func anUnknownAddressHasNoIdentity() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        #expect(store.identity(for: Self.lan) == nil)
        #expect(store.endpoints(for: Self.lmsTest).isEmpty)
    }

    @Test func aNewAddressIsRecorded() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        #expect(store.record(Self.lmsTest, for: Self.lan) == .new)
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
        #expect(store.record(Self.lmsTest, for: Self.lan) == .unchanged)
    }

    @Test func twoAddressesOfOneServer() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        #expect(store.record(Self.lmsTest, for: Self.lan) == .new)
        #expect(store.record(Self.lmsTest, for: Self.vpn) == .new)
        #expect(store.identity(for: Self.lan) == store.identity(for: Self.vpn))
        #expect(store.endpoints(for: Self.lmsTest) == [Self.lan, Self.vpn])
        #expect(store.endpoints(for: Self.lmsTest2).isEmpty)
    }

    @Test func anotherServerAtAKnownAddressIsReportedAndReplacesIt() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        store.record(Self.lmsTest, for: Self.lan)
        store.record(Self.lmsTest, for: Self.vpn)
        #expect(store.record(Self.lmsTest2, for: Self.lan) == .changed(from: Self.lmsTest))
        #expect(store.identity(for: Self.lan) == Self.lmsTest2)
        #expect(store.identity(for: Self.vpn) == Self.lmsTest)   // the other address is untouched
        #expect(store.endpoints(for: Self.lmsTest) == [Self.vpn])
        #expect(store.record(Self.lmsTest2, for: Self.lan) == .unchanged)
    }

    @Test func theSameHostOnAnotherWebPortIsAnotherAddress() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        store.record(Self.lmsTest, for: Self.lan)
        let second = ServerEndpoint(host: "192.168.1.8", webPort: 9020)
        #expect(store.identity(for: second) == nil)
        #expect(store.record(Self.lmsTest2, for: second) == .new)
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
    }

    @Test func identitiesSurviveANewStore() {
        let scratch = Scratch()
        ServerIdentityStore(defaults: scratch.defaults).record(Self.lmsTest, for: Self.lan)
        ServerIdentityStore(defaults: scratch.defaults).record(Self.lmsTest2, for: Self.vpn)
        let later = ServerIdentityStore(defaults: scratch.defaults)
        #expect(later.identity(for: Self.lan) == Self.lmsTest)
        #expect(later.identity(for: Self.vpn) == Self.lmsTest2)
        #expect(later.record(Self.lmsTest, for: Self.lan) == .unchanged)
        #expect(scratch.defaults.dictionary(forKey: ServerIdentityStore.defaultsKey)?.count == 2)
    }

    @Test func aDamagedEntryIsNoIdentity() {
        let scratch = Scratch()
        scratch.defaults.set("not a dictionary", forKey: ServerIdentityStore.defaultsKey)
        let store = ServerIdentityStore(defaults: scratch.defaults)
        #expect(store.identity(for: Self.lan) == nil)
        #expect(store.record(Self.lmsTest, for: Self.lan) == .new)
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
    }

    @Test func oneBadEntryDoesNotLoseTheOthers() {
        let scratch = Scratch()
        scratch.defaults.set([Self.lan.key: Self.lmsTest.uuid,
                              Self.vpn.key: 42,
                              "other.local:9000": "../other",
                              "192.168.1.8:9020": Self.lmsTest2.uuid] as [String: Any],
                             forKey: ServerIdentityStore.defaultsKey)
        let store = ServerIdentityStore(defaults: scratch.defaults)
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
        #expect(store.identity(for: ServerEndpoint(host: "192.168.1.8", webPort: 9020)) == Self.lmsTest2)
        #expect(store.identity(for: Self.vpn) == nil)
        #expect(store.identity(for: ServerEndpoint(host: "other.local", webPort: 9000)) == nil)
        #expect(store.endpoints(for: Self.lmsTest) == [Self.lan])
        // Recording over a bad entry is a new address, and the good ones stay.
        #expect(store.record(Self.lmsTest, for: Self.vpn) == .new)
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
        #expect(store.identity(for: ServerEndpoint(host: "192.168.1.8", webPort: 9020)) == Self.lmsTest2)
        #expect(store.endpoints(for: Self.lmsTest) == [Self.lan, Self.vpn])
    }

    // MARK: - An address that answers as another LMS (bd 92bz.3, part 4)

    @Test func anAnswerFromAnotherLMSPutsTheAddressInConflictUntilOneIsVerifiedThere() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        // Nothing recorded: any answer is fine.
        #expect(!store.noteAnswer(Self.lmsTest, at: Self.lan))
        #expect(!store.inConflict(Self.lan))
        store.record(Self.lmsTest, for: Self.lan)
        #expect(!store.noteAnswer(Self.lmsTest, at: Self.lan))
        #expect(store.trustedIdentity(for: Self.lan) == Self.lmsTest)

        // Another LMS answers there: the record stays, but is trusted for nobody.
        #expect(store.noteAnswer(Self.lmsTest2, at: Self.lan))
        #expect(store.inConflict(Self.lan))
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
        #expect(store.trustedIdentity(for: Self.lan) == nil)
        // It is kept across launches, and the recorded LMS answering again does not end it by itself.
        let later = ServerIdentityStore(defaults: scratch.defaults)
        #expect(later.inConflict(Self.lan))
        #expect(!later.noteAnswer(Self.lmsTest, at: Self.lan))
        #expect(later.inConflict(Self.lan))

        // Verified there again (either one): the conflict is over.
        #expect(later.record(Self.lmsTest2, for: Self.lan) == .changed(from: Self.lmsTest))
        #expect(!later.inConflict(Self.lan))
        #expect(later.trustedIdentity(for: Self.lan) == Self.lmsTest2)
    }

    @Test func theMapOfTheBuildsBeforeIsNotReadAndIsRemoved() {
        let scratch = Scratch()
        scratch.defaults.set([Self.lan.key: Self.lmsTest.uuid], forKey: ServerIdentityStore.legacyDefaultsKey)
        let store = ServerIdentityStore(defaults: scratch.defaults)
        #expect(store.identity(for: Self.lan) == nil, "an address recorded on one listing by an older build is taken as verified")
        #expect(store.record(Self.lmsTest, for: Self.vpn) == .new)
        #expect(scratch.defaults.object(forKey: ServerIdentityStore.legacyDefaultsKey) == nil)
        #expect(ServerIdentityStore.allDefaultsKeys.contains(ServerIdentityStore.legacyDefaultsKey))
    }

    @Test func aFullBookKeepsTheServersInSettings() {
        let scratch = Scratch()
        let store = ServerIdentityStore(defaults: scratch.defaults)
        store.record(Self.lmsTest, for: Self.lan)
        for number in 0..<(ServerIdentityStore.maxEntries - 1) {
            store.record(Self.lmsTest2, for: ServerEndpoint(host: "host\(number).example", webPort: 9000))
        }
        #expect(scratch.defaults.dictionary(forKey: ServerIdentityStore.defaultsKey)?.count == ServerIdentityStore.maxEntries)
        #expect(store.record(Self.lmsTest, for: Self.vpn, keeping: [Self.lan, Self.vpn]) == .new)
        #expect(store.identity(for: Self.lan) == Self.lmsTest)
        #expect(store.identity(for: Self.vpn) == Self.lmsTest)
        #expect(scratch.defaults.dictionary(forKey: ServerIdentityStore.defaultsKey)?.count == 2)
    }

    // MARK: - Reading the reply

    private func json(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private func parse(_ text: String, status: Int? = 200, mac: String = Self.mac) -> ServerIdentityProbe.Parsed {
        ServerIdentityProbe.parse(statusCode: status, json: json(text), playerMAC: mac)
    }

    private func reply(_ identity: ServerIdentity, _ player: ServerIdentityProbe.PlayerPresence) -> ServerIdentityProbe.Parsed {
        .reply(ServerIdentityProbe.Reply(identity: identity, player: player))
    }

    /// lms-test's reply (9.2.0, 2026-12-24), shortened.
    private static let connectedReply = """
        {"params":["",["serverstatus","0","999"]],"id":1,"method":"slim.request","result":{
        "version":"9.2.0","uuid":"d71510ba-4436-4eaa-b612-c536c0fe77e9","player count":2,"ip":"192.168.1.8",
        "players_loop":[
        {"playerid":"02:cf:b2:dc:e0:ad","name":"SmokeTest Player","uuid":null,"connected":1,"playerindex":"0","power":1},
        {"playerid":"02:7a:34:8a:e6:c5","name":"PR169-Test","uuid":null,"connected":0,"playerindex":1,"power":1}]}}
        """

    @Test func ourPlayerConnected() {
        #expect(parse(Self.connectedReply) == reply(Self.lmsTest, .connected))
        #expect(ServerIdentityProbe.Reply(identity: Self.lmsTest, player: .connected).verified)
    }

    @Test func ourPlayerListedButNotConnected() {
        #expect(parse(Self.connectedReply, mac: "02:7a:34:8a:e6:c5") == reply(Self.lmsTest, .listedNotConnected))
        #expect(!ServerIdentityProbe.Reply(identity: Self.lmsTest, player: .listedNotConnected).verified)
    }

    @Test func ourPlayerNotListed() {
        #expect(parse(Self.connectedReply, mac: "02:00:00:00:00:01") == reply(Self.lmsTest, .notListed))
        #expect(!ServerIdentityProbe.Reply(identity: Self.lmsTest, player: .notListed).verified)
    }

    @Test func noPlayersLoopMeansNotListed() {
        // lms-test2 with no players: LMS leaves the loop key out.
        let text = """
            {"id":1,"result":{"player count":0,"version":"9.2.0","other player count":2,
            "other_players_loop":[{"playerid":"02:cf:b2:dc:e0:ad","name":"SmokeTest Player","model":"LyrPlay"}],
            "uuid":"cbd154e6-251a-41fe-b584-e386ac870b80","httpport":"9020"}}
            """
        #expect(parse(text) == reply(Self.lmsTest2, .notListed))
    }

    @Test func aPlayerOnAnotherServerIsNotOurs() {
        // other_players_loop lists players of other servers on the network.
        let text = """
            {"result":{"uuid":"cbd154e6-251a-41fe-b584-e386ac870b80",
            "other_players_loop":[{"playerid":"02:cf:b2:dc:e0:ad","connected":1}],"players_loop":[]}}
            """
        #expect(parse(text) == reply(Self.lmsTest2, .notListed))
    }

    @Test func theFormsLMSUsesForConnected() {
        func presence(_ connected: String, id: String = Self.mac) -> ServerIdentityProbe.Parsed {
            parse("""
                {"result":{"uuid":"d71510ba-4436-4eaa-b612-c536c0fe77e9",
                "players_loop":[{"playerid":"\(id)","connected":\(connected)}]}}
                """)
        }
        #expect(presence("1") == reply(Self.lmsTest, .connected))
        #expect(presence("\"1\"") == reply(Self.lmsTest, .connected))
        #expect(presence("true") == reply(Self.lmsTest, .connected))
        #expect(presence("0") == reply(Self.lmsTest, .listedNotConnected))
        #expect(presence("\"0\"") == reply(Self.lmsTest, .listedNotConnected))
        #expect(presence("null") == reply(Self.lmsTest, .listedNotConnected))
        #expect(presence("1", id: "02:CF:B2:DC:E0:AD") == reply(Self.lmsTest, .connected))   // case of the MAC
        // Exactly one, nothing near it.
        for other in ["1.5", "2", "-1", "0.9", "\"1.0\"", "\"yes\"", "\"true\"", "[1]"] {
            #expect(presence(other) == reply(Self.lmsTest, .listedNotConnected), "\(other)")
        }
    }

    @Test func noConnectedKeyIsNotConnected() {
        let text = """
            {"result":{"uuid":"d71510ba-4436-4eaa-b612-c536c0fe77e9","players_loop":[{"playerid":"02:cf:b2:dc:e0:ad"}]}}
            """
        #expect(parse(text) == reply(Self.lmsTest, .listedNotConnected))
    }

    @Test func aUUIDThatIsNotOneIsUnusable() {
        #expect(parse(#"{"result":{"uuid":"../other","players_loop":[{"playerid":"02:cf:b2:dc:e0:ad","connected":1}]}}"#) == .unusable)
        #expect(parse(#"{"result":{"uuid":"lms","player count":0}}"#) == .unusable)
    }

    @Test func anAnswerFromAnotherOriginIsUnusable() {
        #expect(ServerIdentityProbe.parse(statusCode: 200, json: json(Self.connectedReply), playerMAC: Self.mac,
                                          redirected: true) == .unusable)
        #expect(ServerIdentityProbe.parse(statusCode: 401, json: nil, playerMAC: Self.mac, redirected: true) == .unusable)
    }

    @Test func theOriginOfAnAnswer() {
        let asked = URL(string: "http://192.168.1.8:9010/jsonrpc.js")!
        func same(_ answered: String?) -> Bool {
            ServerIdentityProbe.sameOrigin(asked: asked, answered: answered.flatMap(URL.init(string:)))
        }
        #expect(same("http://192.168.1.8:9010/jsonrpc.js"))
        #expect(same("HTTP://192.168.1.8:9010/other"))            // a path is not an origin
        #expect(!same("http://192.168.1.8:9020/jsonrpc.js"))      // another port
        #expect(!same("https://192.168.1.8:9010/jsonrpc.js"))     // another scheme
        #expect(!same("http://192.168.1.9:9010/jsonrpc.js"))      // another host
        #expect(!same("http://192.168.1.8/jsonrpc.js"))           // port 80
        #expect(!same(nil))
        let plain = URL(string: "https://lms.example/jsonrpc.js")!
        #expect(ServerIdentityProbe.sameOrigin(asked: plain, answered: URL(string: "https://LMS.example:443/jsonrpc.js")))
        #expect(!ServerIdentityProbe.sameOrigin(asked: plain, answered: URL(string: "http://lms.example/jsonrpc.js")))
    }

    @Test func noUUIDIsUnusable() {
        #expect(parse(#"{"result":{"version":"7.3","players_loop":[{"playerid":"02:cf:b2:dc:e0:ad","connected":1}]}}"#) == .unusable)
        #expect(parse(#"{"result":{"uuid":null,"player count":0}}"#) == .unusable)
        #expect(parse(#"{"result":{"uuid":"","player count":0}}"#) == .unusable)
        #expect(parse(#"{"result":{"uuid":12345,"player count":0}}"#) == .unusable)
    }

    @Test func noReplyOrAnErrorIsUnusable() {
        #expect(parse(Self.connectedReply, status: nil) == .unusable)   // no HTTP response
        #expect(parse(Self.connectedReply, status: 500) == .unusable)
        #expect(parse("", status: 200) == .unusable)
        #expect(parse("<html>login</html>", status: 200) == .unusable)
        #expect(parse(#"{"error":"nope"}"#, status: 200) == .unusable)
    }

    @Test func aPasswordProtectedServerIsUnauthorized() {
        #expect(parse("", status: 401) == .unauthorized)
        #expect(parse(Self.connectedReply, status: 401) == .unauthorized)
    }

    @Test func withoutOurMACNobodyIsOurs() {
        let text = #"{"result":{"uuid":"d71510ba-4436-4eaa-b612-c536c0fe77e9","players_loop":[{"playerid":"","connected":1}]}}"#
        #expect(parse(text, mac: "") == reply(Self.lmsTest, .notListed))
    }

    // MARK: - The probe: one connection's replies only

    private typealias Token = ServerIdentityProbe.Token
    private typealias Target = ServerIdentityProbe.Target

    private static func token(_ epoch: Int, host: String = "192.168.1.8", web: Int = 9010, slim: Int = 3490,
                              https: Bool = false) -> Token {
        Token(connectionEpoch: epoch, target: Target(host: host, webPort: web, slimProtoPort: slim, webUseHTTPS: https))
    }

    // The token is the server the socket was opened to, while Settings still name it.

    @Test func theTokenIsTheSocketsServer() {
        let a = Target(host: "192.168.1.8", webPort: 9010, slimProtoPort: 3490, webUseHTTPS: false)
        #expect(Token.current(connectionEpoch: 5, socket: a, settings: a) == Self.token(5))
        #expect(Token.current(connectionEpoch: 5, socket: a,
                              settings: Target(host: " 192.168.1.8 ", webPort: 9010, slimProtoPort: 3490, webUseHTTPS: false)) == Self.token(5))
        #expect(Token.current(connectionEpoch: 5, socket: nil, settings: a) == nil)
        #expect(Self.token(5) != Self.token(6))
    }

    @Test func aSocketOpenedToAWhileSettingsNameBHasNoToken() {
        // TCP attempt to A, Settings changed to B, A connects: not B's connection.
        let a = Target(host: "192.168.1.8", webPort: 9010, slimProtoPort: 3490, webUseHTTPS: false)
        for b in [Target(host: "other.local", webPort: 9010, slimProtoPort: 3490, webUseHTTPS: false),
                  Target(host: "192.168.1.8", webPort: 9020, slimProtoPort: 3490, webUseHTTPS: false),
                  Target(host: "192.168.1.8", webPort: 9010, slimProtoPort: 3500, webUseHTTPS: false),
                  Target(host: "192.168.1.8", webPort: 9010, slimProtoPort: 3490, webUseHTTPS: true)] {
            #expect(Token.current(connectionEpoch: 1, socket: a, settings: b) == nil)
        }
    }
    private typealias Outcome = ServerIdentityProbe.Outcome

    private final class Request: ServerIdentityProbeCancellable {
        let completion: (ServerIdentityProbe.Transport) -> Void
        var cancelled = false
        init(_ completion: @escaping (ServerIdentityProbe.Transport) -> Void) { self.completion = completion }
        func cancel() { cancelled = true }
    }

    /// A probe with the network and the clock in the test's hands.
    private final class Rig {
        var token: Token? = ServerIdentityTests.token(1)
        var requests: [Request] = []
        var askedOf: [Token] = []
        var timers: [(delay: TimeInterval, work: () -> Void)] = []
        var delivered: [(token: Token, outcome: Outcome)] = []
        private(set) var probe: ServerIdentityProbe!

        init() {
            probe = ServerIdentityProbe(environment: .init(
                token: { [unowned self] in self.token },
                playerMAC: { ServerIdentityTests.mac },
                send: { [unowned self] token, _, completion in
                    self.askedOf.append(token)
                    let request = Request(completion)
                    self.requests.append(request)
                    return request
                },
                schedule: { [unowned self] delay, work in self.timers.append((delay, work)) },
                deliver: { [unowned self] token, outcome in self.delivered.append((token, outcome)) }))
        }

        func answer(_ index: Int, _ identity: ServerIdentity, connected: Bool, redirected: Bool = false) {
            let loop: [[String: Any]] = connected ? [["playerid": ServerIdentityTests.mac, "connected": 1]] : []
            requests[index].completion(.init(statusCode: 200,
                                             json: ["result": ["uuid": identity.uuid, "players_loop": loop]],
                                             redirected: redirected))
        }

        func fail(_ index: Int, status: Int? = nil) {
            requests[index].completion(.init(statusCode: status, json: nil))
        }

        func fire(_ index: Int) { timers[index].work() }
    }

    private static func identified(_ identity: ServerIdentity, _ player: ServerIdentityProbe.PlayerPresence) -> Outcome {
        .identified(.init(identity: identity, player: player))
    }

    @Test func aVerifiedReplyIsDeliveredForItsConnection() {
        let rig = Rig()
        rig.probe.start()
        #expect(rig.requests.count == 1)
        #expect(rig.askedOf == [Self.token(1)])   // the request goes to the token's server
        rig.answer(0, Self.lmsTest, connected: true)
        #expect(rig.delivered.count == 1)
        #expect(rig.delivered.first?.token == rig.token)
        #expect(rig.delivered.first?.outcome == Self.identified(Self.lmsTest, .connected))
        #expect(rig.timers.isEmpty)
        #expect(rig.probe.discarded == 0)
    }

    @Test func aReplyAfterADisconnectIsDiscarded() {
        let rig = Rig()
        rig.probe.start()
        rig.token = Self.token(2)   // the disconnect
        rig.answer(0, Self.lmsTest, connected: true)
        #expect(rig.delivered.isEmpty)
        #expect(rig.probe.discarded == 1)
    }

    @Test func aReplyAfterAReconnectIsNotAppliedToTheNewConnection() {
        let rig = Rig()
        rig.probe.start()
        let second = Self.token(3)
        rig.token = second
        rig.probe.start()
        #expect(rig.requests[0].cancelled)
        rig.answer(0, Self.lmsTest2, connected: true)   // the old connection's answer, late
        #expect(rig.delivered.isEmpty)
        rig.answer(1, Self.lmsTest, connected: true)
        #expect(rig.delivered.count == 1)
        #expect(rig.delivered.first?.token == second)
        #expect(rig.delivered.first?.outcome == Self.identified(Self.lmsTest, .connected))
        #expect(rig.probe.discarded == 1)
    }

    @Test func aReplyAfterAChangeOfServerIsDiscarded() {
        // Settings point at another server while the old connection is still up.
        for changed in [Self.token(1, web: 9020), Self.token(1, host: "other.local"), Self.token(1, slim: 3500),
                        Self.token(1, https: true), nil] {
            let rig = Rig()
            rig.probe.start()
            rig.token = changed
            rig.answer(0, Self.lmsTest, connected: true)
            #expect(rig.delivered.isEmpty)
            #expect(rig.probe.discarded == 1)
        }
    }

    @Test func aReplyAfterCancelIsDiscarded() {
        let rig = Rig()
        rig.probe.start()
        rig.probe.cancel()
        #expect(rig.requests[0].cancelled)
        rig.answer(0, Self.lmsTest, connected: true)   // same token: the cancel alone voids it
        #expect(rig.delivered.isEmpty)
        #expect(rig.probe.discarded == 1)
    }

    @Test func notConnectedYetIsAskedAgain() {
        // The request can overtake LMS's handling of our HELO.
        let rig = Rig()
        rig.probe.start()
        rig.answer(0, Self.lmsTest, connected: false)
        #expect(rig.delivered.isEmpty)
        #expect(rig.timers.map(\.delay) == [ServerIdentityProbe.retryDelays[0]])
        rig.fire(0)
        #expect(rig.requests.count == 2)
        rig.answer(1, Self.lmsTest, connected: true)
        #expect(rig.delivered.map(\.outcome) == [Self.identified(Self.lmsTest, .connected)])
    }

    @Test func neverConnectedEndsUnverifiedAfterTheLastAttempt() {
        let rig = Rig()
        rig.probe.start()
        for attempt in 0..<ServerIdentityProbe.maxAttempts {
            #expect(rig.requests.count == attempt + 1)
            rig.answer(attempt, Self.lmsTest2, connected: false)
            if attempt < ServerIdentityProbe.maxAttempts - 1 { rig.fire(attempt) }
        }
        #expect(rig.requests.count == ServerIdentityProbe.maxAttempts)
        #expect(rig.timers.map(\.delay) == ServerIdentityProbe.retryDelays)
        #expect(rig.delivered.map(\.outcome) == [Self.identified(Self.lmsTest2, .notListed)])
    }

    @Test func failuresAreRetriedAFewTimesThenUnknown() {
        let rig = Rig()
        rig.probe.start()
        for attempt in 0..<ServerIdentityProbe.maxAttempts {
            rig.fail(attempt, status: attempt == 1 ? 500 : nil)
            if attempt < ServerIdentityProbe.maxAttempts - 1 { rig.fire(attempt) }
        }
        #expect(rig.requests.count == ServerIdentityProbe.maxAttempts)
        #expect(rig.timers.count == ServerIdentityProbe.maxAttempts - 1)
        #expect(rig.delivered.map(\.outcome) == [.unknown(.noUsableReply)])
    }

    @Test func aFailureThenAnAnswer() {
        let rig = Rig()
        rig.probe.start()
        rig.fail(0)
        rig.fire(0)
        rig.answer(1, Self.lmsTest, connected: true)
        #expect(rig.delivered.map(\.outcome) == [Self.identified(Self.lmsTest, .connected)])
        #expect(rig.timers.count == 1)
    }

    @Test func aLoginPromptIsNotRetried() {
        let rig = Rig()
        rig.probe.start()
        rig.fail(0, status: 401)
        #expect(rig.delivered.map(\.outcome) == [.unknown(.unauthorized)])
        #expect(rig.timers.isEmpty)
        #expect(rig.requests.count == 1)
    }

    @Test func aRetryAfterADisconnectSendsNothing() {
        let rig = Rig()
        rig.probe.start()
        rig.fail(0)
        rig.token = Self.token(2)
        rig.fire(0)
        #expect(rig.requests.count == 1)
        #expect(rig.delivered.isEmpty)
        #expect(rig.probe.discarded == 1)
    }

    @Test func aRetryOfTheOldConnectionDoesNotRunInTheNewOne() {
        let rig = Rig()
        rig.probe.start()
        rig.fail(0)                       // a retry is pending
        rig.token = Self.token(3)
        rig.probe.start()                 // the new connection's probe
        rig.fire(0)                       // the old retry comes due
        #expect(rig.requests.count == 2)  // only the new connection's request
        rig.answer(1, Self.lmsTest, connected: true)
        #expect(rig.delivered.count == 1)
        #expect(rig.delivered.first?.token.connectionEpoch == 3)
    }

    @Test func aConnectionThatIsNotSettingsServerIsNotAsked() {
        let rig = Rig()
        rig.token = nil   // the socket was opened to another server than Settings name now
        rig.probe.start()
        #expect(rig.requests.isEmpty)
        #expect(rig.timers.isEmpty)
        #expect(rig.delivered.isEmpty)
    }

    @Test func aRedirectedAnswerIsNeverAnIdentity() {
        let rig = Rig()
        rig.probe.start()
        for attempt in 0..<ServerIdentityProbe.maxAttempts {
            rig.answer(attempt, Self.lmsTest2, connected: true, redirected: true)
            if attempt < ServerIdentityProbe.maxAttempts - 1 { rig.fire(attempt) }
        }
        #expect(rig.delivered.map(\.outcome) == [.unknown(.noUsableReply)])
    }

    @Test func theProbeIsBounded() {
        #expect(ServerIdentityProbe.maxAttempts == ServerIdentityProbe.retryDelays.count + 1)
        let worst = Double(ServerIdentityProbe.maxAttempts) * ServerIdentityProbe.requestTimeout
            + ServerIdentityProbe.retryDelays.reduce(0, +)
        #expect(worst <= 60)
    }
}
