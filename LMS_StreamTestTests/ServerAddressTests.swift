import XCTest
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Addresses the user can type or an older version may have stored: no URL can
/// be built with some of them.
///
/// The shared SettingsManager's server address is changed in memory only and
/// put back.
final class ServerAddressTests: XCTestCase {

    private let settings = SettingsManager.shared

    func testAnAddressNoURLCanBeBuiltWithIsRefused() {
        for typed in ["192.168.1.8:9000", "my server", "http://192.168.1.8", "192.168.1.8/", "192.168.1.8/material",
                      "user@192.168.1.8", "host?x", "host:", "[music.local]", "[192.168.1.8]", " ", ""] {
            XCTAssertNil(LMSConnections.host(fromTyped: typed), typed)
        }
    }

    func testAddressesAndHostNamesAreAcceptedAndMakeAURL() {
        for (typed, host) in [(" 192.168.1.8 ", "192.168.1.8"), ("lms.local", "lms.local"), ("MY-NAS", "MY-NAS"),
                              ("my_server", "my_server"), ("fd00::1", "fd00::1"), ("[fd00::1]", "fd00::1")] {
            XCTAssertEqual(LMSConnections.host(fromTyped: typed), host)
            let url = URL(string: LMSConnections.buildURLString(useHTTPS: false, host: host, port: 9000, path: "/"))
            XCTAssertEqual(url?.host, host)
            XCTAssertEqual(url?.port, 9000)
        }
    }

    /// Without the check a port above 65535 crashes on its way to the socket.
    func testAConnectionTestRefusesPortsThatDoNotExist() async throws {
        let web = try WebServer()
        defer { web.stop() }
        for (webPort, slimPort) in [(web.port, 348333), (web.port, 0), (90000, 3483)] {
            let result = await settings.testConnection(host: "127.0.0.1", webPort: webPort, slimProtoPort: slimPort,
                                                       webUseHTTPS: false, allowSelfSignedCert: false, authHeader: nil)
            guard case .invalidHost = result else { return XCTFail("\(webPort)/\(slimPort): \(result)") }
        }
    }

    /// Refused is not "answered, but it is not LMS".
    func testAConnectionTestTellsNoAnswerFromAWrongAnswer() async throws {
        let web = try WebServer()
        defer { web.stop() }
        func test(webPort: Int, https: Bool = false) async -> SettingsManager.ConnectionTestResult {
            await settings.testConnection(host: "127.0.0.1", webPort: webPort, slimProtoPort: 1,
                                          webUseHTTPS: https, allowSelfSignedCert: false, authHeader: nil)
        }
        let refused = await test(webPort: 1)   // nothing listens
        guard case .unreachable = refused else { return XCTFail("\(refused)") }
        for status in [401, 403, 502] {
            web.respond { _ in (status, "{}") }
            let answered = await test(webPort: web.port)
            guard case .webPortFailure(.status(status)) = answered else { return XCTFail("\(answered)") }
        }
        let notTLS = await test(webPort: web.port, https: true)
        guard case .webPortFailure(.tls) = notTLS else { return XCTFail("\(notTLS)") }
        XCTAssertEqual(SettingsManager.WebFailure(.serverCertificateUntrusted), .certificate)
    }

    /// The metadata request after a song change, with an address stored by an
    /// older version: without the check the app crashes.
    @MainActor
    func testAStoredBadAddressDoesNotCrashTheMetadataRequest() async throws {
        let saved = (settings.serverHost, settings.currentActiveServer)
        defer { (settings.serverHost, settings.currentActiveServer) = saved }
        settings.currentActiveServer = .primary
        settings.serverHost = "192.168.1.8:9000"
        let coordinator = AudioManager.shared.slimClient ?? SlimProtoCoordinator(audioManager: AudioManager.shared)
        let before = coordinator.metadataFetchSeq
        coordinator.sendTrackStarted()
        for _ in 0..<50 where coordinator.metadataFetchSeq == before { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertGreaterThan(coordinator.metadataFetchSeq, before, "the request code did not run")
    }
}
