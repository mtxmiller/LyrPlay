// File: SlimProtoClient.swift
// Fixed to properly identify as LyrPlay app instead of AppleCoreMedia
import Foundation
import AVFoundation
import CocoaAsyncSocket
import os.log

// MARK: - Protocol Delegates
protocol SlimProtoClientDelegate: AnyObject {
    func slimProtoDidConnect()
    func slimProtoDidDisconnect(error: Error?)
    func slimProtoDidReceiveCommand(_ command: SlimProtoCommand)
    /// Whether this connect's HELO says "reconnect". Asked on main, just before the HELO.
    func slimProtoShouldHeloReconnect() -> Bool
}

/// The HELO's reconnect fields (squeezelite slimproto.c:143-145, 964-970).
/// With the 0x4000 bit and the bytes received, LMS treats the connect as the
/// same session coming back: a playing player keeps playing, a paused one
/// stays paused (Squeezebox.pm reconnect). Without it, LMS restarts the stream
/// at its own frozen time, or stops a paused player.
struct SlimProtoHeloReconnect: Equatable {
    var isReconnect: Bool
    var bytesReceived: UInt64

    static let fresh = SlimProtoHeloReconnect(isReconnect: false, bytesReceived: 0)

    var wlanChannels: UInt16 { isReconnect ? 0x4000 : 0x0000 }
}

/// Track events (decode complete, track started, underrun) that happen while
/// the control connection is down. squeezelite keeps them as decoder/output
/// state and sends them on the first loop after a reconnect; dropping them
/// leaves LMS waiting for an STMd that never comes, so the queue stops after
/// the current track. They only make sense to a server that kept our session:
/// sent after a reconnect HELO, dropped after a fresh one.
struct SlimProtoOfflineEvents {
    static let queuedCodes: Set<String> = ["STMd", "STMs", "STMu"]
    /// Far more than an outage can produce (one STMd + STMs per track).
    static let limit = 8

    private(set) var pending: [String] = []
    /// STMd written to a socket the server hasn't answered on since. A frozen
    /// connection still accepts writes, so a song that finished downloading
    /// as the outage began sent its STMd nowhere. Without it LMS reads the
    /// held STMu as "the next song is buffering" and sits in play (rig O13).
    private(set) var unconfirmed: [String] = []

    /// A track event went out on a live socket.
    mutating func sent(_ code: String) {
        guard code == "STMd" else { return }
        if unconfirmed.count >= Self.limit { unconfirmed.removeFirst() }
        unconfirmed.append(code)
    }

    /// The server sent a frame: what we wrote before it got through. (After an
    /// STMd LMS answers with the next song's strm, so a resent STMd can't make
    /// it skip one.)
    mutating func serverFrameArrived() {
        unconfirmed.removeAll()
    }

    /// The connection dropped: STMds the server never answered go out again,
    /// ahead of what was held offline. A second STMd for the same song is a
    /// no-op to LMS (ReadyToStream with nothing streaming).
    mutating func connectionLost() {
        pending = Array((unconfirmed + pending).suffix(Self.limit))
        unconfirmed.removeAll()
    }

    /// Keep `code` for later. False if it isn't a track event (not kept).
    mutating func hold(_ code: String) -> Bool {
        guard Self.queuedCodes.contains(code) else { return false }
        if pending.count >= Self.limit { pending.removeFirst() }
        pending.append(code)
        return true
    }

    /// The events to send now, in order: all of them after a reconnect HELO,
    /// none after a fresh one. Empties the queue.
    mutating func take(afterReconnect: Bool) -> [String] {
        defer { pending.removeAll(); unconfirmed.removeAll() }
        return afterReconnect ? pending : []
    }
}

// MARK: - Command Structure
struct SlimProtoCommand {
    let type: String
    let payload: Data
    
    // Stream command details
    var streamCommand: UInt8? {
        guard type == "strm", payload.count >= 1 else { return nil }
        return payload[0]
    }
    
    var streamFormat: UInt8? {
        guard type == "strm", payload.count >= 3 else { return nil }
        return payload[2]
    }
    
    var httpRequest: String? {
        guard type == "strm", payload.count > 24 else { return nil }
        let httpData = payload.subdata(in: 24..<payload.count)
        return String(data: httpData, encoding: .utf8)
    }
}

// MARK: - Framing
/// Decision logic for the 2-byte length-prefixed SlimProto server stream,
/// extracted as a pure function so the invalid-length path is unit-testable.
enum SlimProtoFraming {
    /// Sanity cap — real server frames are far smaller. An over-cap frame is
    /// treated as garbage, but its payload must still be consumed to keep the
    /// TCP stream aligned on frame boundaries.
    static let maxMessageLength: UInt16 = 10000

    enum HeaderAction: Equatable {
        case readMessage(length: UInt16)    // valid frame — read its payload
        case discardPayload(length: UInt16) // over-cap frame — consume and drop payload
        case readNextHeader                 // zero-length frame — nothing to consume
    }

    static func action(forHeader data: Data) -> HeaderAction {
        guard data.count >= 2 else { return .readNextHeader }
        let length = data.withUnsafeBytes { $0.load(as: UInt16.self).bigEndian }
        if length == 0 { return .readNextHeader }
        return length < maxMessageLength
            ? .readMessage(length: length)
            : .discardPayload(length: length)
    }
}

// MARK: - Core Protocol Handler
class SlimProtoClient: NSObject, GCDAsyncSocketDelegate {
    
    // MARK: - Dependencies
    private let settings = SettingsManager.shared
    private let logger = OSLog(subsystem: "com.lmsstream", category: "SlimProtoCore")
    
    // MARK: - Socket Management
    private(set) var socket: GCDAsyncSocket!   // read by tests; main thread only
    private var isConnected = false
    /// Track events held while disconnected. Main thread only.
    private var offlineEvents = SlimProtoOfflineEvents()
    /// The last HELO carried the reconnect bit. Main thread only.
    private(set) var lastHeloWasReconnect = false

    /// Forget the track events held while offline. Main thread only.
    func discardHeldEvents() {
        _ = offlineEvents.take(afterReconnect: false)
    }

    /// Reset All Settings (bd 92bz.11): close the connection now, connected
    /// or still connecting, with no SHUT and no position save. Nothing more
    /// arrives from it: no command, no connect, no disconnect report (so
    /// nothing arms a reconnect or a recovery). The next connect() starts on
    /// a new socket. Main thread only.
    func abandonConnection() {
        let old: GCDAsyncSocket = socket
        // No new callback after this line. One already running on the socket
        // queue, and what it queues to main, sees that `old` is no longer
        // the current socket and is dropped.
        old.synchronouslySetDelegate(nil)
        old.disconnect()
        setupSocket()
        isConnected = false
        hasRequestedInitialStatus = false
        socketConnectedAt = nil
        socketStale = false
        socketHost = ""   // no server until the next attempt (socketServer is nil)
        discardHeldEvents()
        os_log(.info, log: logger, "🔌 Connection abandoned - late commands from it are ignored")
    }
    
    // MARK: - Connection State
    private var host: String = ""
    private var port: UInt16 = 3483
    private var hasRequestedInitialStatus = false

    // The server the socket was last pointed at, and when it connected, so a
    // second connect() for the same server can leave a fresh socket alone.
    private var socketHost: String = ""
    private var socketPort: UInt16 = 0
    /// The web side of that server, as Settings had it when the attempt started (bd 92bz.3).
    private var socketWebPort = 0
    private var socketWebUseHTTPS = false
    /// The server the socket was opened to; nil before the first attempt.
    var socketServer: ServerIdentityProbe.Target? {
        guard !socketHost.isEmpty else { return nil }
        return ServerIdentityProbe.Target(host: socketHost, webPort: socketWebPort,
                                          slimProtoPort: Int(socketPort), webUseHTTPS: socketWebUseHTTPS)
    }
    private var socketConnectedAt: Date?
    /// The network changed after this socket was opened; never keep it.
    private var socketStale = false

    /// A socket younger than this is treated as live. At launch and foreground
    /// several triggers call connect() within a second (coordinator foreground,
    /// ContentView, network monitor, app-became-active); each used to tear down
    /// the socket the previous one had just opened, so recovery started on a
    /// connection that was then replaced (simulator log 2026-10-16: three
    /// connects in 0.6s, recovery dropped). An older socket may be a zombie
    /// left by iOS suspension, so it is still replaced.
    static let freshConnectionWindow: TimeInterval = 10

    // MARK: - Delegation
    weak var delegate: SlimProtoClientDelegate?
    
    weak var commandHandler: SlimProtoCommandHandler?
    
    // MARK: - Initialization
    override init() {
        super.init()
        loadSettings()
        setupSocket()
        #if DEBUG
        os_log(.info, log: logger, "SlimProtoClient initialized - Host: %{public}s:%d", host, port)
        #endif
    }
    
    // MARK: - Settings Integration
    private func loadSettings() {
        host = settings.activeServerHost
        port = UInt16(settings.activeServerSlimProtoPort)
        os_log(.info, log: logger, "Settings loaded - Host: %{public}s, Port: %d", host, port)
    }
    
    func updateServerSettings(host: String, port: UInt16) {
        self.host = host
        self.port = port
        os_log(.info, log: logger, "Server settings updated - Host: %{public}s, Port: %d", host, port)
    }
    
    // MARK: - Socket Setup
    private func setupSocket() {
        socket = GCDAsyncSocket(delegate: self, delegateQueue: DispatchQueue(label: "com.lmsstream.socket"))
        #if DEBUG
        os_log(.info, log: logger, "Socket initialized")
        #endif
    }
    
    // MARK: - Connection Management
    /// What connect() did.
    enum ConnectResult {
        case started            // a new connection attempt (didConnect reports it)
        case keptConnecting     // an attempt to this server is in flight (didConnect reports it)
        case keptConnected      // a fresh socket to this server is up: no didConnect will come
        case noHost
    }

    @discardableResult
    func connect() -> ConnectResult {
        guard !host.isEmpty else {
            os_log(.error, log: logger, "Cannot connect - host is empty")
            return .noHost
        }

        // The whole address: an edit of the web port or of http/https alone
        // is another server address too (its identity is asked there).
        let sameServer = socketHost == host && socketPort == port
            && socketWebPort == settings.activeServerWebPort && socketWebUseHTTPS == settings.activeServerWebUseHTTPS
        // Connected but not yet reported on main counts as connecting: didConnect is on its way.
        let connecting = !socket.isDisconnected && (!socket.isConnected || socketConnectedAt == nil)
        let connectedFor = socket.isConnected ? socketConnectedAt.map { Date().timeIntervalSince($0) } : nil
        if !socketStale, Self.shouldKeepExistingSocket(sameServer: sameServer, isConnecting: connecting,
                                         isConnected: socket.isConnected, connectedFor: connectedFor) {
            os_log(.info, log: logger, "Keeping the %{public}s socket to %{public}s:%d - not reconnecting",
                   connecting ? "connecting" : "fresh", host, port)
            return connecting ? .keptConnecting : .keptConnected
        }

        // CRITICAL FIX: Clean up any existing connection first
        if isConnected || socket.isConnected {
            os_log(.info, log: logger, "Cleaning up existing connection before reconnecting")
            disconnect()
            
            // Wait a moment for cleanup
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.attemptConnection()
            }
        } else {
            if !socket.isDisconnected {
                // Still connecting, to another address than the one asked for
                // now: left alone it would connect later (a new attempt
                // cannot start on a socket that is connecting).
                abandonAttempt()
            }
            attemptConnection()
        }
        return .started
    }

    /// Drops a connection attempt that is under way, with no report (it
    /// never connected). Main thread only.
    private func abandonAttempt() {
        let old: GCDAsyncSocket = socket
        old.synchronouslySetDelegate(nil)
        old.disconnect()
        setupSocket()
        socketConnectedAt = nil
        socketStale = false
        socketHost = ""
        os_log(.info, log: logger, "🔌 Connection attempt abandoned")
    }
    
    /// The network path changed: the next connect() replaces the socket even if it
    /// is new (opened on home Wi-Fi in the driveway, then Wi-Fi drops in the car).
    func markSocketStale() {
        socketStale = true
    }

    /// Leave the socket alone when it is already connecting to, or freshly
    /// connected to, the server being asked for.
    static func shouldKeepExistingSocket(sameServer: Bool, isConnecting: Bool,
                                         isConnected: Bool, connectedFor: TimeInterval?) -> Bool {
        guard sameServer else { return false }
        if isConnecting { return true }
        if isConnected, let age = connectedFor, age < freshConnectionWindow { return true }
        return false
    }

    private func attemptConnection() {
        guard !isConnected else {
            os_log(.info, log: logger, "Already connected")
            return
        }
        
        // Refresh settings before connecting
        loadSettings()
        
        os_log(.info, log: logger, "Attempting to connect to %{public}s:%d", host, port)
        
        do {
            // 4s TCP connect timeout enables fast failover to backup server (issue #76)
            try socket.connect(toHost: host, onPort: port, withTimeout: 4)
            // Only once the attempt is under way: if connect throws (already
            // connecting), the in-flight socket keeps its own server's label.
            socketHost = host
            socketPort = port
            socketWebPort = settings.activeServerWebPort
            socketWebUseHTTPS = settings.activeServerWebUseHTTPS
            socketConnectedAt = nil
            socketStale = false
        } catch {
            os_log(.error, log: logger, "Connection error: %{public}s", error.localizedDescription)
        }
    }
    
    func disconnect() {
        if socket.isConnected {
            socket.disconnect()
        } else if !socket.isDisconnected {
            abandonAttempt()   // it would connect while the caller waits
        }
        isConnected = false
        hasRequestedInitialStatus = false
        os_log(.info, log: logger, "Disconnected and reset connection state")
    }
    
    func disconnectWithPositionSave() {
        if socket.isConnected {
            // Send SHUT command to trigger server's persistPlaybackStateForPowerOff()
            sendShutCommand()
            
            // Give server a moment to process SHUT, then disconnect
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.socket.disconnect()
            }
        }
        isConnected = false
        hasRequestedInitialStatus = false
        os_log(.info, log: logger, "Sent SHUT command and disconnected to trigger server position saving")
    }
    
    private func sendShutCommand() {
        let command = "SHUT"
        let length = UInt32(0) // No additional data
        
        var frame = Data()
        frame.append(command.data(using: .ascii)!)
        frame.append(withUnsafeBytes(of: length.bigEndian) { Data($0) })
        
        socket.write(frame, withTimeout: 1.0, tag: 0)
        os_log(.info, log: logger, "🔌 Sent SHUT command to trigger server position saving")
    }
    
    // MARK: - Socket Delegate Methods
    // NOTE (single-threaded control plane, bd LMS_StreamTest-433.2.1):
    // GCDAsyncSocket delivers these callbacks on the socket queue. Socket I/O
    // (HELO send, read re-arm, framing) stays here, but connection state and
    // every delegate notification hop to MAIN — the whole control plane
    // (coordinator, command handler, timers) is main-thread-confined,
    // matching squeezelite's single-threaded slimproto loop.
    func socket(_ sock: GCDAsyncSocket, didConnectToHost host: String, port: UInt16) {
        os_log(.info, log: logger, "✅ Connected to LMS at %{public}s:%d", host, port)

        // Arm the first header read now; the server answers the HELO right away.
        // (All I/O in these callbacks is on `sock`, the socket they are for:
        // `self.socket` belongs to main and may already be a newer one.)
        sock.readData(toLength: 2, withTimeout: 30, tag: 0)
        os_log(.info, log: logger, "Read data initiated after connect - expecting 2-byte length header")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // Dropped (or replaced by a newer connect) before this hop ran: the
            // disconnect callback reports it; don't spend the held events on it.
            guard sock === self.socket, sock.isConnected else {
                os_log(.info, log: self.logger, "Socket gone before the HELO - skipping this connect")
                return
            }
            // HELO from main: whether it says "reconnect" depends on player
            // state, which lives on main. Nothing is read before the HELO.
            let reconnect = (self.delegate?.slimProtoShouldHeloReconnect() ?? false)
                ? SlimProtoHeloReconnect(isReconnect: true,
                                         bytesReceived: self.commandHandler?.getStatTelemetry().bytesReceived ?? 0)
                : .fresh
            self.sendHelo(reconnect: reconnect)
            self.lastHeloWasReconnect = reconnect.isReconnect
            self.isConnected = true
            self.socketConnectedAt = Date()
            self.socketStale = false

            let held = self.offlineEvents.take(afterReconnect: reconnect.isReconnect)
            if !held.isEmpty {
                os_log(.info, log: self.logger, "📬 Sending track events held while offline: %{public}s",
                       held.joined(separator: ", "))
                held.forEach { self.sendStatus($0) }
            }

            // Request initial status after brief delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if !self.hasRequestedInitialStatus {
                    self.hasRequestedInitialStatus = true
                    self.sendStatus("STMt")
                    os_log(.info, log: self.logger, "🔄 Requested initial status to detect existing streams")
                }
            }

            self.delegate?.slimProtoDidConnect()
        }
    }

    func socketDidDisconnect(_ sock: GCDAsyncSocket, withError err: Error?) {
        if let error = err {
            os_log(.error, log: logger, "❌ Disconnected with error: %{public}s", error.localizedDescription)
        } else {
            os_log(.info, log: logger, "🔌 Disconnected gracefully")
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // An abandoned socket ended on purpose: nothing to report.
            guard sock === self.socket else { return }
            self.offlineEvents.connectionLost()
            self.isConnected = false
            self.hasRequestedInitialStatus = false
            self.delegate?.slimProtoDidDisconnect(error: err)
        }
    }
    
    func socket(_ sock: GCDAsyncSocket, didRead data: Data, withTag tag: Int) {
        if tag == 0 {
            // Read 2-byte length header
            guard data.count >= 2 else {
                os_log(.error, log: logger, "Length header too short: %d bytes", data.count)
                sock.readData(toLength: 2, withTimeout: 30, tag: 0)
                return
            }
            
            // Too spammy - uncomment only for debugging message parsing
            // os_log(.debug, log: logger, "Server message length: %d bytes", messageLength)

            switch SlimProtoFraming.action(forHeader: data) {
            case .readMessage(let length):
                sock.readData(toLength: UInt(length), withTimeout: 30, tag: 1)
            case .discardPayload(let length):
                // The oversized frame's payload is still in the TCP stream —
                // it must be consumed before the next header read, or every
                // subsequent "header" is actually message body (permanent desync).
                os_log(.error, log: logger, "Invalid message length: %d — discarding payload to stay frame-aligned", length)
                sock.readData(toLength: UInt(length), withTimeout: 30, tag: 2)
            case .readNextHeader:
                os_log(.error, log: logger, "Zero message length")
                sock.readData(toLength: 2, withTimeout: 30, tag: 0)
            }

        } else if tag == 1 {
            // Read complete message
            guard data.count >= 4 else {
                os_log(.error, log: logger, "Message too short: %d bytes", data.count)
                sock.readData(toLength: 2, withTimeout: 30, tag: 0)
                return
            }
            
            let commandData = data.subdata(in: 0..<4)
            let payloadData = data.count > 4 ? data.subdata(in: 4..<data.count) : Data()
            
            guard let commandString = String(data: commandData, encoding: .ascii) else {
                os_log(.error, log: logger, "Failed to decode command")
                sock.readData(toLength: 2, withTimeout: 30, tag: 0)
                return
            }
            
            // Create command structure
            let command = SlimProtoCommand(type: commandString, payload: payloadData)

            // Too spammy - uncomment only for debugging server commands
            // os_log(.debug, log: logger, "📨 Received: %{public}s (%d bytes)", commandString, payloadData.count)

            // Command processing runs on main (single-threaded control plane).
            // Main-queue FIFO preserves server command order.
            DispatchQueue.main.async { [weak self] in
                // Received before the session was ended (Reset All Settings):
                // a late strm or serv must not act on the new state.
                guard let self = self, sock === self.socket else { return }
                self.offlineEvents.serverFrameArrived()
                self.delegate?.slimProtoDidReceiveCommand(command)
            }

            // Continue reading
            sock.readData(toLength: 2, withTimeout: 30, tag: 0)

        } else if tag == 2 {
            // Discarded payload of an invalid-length frame — stream is
            // frame-aligned again, resume header reads.
            sock.readData(toLength: 2, withTimeout: 30, tag: 0)
        }
    }
    
    // MARK: - FIXED: Protocol Messages with proper device identification
    private func sendHelo(reconnect: SlimProtoHeloReconnect) {
        os_log(.info, log: logger, "Sending HELO message as LyrPlay for iOS (reconnect: %{public}s, bytes: %llu)",
               reconnect.isReconnect ? "YES" : "NO", reconnect.bytesReceived)

        // Device ID 12 = squeezelite — well-recognized by LMS. Prevents the
        // "AppleCoreMedia" identification issue.
        let deviceID: UInt8 = 12
        let revision: UInt8 = 0   // Standard revision

        // Get MAC address from settings
        let macString = settings.playerMACAddress
        let macComponents = macString.components(separatedBy: ":")
        let macAddress: [UInt8] = macComponents.compactMap { UInt8($0, radix: 16) }
        let finalMacAddress: [UInt8] = macAddress.count == 6 ? macAddress : [0x00, 0x04, 0x20, 0x12, 0x34, 0x56]

        var helloData = Data()

        // Device ID (1 byte) - 12 = squeezelite
        helloData.append(deviceID)

        // Revision (1 byte)
        helloData.append(revision)

        // MAC address (6 bytes)
        helloData.append(Data(finalMacAddress))

        // UUID (16 bytes) - optional, using zeros
        helloData.append(Data(repeating: 0, count: 16))

        // WLAN channel list (2 bytes): bit 0x4000 = reconnect (see SlimProtoHeloReconnect)
        let wlanChannels = reconnect.wlanChannels
        helloData.append(Data([UInt8(wlanChannels >> 8), UInt8(wlanChannels & 0xff)]))

        // Bytes received (8 bytes): of the current stream, on a reconnect
        helloData.append(withUnsafeBytes(of: reconnect.bytesReceived.bigEndian) { Data($0) })

        // Language (2 bytes) - optional, "en"
        helloData.append("en".data(using: .ascii) ?? Data([0x65, 0x6e]))

        // *** FIXED: Enhanced capabilities string with user-configurable FLAC support ***
        var capabilities = settings.capabilitiesString

        // Rejoin sync group across reconnects: the server regex-matches the TEXT
        // "SyncgroupID=\d{10}" INSIDE the capabilities string (Slimproto.pm:985),
        // and squeezelite appends ",SyncgroupID=<digits>" (slimproto.c:480). The
        // old form — NUL + 10 raw bytes after the string — could never match.
        // bd LMS_StreamTest-433.4.2
        if let savedSyncGroup = settings.loadSyncGroupID() {
            capabilities += ",SyncgroupID=\(savedSyncGroup)"
            os_log(.info, log: logger, "🔗 Including saved sync group ID in HELO: %{public}s", savedSyncGroup)
        }

        if let capabilitiesData = capabilities.data(using: .utf8) {
            helloData.append(capabilitiesData)
            os_log(.info, log: logger, "Added capabilities: %{public}s", capabilities)
        }

        // Create full message
        let command = "HELO".data(using: .ascii)!
        let length = UInt32(helloData.count).bigEndian
        let lengthData = withUnsafeBytes(of: length) { Data($0) }

        var fullMessage = Data()
        fullMessage.append(command)
        fullMessage.append(lengthData)
        fullMessage.append(helloData)

        socket.write(fullMessage, withTimeout: 30, tag: 1)

        os_log(.info, log: logger, "✅ HELO sent as squeezelite with player name: '%{public}s', MAC: %{public}s",
               settings.effectivePlayerName, settings.formattedMACAddress)
    }
    
    /// System uptime in milliseconds as SlimProto jiffies, wrapping at
    /// UInt32.max (~49.7 days of uptime) like squeezelite's gettime_ms.
    /// A plain UInt32(Double) conversion traps past that uptime, crashing the
    /// app on every STAT send until the phone is rebooted (bd LMS_StreamTest-7a8).
    static func jiffies(uptimeSeconds: TimeInterval) -> UInt32 {
        return UInt32(truncatingIfNeeded: Int64(uptimeSeconds * 1000))
    }

    /// Milliseconds from `now` until `target`, both wrapping 32-bit jiffies.
    /// Negative when the target has passed. Correct across the 2^32 wrap.
    static func jiffiesUntil(_ target: UInt32, now: UInt32) -> Int32 {
        return Int32(bitPattern: target &- now)
    }

    /// Converts a strm 'u' start-at time (wrapping 32-bit jiffies) into a
    /// deadline on the unwrapped `systemUptime` clock, in seconds. LMS sends the
    /// target in the same wrapped clock as our STAT jiffies, so comparing it
    /// with raw uptime made every target look overdue past ~49.7 days of
    /// uptime (bd LMS_StreamTest-92bz.7). A passed target gives a deadline in
    /// the past. No upper limit here: LMS start delays are server and player
    /// prefs and can legitimately exceed 10 s (StreamingController _syncStart).
    static func syncStartDeadline(targetJiffies: UInt32, uptimeSeconds: TimeInterval) -> TimeInterval {
        let nowMs = Int64(uptimeSeconds * 1000)
        let waitMs = jiffiesUntil(targetJiffies, now: UInt32(truncatingIfNeeded: nowMs))
        return TimeInterval(nowMs + Int64(waitMs)) / 1000.0
    }

    /// Uptime the app's jiffies clock counts from: 1 s before the app first
    /// reads it, captured once per process (the helpers below take the base
    /// before they read "now", so the first value is never under 1000). Jiffies sent to LMS are time since
    /// this in-app event, never raw system uptime: Apple's boot-time API rule
    /// (35F9.1) forbids sending uptime off the device (bd LMS_StreamTest-92bz.12).
    /// LMS only needs a steady millisecond counter and re-estimates its epoch
    /// on every HELO (Slimproto.pm, Player.pm trackJiffiesEpoch). The 1 s head
    /// start keeps the first values away from 0, which in a strm 'u' means
    /// "unpause now".
    static let jiffiesBaseUptime: TimeInterval = ProcessInfo.processInfo.systemUptime - 1.0

    /// The jiffies sent in STAT: milliseconds since `jiffiesBaseUptime`,
    /// wrapping at 32 bits. Same `systemUptime` clock as before, so it still
    /// stops while the device sleeps.
    static func appJiffies(uptimeSeconds: TimeInterval? = nil,
                           baseUptime: TimeInterval = jiffiesBaseUptime) -> UInt32 {
        // "now" is read here, after the caller evaluated the base.
        let now = uptimeSeconds ?? ProcessInfo.processInfo.systemUptime
        return jiffies(uptimeSeconds: now - baseUptime)
    }

    /// Converts a strm 'u' start-at time, given in the `appJiffies` clock, into
    /// a deadline on the `systemUptime` clock (seconds) for the start timers.
    static func appSyncStartDeadline(targetJiffies: UInt32,
                                     uptimeSeconds: TimeInterval? = nil,
                                     baseUptime: TimeInterval = jiffiesBaseUptime) -> TimeInterval {
        let now = uptimeSeconds ?? ProcessInfo.processInfo.systemUptime
        return baseUptime + syncStartDeadline(targetJiffies: targetJiffies, uptimeSeconds: now - baseUptime)
    }

    func sendStatus(_ code: String, serverTimestamp: UInt32 = 0) {
        guard isConnected else {
            if offlineEvents.hold(code) {
                os_log(.info, log: logger, "📬 Not connected - holding %{public}s for the reconnect", code)
            } else {
                os_log(.error, log: logger, "Cannot send status - not connected")
            }
            return
        }

        // Too spammy - uncomment only for debugging STAT sends
        // os_log(.debug, log: logger, "Sending STAT: %{public}s", code)

        let statusData = statusPayload(code, serverTimestamp: serverTimestamp)

        // Create and send the message
        let command = "STAT".data(using: .ascii)!
        let length = UInt32(statusData.count).bigEndian
        let lengthData = withUnsafeBytes(of: length) { Data($0) }

        var fullMessage = Data()
        fullMessage.append(command)
        fullMessage.append(lengthData)
        fullMessage.append(statusData)

        // Too spammy - uncomment only for debugging STAT packets
        // os_log(.debug, log: logger, "STAT packet: %{public}s", fullMessage.map { String(format: "%02X", $0) }.joined(separator: " "))

        socket.write(fullMessage, withTimeout: 30, tag: 2)
        offlineEvents.sent(code)
    }

    /// The STAT body `sendStatus` sends. The clock parameters are for tests.
    func statusPayload(_ code: String, serverTimestamp: UInt32 = 0,
                       uptimeSeconds: TimeInterval? = nil,
                       baseUptime: TimeInterval = SlimProtoClient.jiffiesBaseUptime) -> Data {
        var statusData = Data()
        
        // Event code (4 bytes, space-padded)
        let eventCode = code.padding(toLength: 4, withPad: " ", startingAt: 0)
        statusData.append(eventCode.data(using: .ascii) ?? Data())
        
        // Basic fields (same for ALL status packets)
        statusData.append(0) // num_crlf
        statusData.append(UInt8(ascii: "m")) // MAS Initialized
        
        // MAS Mode based on code
        if code == "STMp" {
            statusData.append(UInt8(ascii: "p")) // Paused
        } else {
            statusData.append(0) // Playing/other
        }
        
        // Real buffer/byte telemetry from the active stream path — the old code
        // fabricated all three (fullness = size/2, bytesReceived = wall clock ×
        // 40000). LMS uses them for rebuffer detection and display; squeezelite
        // reports real values. bd LMS_StreamTest-433.4.3
        let telemetry = commandHandler?.getStatTelemetry() ?? SlimProtoStatTelemetry()

        // Buffer info (8 bytes total)
        // Network buffer size in bytes (not playback buffer duration)
        let bufferSize = UInt32(settings.networkBufferKB * 1024)
        statusData.append(Data([
            UInt8((bufferSize >> 24) & 0xff),
            UInt8((bufferSize >> 16) & 0xff),
            UInt8((bufferSize >> 8) & 0xff),
            UInt8(bufferSize & 0xff)
        ]))

        // Rcv buffer fullness: bytes downloaded but not yet decoded, clamped to
        // the reported capacity.
        let bufferFullness = UInt32(min(telemetry.streamBufferedBytes, UInt64(bufferSize)))
        statusData.append(Data([
            UInt8((bufferFullness >> 24) & 0xff),
            UInt8((bufferFullness >> 16) & 0xff),
            UInt8((bufferFullness >> 8) & 0xff),
            UInt8(bufferFullness & 0xff)
        ]))

        // Bytes received (8 bytes total): downloaded since the current stream
        // started (squeezelite's per-stream counter, reset by each strm 's').
        let bytesReceived = telemetry.bytesReceived
        statusData.append(Data([
            UInt8((bytesReceived >> 56) & 0xff),
            UInt8((bytesReceived >> 48) & 0xff),
            UInt8((bytesReceived >> 40) & 0xff),
            UInt8((bytesReceived >> 32) & 0xff),
            UInt8((bytesReceived >> 24) & 0xff),
            UInt8((bytesReceived >> 16) & 0xff),
            UInt8((bytesReceived >> 8) & 0xff),
            UInt8(bytesReceived & 0xff)
        ]))
        
        // Signal strength (2 bytes)
        statusData.append(Data([0xFF, 0xFF])) // Like C reference: 0xffff
        
        // Jiffies (4 bytes) - CRITICAL: a steady millisecond counter, NOT Unix epoch time
        // Server calculates player's jiffies epoch based on this value
        // Using wrong time source causes synchronized start to target far future
        // Time since an in-app event, not raw uptime (see jiffiesBaseUptime)
        let jiffies = SlimProtoClient.appJiffies(uptimeSeconds: uptimeSeconds, baseUptime: baseUptime)
        statusData.append(Data([
            UInt8((jiffies >> 24) & 0xff),
            UInt8((jiffies >> 16) & 0xff),
            UInt8((jiffies >> 8) & 0xff),
            UInt8(jiffies & 0xff)
        ]))
        
        // Output buffer size (4 bytes): decoded-PCM capacity (decode loop's
        // soft-throttle ceiling on the push path). Floor at the old constant so
        // an idle player never reports a zero-size buffer (server-side ratios).
        let outputBufferSize = max(UInt32(clamping: telemetry.outputBufferCapacity), 8192)
        statusData.append(Data([
            UInt8((outputBufferSize >> 24) & 0xff),
            UInt8((outputBufferSize >> 16) & 0xff),
            UInt8((outputBufferSize >> 8) & 0xff),
            UInt8(outputBufferSize & 0xff)
        ]))

        // Output buffer fullness (4 bytes): decoded PCM awaiting playback
        // (push-stream queue + BASS playback buffer), clamped to capacity.
        let outputBufferFullness = UInt32(min(telemetry.outputBufferedBytes, UInt64(outputBufferSize)))
        statusData.append(Data([
            UInt8((outputBufferFullness >> 24) & 0xff),
            UInt8((outputBufferFullness >> 16) & 0xff),
            UInt8((outputBufferFullness >> 8) & 0xff),
            UInt8(outputBufferFullness & 0xff)
        ]))
        
        // CRITICAL: Always include ALL remaining fields for consistent packet structure

        // Get current audio position for timing.
        // Subtract iOS output latency (AVAudioSession.outputLatency = iOS Audio Queue +
        // hardware latency, ~15ms typical, equivalent to squeezelite's device_frames /
        // sample_rate). Without this, BASS_ChannelGetPosition reports samples consumed
        // by the BASS mixer — the iOS HAL ring buffer that sits between BASS and the
        // speaker is invisible, so STAT elapsed_ms is consistently ahead of where
        // audio has actually been heard. Fixes Bug 4 in the sync drift plan.
        let position: Double
        if let commandHandler = commandHandler {
            position = commandHandler.getCurrentAudioTime()
        } else {
            position = 0.0
        }
        let outputLatency = AVAudioSession.sharedInstance().outputLatency
        let adjusted = max(0, position - outputLatency)
        let clampedPosition = min(adjusted, 86400) // Max 24 hours
        
        // NOTE: Don't update coordinator with audio player time - that's wrong!
        // The coordinator should get server time from JSON-RPC responses, not audio player time
        // coordinator.updateServerTime(position: clampedPosition, isPlaying: isPlaying)
        
        // Elapsed seconds (4 bytes)
        let elapsedSeconds = UInt32(clampedPosition)
        statusData.append(Data([
            UInt8((elapsedSeconds >> 24) & 0xff),
            UInt8((elapsedSeconds >> 16) & 0xff),
            UInt8((elapsedSeconds >> 8) & 0xff),
            UInt8(elapsedSeconds & 0xff)
        ]))
        
        // Voltage (2 bytes) - not used
        statusData.append(Data([0x00, 0x00]))
        
        // Elapsed milliseconds (4 bytes)
        let elapsedMs = UInt32(clampedPosition * 1000)
        statusData.append(Data([
            UInt8((elapsedMs >> 24) & 0xff),
            UInt8((elapsedMs >> 16) & 0xff),
            UInt8((elapsedMs >> 8) & 0xff),
            UInt8(elapsedMs & 0xff)
        ]))
        
        // Server timestamp (4 bytes) - echo back what server sent us
        statusData.append(Data([
            UInt8((serverTimestamp >> 24) & 0xff),
            UInt8((serverTimestamp >> 16) & 0xff),
            UInt8((serverTimestamp >> 8) & 0xff),
            UInt8(serverTimestamp & 0xff)
        ]))
        
        // Error code (2 bytes)
        statusData.append(Data([0x00, 0x00]))

        return statusData
    }

    // MARK: - Public Interface
    var connectionState: String {
        return isConnected ? "Connected" : "Disconnected"
    }
    
    // MARK: - Raw Message Sending (for SETD responses)
    func sendRawMessage(_ message: Data) {
        guard isConnected else {
            os_log(.error, log: logger, "Cannot send raw message - not connected")
            return
        }
        
        socket.write(message, withTimeout: 30, tag: 3)
        os_log(.debug, log: logger, "📤 Raw message sent (%d bytes)", message.count)
    }
    
    deinit {
        disconnect()
    }
}
