import Foundation
import Testing
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// LMS answered volume 50 (gain 3840); what an offline Play may be heard at
/// after the audg frames LMS sent since (Slim/Player/Player.pm: volume, fade_volume, mute).
struct ListenerVolumeTests {
    private static let fade: [UInt32] = [2304, 1538, 973, 275, 70, 18, 0]

    private func offlineGain(_ frames: [UInt32], paused: Bool, then later: [UInt32] = []) -> UInt32 {
        var volume = ListenerVolume(source: "", volume: 50)
        frames.forEach { volume.received(Float($0) / 65536) }
        if paused { volume.serverPaused() }
        later.forEach { volume.received(Float($0) / 65536) }
        return UInt32(volume.offlineGain * 65536)
    }

    /// The gains a real LMS sent us at these volumes.
    @Test(arguments: [(10.0, 72), (25, 926), (50, 3840), (75, 15872), (100, 65536), (0, 0), (-50, 0)] as [(Double, Float)])
    func isTheGainLMSSends(volume: Double, gain: Float) {
        #expect(ListenerVolume.gain(volume: volume) * 65536 == gain)
    }

    @Test func thePauseFadeIsNotAVolume() {
        #expect(offlineGain([], paused: false) == 3840)
        #expect(offlineGain([3840] + Self.fade, paused: true) == 3840)
        #expect(offlineGain([3841, 3840, 3840] + Self.fade, paused: true) == 3840, "a rounding off, and sent again")
        #expect(offlineGain(Self.fade, paused: true) == 3840)
    }

    @Test func anythingElseSinceTheAnswerMakesItTheLowerOne() {
        #expect(offlineGain([973, 973, 973] + Self.fade.suffix(4), paused: true) == 0, "turned down just before the pause")
        #expect(offlineGain([65536, 65536, 3840] + Self.fade, paused: true) == 0, "turned up just before the pause")
        #expect(offlineGain([3840] + Self.fade + [0, 0], paused: true) == 0, "muted")
        #expect(offlineGain([3840] + Self.fade + [0, 0], paused: false) == 0, "muted, not paused")
        #expect(offlineGain([3840, 2304], paused: false) == 2304, "a fade cut short")
        #expect(offlineGain([3840] + Self.fade, paused: true, then: [973]) == 973, "turned down while paused")
        #expect(offlineGain([3840] + Self.fade, paused: true, then: [0]) == 0, "set to 0 while paused")
        #expect(offlineGain([3840] + Self.fade, paused: true, then: [65536]) == 3840, "turned up while paused")
    }
}
