import XCTest
import MediaPlayer
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// Next and Previous on the lock screen, in CarPlay and on a headset work at
/// both ends of the queue (LMS wraps around), so a track's status must not
/// grey them out there. LMS answers `playlist_cur_index` as text or a number.
final class QueueEndButtonsTests: XCTestCase {

    private let settings = SettingsManager.shared
    private let commands = MPRemoteCommandCenter.shared()
    private var saved: (host: String, web: Int, https: Bool, active: SettingsManager.ServerType)!
    private var web: WebServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        if AudioManager.shared.slimClient == nil {
            AudioManager.shared.setSlimClient(SlimProtoCoordinator(audioManager: AudioManager.shared))
        }
        AudioManager.shared.slimClient?.endSessionForReset()   // whatever the host was doing
        saved = (settings.serverHost, settings.serverWebPort, settings.serverWebUseHTTPS, settings.currentActiveServer)
        web = try WebServer()
        settings.currentActiveServer = .primary
        settings.serverHost = "127.0.0.1"
        settings.serverWebPort = web.port
        settings.serverWebUseHTTPS = false
    }

    override func tearDown() {
        AudioManager.shared.slimClient?.endSessionForReset()
        web?.stop()
        if let saved {
            settings.serverHost = saved.host
            settings.serverWebPort = saved.web
            settings.serverWebUseHTTPS = saved.https
            settings.currentActiveServer = saved.active
        }
        super.tearDown()
    }

    /// Applies one status reply the way a track start does.
    private func applyStatus(index: String, tracks: Int, title: String) throws {
        web.respond { body in
            guard body.contains(#""status""#) else { return nil }
            return (200, #"{"result":{"mode":"play","time":1,"duration":20,"playlist_cur_index":\#(index),"playlist_tracks":\#(tracks),"playlist repeat":2,"playlist_loop":[{"title":"\#(title)","duration":20}]}}"#)
        }
        let coordinator = try XCTUnwrap(AudioManager.shared.slimClient)
        coordinator.didResumeStream()
        let deadline = Date().addingTimeInterval(10)
        while MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String != title {
            guard Date() < deadline else { return XCTFail("the status was not applied") }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    func testBothButtonsStayUsableAtTheEndsOfTheQueue() throws {
        commands.nextTrackCommand.isEnabled = true
        commands.previousTrackCommand.isEnabled = true
        for (index, tracks) in [("0", 3), ("2", 3), (#""2""#, 3), ("0", 1)] {
            try applyStatus(index: index, tracks: tracks, title: "Track \(index.filter(\.isNumber)) of \(tracks) \(UUID().uuidString)")
            XCTAssertTrue(commands.nextTrackCommand.isEnabled, "Next at index \(index) of \(tracks)")
            XCTAssertTrue(commands.previousTrackCommand.isEnabled, "Previous at index \(index) of \(tracks)")
        }
    }
}
