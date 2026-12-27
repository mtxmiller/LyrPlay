// File: ServerIdentityProbe.swift
// Asks the LMS behind a new SlimProto connection who it is
// (bd LMS_StreamTest-92bz.3, part 1 of 4).
//
// One JSON-RPC `serverstatus 0 999` per connection gives the server's `uuid`
// and its player list. Our MAC in `players_loop` with `connected` 1 shows the
// web port and the SlimProto port reach the same LMS: only then is the
// identity verified for this connection.
//
// A reply is for the connection it was asked on. The Token is the connection
// count plus the server the socket was opened to (host, web port, web scheme,
// SlimProto port, taken when the connection attempt started, not when it
// succeeded). There is a current token only while Settings still name that
// server: a socket opened to A that connects after Settings moved to B has
// none, and is not probed. The token is taken when the probe starts and
// compared again when anything comes back and before every retry: after a
// disconnect, a reconnect or a change of server it differs and the reply is
// discarded, whatever it says. The request goes to the token's address, and
// an answer that came from another origin (a redirect) is not used.
//
// Bounded: at most `maxAttempts` requests per connection. A request that
// fails or a server that does not list us as connected yet (the request can
// overtake LMS's handling of our HELO) is asked again after `retryDelays`;
// a 401 (password-protected server, no or wrong login) is not. The identity
// then stays unknown until the next connection.
//
// Main thread only. The coordinator owns one and supplies the environment.
import Foundation
import os.log

protocol ServerIdentityProbeCancellable: AnyObject {
    func cancel()
}

extension URLSessionTask: ServerIdentityProbeCancellable {}

final class ServerIdentityProbe {

    /// A server as one connection addresses it.
    struct Target: Equatable {
        let endpoint: ServerEndpoint
        let slimProtoPort: Int
        let webUseHTTPS: Bool

        init(host: String, webPort: Int, slimProtoPort: Int, webUseHTTPS: Bool) {
            endpoint = ServerEndpoint(host: host, webPort: webPort)
            self.slimProtoPort = slimProtoPort
            self.webUseHTTPS = webUseHTTPS
        }
    }

    /// The connection a probe belongs to.
    struct Token: Equatable {
        /// Counts SlimProto connects and disconnects.
        let connectionEpoch: Int
        /// The server the socket was opened to.
        let target: Target

        var endpoint: ServerEndpoint { target.endpoint }

        /// The token of the connection as it is now: nil with no socket, and
        /// when Settings name another server than the socket was opened to.
        static func current(connectionEpoch: Int, socket: Target?, settings: Target) -> Token? {
            guard let socket = socket, socket == settings else { return nil }
            return Token(connectionEpoch: connectionEpoch, target: socket)
        }
    }

    /// Our player in the server's `players_loop`.
    enum PlayerPresence: Equatable {
        case connected
        case listedNotConnected
        case notListed
    }

    /// What a usable `serverstatus` reply says.
    struct Reply: Equatable {
        let identity: ServerIdentity
        let player: PlayerPresence

        /// The LMS that answered on the web port holds our SlimProto connection.
        var verified: Bool { player == .connected }
    }

    enum Parsed: Equatable {
        case reply(Reply)
        /// HTTP 401.
        case unauthorized
        /// No reply, another HTTP error, or no uuid in it.
        case unusable
    }

    /// What came back for one request. `json` is the decoded body, if any.
    struct Transport {
        var statusCode: Int?
        var json: [String: Any]?
        /// The answer came from another origin than the one asked.
        var redirected = false
    }

    enum Outcome: Equatable {
        /// The server's identity; `verified` only if it lists us as connected.
        case identified(Reply)
        case unknown(Unknown)
    }

    enum Unknown: Equatable {
        case unauthorized
        case noUsableReply
    }

    struct Environment {
        /// The connection as it is now (see Token.current).
        var token: () -> Token?
        /// Our MAC as LMS lists it.
        var playerMAC: () -> String
        /// Sends `serverstatus 0 999` to the token's server; the completion is delivered on main.
        var send: (Token, TimeInterval, @escaping (Transport) -> Void) -> ServerIdentityProbeCancellable?
        /// Runs the block on main after the delay.
        var schedule: (TimeInterval, @escaping () -> Void) -> Void
        /// The result for the connection that is still the current one.
        var deliver: (Token, Outcome) -> Void
        /// Every usable reply on the current connection, as it arrives:
        /// the uuid the web port answers with, whether or not it lists our
        /// player (a reply that is asked again is otherwise not reported).
        var observe: (Token, ServerIdentity) -> Void = { _, _ in }
    }

    static let maxAttempts = 4
    /// Seconds before the 2nd, 3rd and 4th request.
    static let retryDelays: [TimeInterval] = [1, 3, 8]
    static let requestTimeout: TimeInterval = 5

    /// The command, without the player id: a server query.
    static let command: [Any] = ["serverstatus", 0, 999]

    private let environment: Environment
    private let logger = OSLog(subsystem: "com.lmsstream", category: "ServerIdentity")
    /// Voids what an earlier `start` or a `cancel` left in flight.
    private var run = 0
    private var task: ServerIdentityProbeCancellable?
    /// Replies and retries dropped because their connection was gone.
    private(set) var discarded = 0

    init(environment: Environment) {
        self.environment = environment
    }

    /// Probes the connection that was just established.
    func start() {
        cancel()
        guard let token = environment.token() else {
            os_log(.default, log: logger, "🪪 Server identity not asked - Settings name another server than this connection's")
            return
        }
        attempt(1, token: token, run: run)
    }

    /// Nothing in flight is acted on any more (disconnect, server change).
    func cancel() {
        run += 1
        task?.cancel()
        task = nil
    }

    private func isCurrent(_ token: Token, run: Int) -> Bool {
        run == self.run && token == environment.token()
    }

    private func attempt(_ number: Int, token: Token, run: Int) {
        task = environment.send(token, Self.requestTimeout) { [weak self] transport in
            guard let self = self else { return }
            guard self.isCurrent(token, run: run) else {
                self.discard(token, what: "reply")
                return
            }
            self.task = nil
            let parsed = Self.parse(statusCode: transport.statusCode, json: transport.json,
                                    playerMAC: self.environment.playerMAC(), redirected: transport.redirected)
            if case .reply(let reply) = parsed {
                self.environment.observe(token, reply.identity)
                guard self.isCurrent(token, run: run) else { return }
            }
            switch parsed {
            case .reply(let reply) where reply.verified:
                self.environment.deliver(token, .identified(reply))
            case .unauthorized:
                self.environment.deliver(token, .unknown(.unauthorized))
            case .reply, .unusable:
                guard number < Self.maxAttempts else {
                    if case .reply(let reply) = parsed {
                        self.environment.deliver(token, .identified(reply))
                    } else {
                        self.environment.deliver(token, .unknown(.noUsableReply))
                    }
                    return
                }
                self.environment.schedule(Self.retryDelays[number - 1]) { [weak self] in
                    guard let self = self else { return }
                    guard self.isCurrent(token, run: run) else {
                        self.discard(token, what: "retry")
                        return
                    }
                    self.attempt(number + 1, token: token, run: run)
                }
            }
        }
    }

    private func discard(_ token: Token, what: String) {
        discarded += 1
        os_log(.default, log: logger,
               "🪪 Server identity %{public}s for connection %d (%{public}s) discarded - now %{public}s",
               what, token.connectionEpoch, token.endpoint.logDescription,
               environment.token().map { "connection \($0.connectionEpoch) (\($0.endpoint.logDescription))" } ?? "no connection to the server in Settings")
    }

    // MARK: - Reading the reply (pure)

    /// Reads a `serverstatus` reply. LMS leaves a loop key out when the list
    /// is empty, so no `players_loop` means we are not listed. An answer from
    /// another origin than the one asked says nothing about this server.
    static func parse(statusCode: Int?, json: [String: Any]?, playerMAC: String, redirected: Bool = false) -> Parsed {
        if redirected { return .unusable }
        if statusCode == 401 { return .unauthorized }
        guard let statusCode = statusCode, (200..<300).contains(statusCode),
              let result = json?["result"] as? [String: Any],
              let identity = ServerIdentity(uuid: result["uuid"] as? String) else { return .unusable }
        let mac = playerMAC.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let players = result["players_loop"] as? [[String: Any]] ?? []
        let ours = mac.isEmpty ? [] : players.filter { ($0["playerid"] as? String)?.lowercased() == mac }
        let presence: PlayerPresence
        if ours.contains(where: { isOne($0["connected"]) }) {
            presence = .connected
        } else {
            presence = ours.isEmpty ? .notListed : .listedNotConnected
        }
        return .reply(Reply(identity: identity, player: presence))
    }

    /// LMS sends flags as the number 1 or the string "1", depending on the query and version.
    private static func isOne(_ value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.doubleValue == 1 }
        if let string = value as? String { return string == "1" }
        return false
    }

    /// True if the answer came from the scheme, host and port that were asked.
    static func sameOrigin(asked: URL, answered: URL?) -> Bool {
        guard let answered = answered else { return false }
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return asked.scheme?.lowercased() == answered.scheme?.lowercased()
            && asked.host?.lowercased() == answered.host?.lowercased()
            && port(asked) == port(answered)
    }
}
