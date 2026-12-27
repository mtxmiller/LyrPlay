// File: ServerDiscoveryManager.swift
// Simple LMS server discovery using standard UDP broadcast protocol
import Foundation
import Combine
import os.log

struct DiscoveredServer: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let host: String
    let port: Int

    var displayName: String {
        return "\(name) (\(host))"
    }
}

class ServerDiscoveryManager: ObservableObject {
    
    // MARK: - Published State
    @Published var isDiscovering = false
    @Published var discoveredServers: [DiscoveredServer] = []
    /// The server `validateServer` is checking now. A reply for any other
    /// server (an earlier tap, or after `cancelValidation`) is dropped.
    @Published private(set) var validatingServerID: UUID?
    private var validationTask: URLSessionDataTask?
    
    // MARK: - Configuration
    private let logger = OSLog(subsystem: "com.lmsstream", category: "ServerDiscovery")
    /// Where requests go: nil = the broadcast addresses of this device. Tests pass a localhost responder.
    private let targets: [String]?
    private let port: UInt16
    /// The times below are multiplied by this: 1 in the app, less in tests.
    let pace: Double

    /// When requests go out, in seconds from the start. Wi-Fi drops UDP, so ask more than once.
    static let sendTimes: [TimeInterval] = [0, 0.5, 1.5, 3, 5]
    /// A search that found something listens this long, for slower servers:
    /// a second past the last request, so a server that hears only that one is still listed.
    static let listenTime: TimeInterval = 6
    /// A search that found nothing gives up after this long.
    static let maxListenTime: TimeInterval = 10

    // MARK: - Running search (main thread only)
    /// The open socket of the running search; nil when none runs. Cancelling closes the socket.
    private var socketSource: DispatchSourceRead?
    /// Goes up with every start and end, so timers of an earlier search do nothing.
    private var searchID = 0
    private var searchStarted = DispatchTime.now()

    init(targets: [String]? = nil, port: UInt16 = 3483, pace: Double = 1) {
        self.targets = targets
        self.port = port
        self.pace = pace
    }

    deinit {
        socketSource?.cancel()
    }
    
    // MARK: - Public Interface
    
    /// Start LMS server discovery. Call on the main thread. Each server is
    /// added to the end of `discoveredServers` as soon as it answers, so rows
    /// already on screen never move; `isDiscovering` turns false at the end.
    func startDiscovery() {
        guard !isDiscovering else { return }

        // The list is about to be replaced: drop a check of a row from it.
        cancelValidation()
        
        os_log(.info, log: logger, "🔍 Starting LMS server discovery")
        
        isDiscovering = true
        discoveredServers.removeAll()
        beginSearch()
    }
    
    /// Stop discovery and close its socket. Servers found so far stay listed. Call on the main thread.
    func stopDiscovery() {
        cancelValidation()
        endSearch()
    }

    /// Drops a pending `validateServer`: its completion is not called. Main thread.
    func cancelValidation() {
        validationTask?.cancel()
        validationTask = nil
        validatingServerID = nil
    }
    
    enum ServerValidation: Equatable {
        /// Answered the JSON-RPC `version` query like LMS.
        case lms
        /// HTTP 401: LMS with password protection on (Settings › Advanced ›
        /// Security). A real server, but the user has to sign in.
        case needsSignIn
        case notLMS
    }

    /// Classifies the reply to the JSON-RPC `version ?` query. Only a 2xx
    /// with `{"result": {"_version": "…"}}` is LMS; a 401 is LMS asking for
    /// a login (same rule as tvOS `ServerSetup.needsSignIn`). Anything else
    /// (another web server on that port, an error page, no reply) is not.
    static func classifyValidation(statusCode: Int?, data: Data?) -> ServerValidation {
        guard let statusCode else { return .notLMS }
        if statusCode == 401 { return .needsSignIn }
        guard (200...299).contains(statusCode), let data,
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = reply["result"] as? [String: Any],
              let version = result["_version"] as? String, !version.isEmpty else { return .notLMS }
        return .lms
    }

    /// Validate a server is actually LMS. Call on the main thread. One check
    /// at a time: a new call, `cancelValidation` or `stopDiscovery` drops the
    /// pending one without calling its completion.
    func validateServer(_ server: DiscoveredServer, completion: @escaping (ServerValidation) -> Void) {
        cancelValidation()
        guard let url = URL(string: "http://\(server.host):\(server.port)/jsonrpc.js") else {
            completion(.notLMS)
            return
        }
        
        let jsonRPC: [String: Any] = [
            "id": 1,
            "method": "slim.request", 
            "params": ["", ["version", "?"]]
        ]
        
        guard let jsonData = try? JSONSerialization.data(withJSONObject: jsonRPC) else {
            completion(.notLMS)
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonData
        request.timeoutInterval = 3.0
        
        validatingServerID = server.id
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let statusCode = error == nil ? (response as? HTTPURLResponse)?.statusCode : nil
            let validation = Self.classifyValidation(statusCode: statusCode, data: data)
            DispatchQueue.main.async {
                guard let self, self.validatingServerID == server.id else { return }
                self.validatingServerID = nil
                self.validationTask = nil
                completion(validation)
            }
        }
        validationTask = task
        task.resume()
    }
    
    // MARK: - Private Discovery Implementation
    
    private func beginSearch() {
        searchID += 1
        searchStarted = .now()

        // Create UDP socket
        let socket = socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else {
            os_log(.error, log: logger, "❌ Failed to create UDP socket")
            endSearch()
            return
        }
        
        // Enable broadcast
        var broadcast: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))
        
        // Bind socket to local address (required for broadcast)
        var localAddr = sockaddr_in()
        localAddr.sin_family = sa_family_t(AF_INET)
        localAddr.sin_port = 0 // Let system choose port
        localAddr.sin_addr.s_addr = INADDR_ANY
        
        let bindResult = withUnsafePointer(to: &localAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(socket, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        
        guard bindResult == 0 else {
            os_log(.error, log: logger, "❌ Failed to bind socket")
            close(socket)
            endSearch()
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        source.setEventHandler { [weak self] in self?.receiveReply(on: socket) }
        source.setCancelHandler { close(socket) }
        socketSource = source
        source.resume()
        
        // Compute broadcast addresses from actual network interfaces
        let targets = self.targets ?? getLocalBroadcastAddresses()

        guard sendRequest(on: socket, to: targets) else {
            // Nothing could be sent (no network): don't keep the user waiting.
            endSearch()
            return
        }
        for time in Self.sendTimes.dropFirst() {
            afterDelay(time) { $0.sendRequest(on: socket, to: targets) }
        }
        afterDelay(Self.maxListenTime) { $0.endSearch() }
    }

    /// Runs `action` on the main thread unless this search has ended by then.
    private func afterDelay(_ delay: TimeInterval, _ action: @escaping (ServerDiscoveryManager) -> Void) {
        let id = searchID
        DispatchQueue.main.asyncAfter(deadline: .now() + delay * pace) { [weak self] in
            guard let self, self.searchID == id else { return }
            action(self)
        }
    }

    private func endSearch() {
        searchID += 1
        socketSource?.cancel()
        socketSource = nil
        guard isDiscovering else { return }
        isDiscovering = false
        os_log(.info, log: logger, "🎯 Discovery ended: Found %d servers", discoveredServers.count)
    }

    /// Asks every target at once. False if not one packet could be sent.
    @discardableResult
    private func sendRequest(on socket: Int32, to targets: [String]) -> Bool {
        // Use the standard LMS discovery message: "eNAME\0JSON\0"
        let discoveryData = Data("eNAME\0JSON\0".utf8)
        var sent = false

        for target in targets {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, target, &addr.sin_addr) == 1 else { continue }
        
            let sendResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    discoveryData.withUnsafeBytes { bytes in
                        sendto(socket, bytes.baseAddress, bytes.count, MSG_DONTWAIT, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            
            if sendResult > 0 {
                sent = true
                os_log(.info, log: logger, "📡 Sent LMS discovery packet to %{public}s:%d", target, Int(port))
            } else {
                os_log(.error, log: logger, "❌ Discovery packet to %{public}s not sent: errno %d", target, errno)
            }
        }
        return sent
    }

    /// One waiting packet; called again while more are waiting.
    private func receiveReply(on socket: Int32) {
        var responseBuffer = [UInt8](repeating: 0, count: 1024)
        var senderAddr = sockaddr_in()
        var senderAddrLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        let bytesReceived = withUnsafeMutablePointer(to: &senderAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                recvfrom(socket, &responseBuffer, responseBuffer.count, MSG_DONTWAIT, sockPtr, &senderAddrLen)
            }
        }

        guard bytesReceived >= 0 else {
            let error = errno
            if error != EAGAIN && error != EINTR {
                // iOS closes sockets of a suspended app: this one stays dead.
                os_log(.error, log: logger, "❌ Discovery socket failed: errno %d", error)
                endSearch()
            }
            return
        }

        let responseData = Data(responseBuffer.prefix(bytesReceived))

        // Validate response starts with 'E' (like C implementation)
        guard responseData.first == 0x45 else {
            os_log(.debug, log: logger, "📡 Invalid response packet (doesn't start with 'E')")
            return
        }

        // Get sender IP
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafePointer(to: &senderAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getnameinfo(sockPtr, senderAddrLen, &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard result == 0 else { return }

        let serverIP = String(cString: hostBuffer)
        // A server answers every request that reaches it: list it once.
        guard let server = parseLMSResponse(responseData, serverIP: serverIP),
              !discoveredServers.contains(where: { $0.host == server.host && $0.port == server.port }) else { return }

        os_log(.info, log: logger, "✅ Found LMS server: %{public}s at %{public}s", server.name, serverIP)
        if discoveredServers.isEmpty {
            // Found one: end at the normal time, but leave others a second to answer too.
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - searchStarted.uptimeNanoseconds) / 1e9 / pace
            afterDelay(max(Self.listenTime - elapsed, 1)) { $0.endSearch() }
        }
        discoveredServers.append(server)
    }
    
    /// Enumerate local network interfaces and return their IPv4 broadcast addresses.
    /// Filters to Wi-Fi (en*) and bridge interfaces only — skips cellular (pdp_ip*),
    /// AirDrop (awdl0), and hotspot AP (ap1). Falls back to 255.255.255.255 if no
    /// interfaces are found. Global broadcast is always appended as a last resort.
    private func getLocalBroadcastAddresses() -> [String] {
        var addresses: [String] = []
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let firstAddr = ifaddrsPtr else {
            os_log(.info, log: logger, "🔍 getifaddrs() failed, using global broadcast only")
            return ["255.255.255.255"]
        }
        defer { freeifaddrs(ifaddrsPtr) }

        var ptr = firstAddr
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)

            // Guard ifa_addr before dereferencing sa_family
            if let addr = ptr.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_UP != 0,
               flags & IFF_BROADCAST != 0,
               flags & IFF_LOOPBACK == 0 {

                // Only Wi-Fi (en*) and bridge interfaces — skip cellular, AirDrop, hotspot AP
                let name = String(cString: ptr.pointee.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge"),
                   let broadcastAddr = ptr.pointee.ifa_dstaddr {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(broadcastAddr, socklen_t(MemoryLayout<sockaddr_in>.size),
                                  &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let addrStr = String(cString: hostname)
                        if !addresses.contains(addrStr) {
                            addresses.append(addrStr)
                            os_log(.info, log: self.logger, "🔍 Found broadcast address %{public}s on interface %{public}s", addrStr, name)
                        }
                    }
                }
            }

            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }

        // Always include global broadcast as fallback
        if !addresses.contains("255.255.255.255") {
            addresses.append("255.255.255.255")
        }

        os_log(.info, log: logger, "🔍 Discovery targets: %{public}@", addresses.joined(separator: ", "))
        return addresses
    }

    private func parseLMSResponse(_ data: Data, serverIP: String) -> DiscoveredServer? {
        // Parse LMS discovery response format: 'E' + TAG + length + data
        // Skip the 'E' prefix (already validated)
        var offset = 1
        var serverName: String?
        var webPort: Int?
        
        while offset < data.count - 5 {
            // Extract 4-byte tag
            guard offset + 4 <= data.count else { break }
            let tagData = data.subdata(in: offset..<offset+4)
            guard let tag = String(data: tagData, encoding: .ascii) else {
                break
            }
            
            offset += 4
            
            // Extract length byte
            guard offset < data.count else { break }
            let length = Int(data[offset])
            offset += 1
            
            // Extract data
            guard offset + length <= data.count else { break }
            let valueData = data.subdata(in: offset..<offset+length)
            
            os_log(.debug, log: logger, "📡 Parsed tag: %{public}s, length: %d", tag, length)
            
            switch tag {
            case "NAME":
                serverName = String(data: valueData, encoding: .utf8)
                os_log(.debug, log: logger, "📡 Found server name: %{public}s", serverName ?? "nil")
            case "JSON":
                if let portString = String(data: valueData, encoding: .utf8) {
                    webPort = Int(portString)
                    os_log(.debug, log: logger, "📡 Found JSON port: %{public}s", portString)
                }
            default:
                os_log(.debug, log: logger, "📡 Unknown tag: %{public}s", tag)
            }
            
            offset += length
        }
        
        guard let name = serverName, let port = webPort else {
            os_log(.error, log: logger, "❌ Failed to parse server response - name: %{public}s, port: %{public}@", 
                   serverName ?? "nil", webPort?.description ?? "nil")
            return nil
        }
        
        return DiscoveredServer(
            name: name, 
            host: serverIP, 
            port: port
        )
    }
}