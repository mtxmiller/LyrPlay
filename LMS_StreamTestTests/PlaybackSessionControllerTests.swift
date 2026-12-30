import XCTest
import MediaPlayer
import ObjectiveC
@testable import LMS_StreamTest

final class PlaybackSessionControllerTests: XCTestCase {
    private var fakeAudioSession: FakeAudioSession!
    private var fakeSlimProto: FakeSlimProtoCoordinator!
    private var fakePlaybackController: FakePlaybackController!
    private var notificationCenter: NotificationCenter!
    private var controller: PlaybackSessionController!

    override func setUp() {
        super.setUp()
        fakeAudioSession = FakeAudioSession()
        fakeSlimProto = FakeSlimProtoCoordinator()
        fakePlaybackController = FakePlaybackController()
        notificationCenter = NotificationCenter()
        controller = PlaybackSessionController(
            audioSession: fakeAudioSession,
            notificationCenter: notificationCenter,
            commandCenter: MPRemoteCommandCenter.shared()
        )

        controller.configure(audioManager: fakePlaybackController) { [weak self] in
            self?.fakeSlimProto
        }
    }

    override func tearDown() {
        controller = nil
        notificationCenter = nil
        fakePlaybackController = nil
        fakeSlimProto = nil
        fakeAudioSession = nil
        super.tearDown()
    }

    // NOTE: These exercise the CURRENT design — BASS auto-manages the AVAudioSession, so the
    // controller drives playback through SlimProto server commands (sendLockScreenCommand),
    // NOT local playbackController.pause()/play() or session setActive(). The earlier versions
    // asserted the pre-BASS-migration behavior and failed on every runtime (misfiled as an
    // "iOS 26 simulator" issue in bd LMS_StreamTest-u91).

    /// GH #232: what the Mac's play/pause key sends. The coordinator decides
    /// between play and pause.
    func testToggleIsLeftToTheCoordinatorOncePerPress() {
        XCTAssertEqual(controller.handleRemoteCommand(.toggle), .success)
        XCTAssertEqual(controller.handleRemoteCommand(.toggle), .success)
        let sent = expectation(description: "main queue ran")
        DispatchQueue.main.async { sent.fulfill() }
        wait(for: [sent], timeout: 2)
        XCTAssertEqual(fakeSlimProto.commandsSent, ["toggle", "toggle"])
    }

    /// Only on a Mac, so the car, headsets and the lock screen keep sending play and pause.
    func testToggleIsRegisteredOnlyOnAMac() {
        let center = MPRemoteCommandCenter.shared()
        for mac in [false, true] {
            center.togglePlayPauseCommand.isEnabled = false
            let controller = PlaybackSessionController(audioSession: fakeAudioSession, notificationCenter: notificationCenter,
                                                       commandCenter: center, runsOnMac: mac)
            controller.refreshRemoteCommandCenter()
            let deadline = Date().addingTimeInterval(mac ? 5 : 1)
            while !center.togglePlayPauseCommand.isEnabled, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(center.togglePlayPauseCommand.isEnabled, mac)
        }
    }

    func testInterruptionPausesThenResumesViaServerCommands() {
        fakePlaybackController.isPlayingStub = true

        // Interruption begins while playing → server "pause".
        notificationCenter.post(name: AVAudioSession.interruptionNotification,
                                object: nil,
                                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])

        // Interruption ends (auto-resume case) → server "play", sent ~0.2s later.
        notificationCenter.post(name: AVAudioSession.interruptionNotification,
                                object: nil,
                                userInfo: [
                                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
                                ])

        let exp = expectation(description: "server pause then play")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            XCTAssertEqual(self.fakeSlimProto.commandsSent, ["pause", "play"])
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.5)
    }

    func testOtherAudioInterruptionPausesButDoesNotAutoResume() {
        // An interruption classified as "other audio" (WasSuspended) must pause but NOT
        // auto-resume when it ends — we don't fight another audio app for the session.
        fakePlaybackController.isPlayingStub = true

        notificationCenter.post(name: AVAudioSession.interruptionNotification,
                                object: nil,
                                userInfo: [
                                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                                    AVAudioSessionInterruptionWasSuspendedKey: true  // → classified as .otherAudio
                                ])

        notificationCenter.post(name: AVAudioSession.interruptionNotification,
                                object: nil,
                                userInfo: [
                                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
                                ])

        let exp = expectation(description: "server pause, no resume")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            XCTAssertEqual(self.fakeSlimProto.commandsSent, ["pause"])  // no "play"
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.5)
    }

    func testDeviceDisconnectWhilePlayingPausesServer() {
        // CarPlay connect: marks the route active and issues no playback commands.
        fakeAudioSession.currentOutputsStub = [.carAudio]
        notificationCenter.post(name: AVAudioSession.routeChangeNotification,
                                object: nil,
                                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue])
        XCTAssertEqual(fakeSlimProto.commandsSent, [], "connect must not issue playback commands")

        // Output device goes away while playing → server "pause" (BASS handles route teardown;
        // there is no local pause()/setActive here).
        fakePlaybackController.isPlayingStub = true
        fakeAudioSession.currentOutputsStub = [.builtInSpeaker]
        notificationCenter.post(name: AVAudioSession.routeChangeNotification,
                                object: nil,
                                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])

        let exp = expectation(description: "server pause on disconnect")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            XCTAssertEqual(self.fakeSlimProto.commandsSent, ["pause"])
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.0)
    }

    /// Leaving the car: the app stays awake until the pause is confirmed (or
    /// given up), and iOS gets its task back once.
    func testTheCarPlayDisconnectTaskLastsUntilThePauseIsDone() throws {
        try BackgroundTaskRecorder.recording { tasks in
            leaveTheCar()
            pass(0.3)
            let task = try XCTUnwrap(tasks.begun["CarPlayDisconnect"])
            XCTAssertEqual(tasks.ended, [], "ended while the pause was still being confirmed")

            fakeSlimProto.pauseCompletion?(true)
            pass(0.1)
            XCTAssertEqual(tasks.ended, [task.id])
        }
    }

    func testAnExpiredTaskIsEndedOnce() throws {
        try BackgroundTaskRecorder.recording { tasks in
            leaveTheCar()
            pass(0.3)
            let task = try XCTUnwrap(tasks.begun["CarPlayDisconnect"])
            task.expire?()
            XCTAssertEqual(tasks.ended, [task.id], "iOS kills an app that has not ended the task when this returns")

            fakeSlimProto.pauseCompletion?(false)
            pass(0.1)
            XCTAssertEqual(tasks.ended, [task.id])
        }
    }

    /// The call goes on over the phone; its end must not start the music there.
    func testLeavingTheCarDuringACallDropsTheResume() {
        fakePlaybackController.isPlayingStub = true
        fakeAudioSession.currentOutputsStub = [.carAudio]
        postRouteChange(.newDeviceAvailable)
        pass(0.7)
        postInterruption(.began)
        fakePlaybackController.isPlayingStub = false
        fakeAudioSession.currentOutputsStub = [.builtInReceiver]
        postRouteChange(.oldDeviceUnavailable)
        pass(0.3)
        postInterruption(.ended)
        fakeAudioSession.currentOutputsStub = [.builtInSpeaker]
        postRouteChange(.categoryChange)
        pass(1)
        XCTAssertFalse(fakeSlimProto.commandsSent.contains("play"), "\(fakeSlimProto.commandsSent)")
    }

    func testACallThatEndsInTheCarResumes() {
        fakePlaybackController.isPlayingStub = true
        fakeAudioSession.currentOutputsStub = [.carAudio]
        postRouteChange(.newDeviceAvailable)
        pass(0.7)
        postInterruption(.began)
        fakePlaybackController.isPlayingStub = false
        postRouteChange(.categoryChange)
        pass(0.3)
        postInterruption(.ended)
        pass(0.5)
        XCTAssertEqual(fakeSlimProto.commandsSent, ["pause", "play"])
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType) {
        notificationCenter.post(name: AVAudioSession.interruptionNotification, object: nil,
                                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    private func leaveTheCar() {
        fakeSlimProto.holdsPauseCompletion = true
        fakeAudioSession.currentOutputsStub = [.carAudio]
        postRouteChange(.newDeviceAvailable)
        pass(0.7)   // two CarPlay events within 0.6 s count as one
        fakeAudioSession.currentOutputsStub = [.builtInSpeaker]
        postRouteChange(.oldDeviceUnavailable)
    }

    private func postRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        notificationCenter.post(name: AVAudioSession.routeChangeNotification, object: nil,
                                userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
    }

    private func pass(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Nothing is pressed on the lock screen here: playback starts and stops
    /// on its own, as it does from Material.
    func testTheScreenStaysAwakeWhilePlaybackRunsWhoeverStartedIt() {
        let settings = SettingsManager.shared
        let keepScreenAwake = settings.keepScreenAwake
        PlaybackSessionController.shared.configure(audioManager: fakePlaybackController) { nil }
        defer {
            settings.keepScreenAwake = keepScreenAwake
            PlaybackSessionController.shared.configure(audioManager: AudioManager.shared) { AudioManager.shared.slimClient }
            UIApplication.shared.isIdleTimerDisabled = false
        }
        settings.keepScreenAwake = true
        UIApplication.shared.isIdleTimerDisabled = false

        fakePlaybackController.isPlayingStub = true
        pass(1.5)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        fakePlaybackController.isPlayingStub = false
        pass(1.5)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    func testMediaServicesLostAndResetForwardToCoordinator() {
        // bd 27ye: the reset used to be log-only; BASS must be re-initialized.
        notificationCenter.post(name: AVAudioSession.mediaServicesWereLostNotification, object: nil)
        notificationCenter.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        XCTAssertEqual(fakeSlimProto.mediaServicesEvents, ["lost", "reset"])
        XCTAssertEqual(fakeSlimProto.commandsSent, [], "no playback commands from the controller itself")
    }
}

// MARK: - Background tasks

/// Stands in for UIApplication's background tasks while `body` runs.
private final class BackgroundTaskRecorder {
    struct Task { let id: Int; let expire: (() -> Void)? }
    private(set) var begun: [String: Task] = [:]
    private(set) var ended: [Int] = []

    static func recording(_ body: (BackgroundTaskRecorder) throws -> Void) rethrows {
        let recorder = BackgroundTaskRecorder()
        let begin: @convention(block) (UIApplication, NSString?, (() -> Void)?) -> Int = { _, name, expire in
            let id = 1000 + recorder.begun.count
            recorder.begun[name as String? ?? ""] = Task(id: id, expire: expire)
            return id
        }
        // (Tasks other parts of the app began before are not the recorder's.)
        let end: @convention(block) (UIApplication, Int) -> Void = { _, id in
            if recorder.begun["CarPlayDisconnect"]?.id == id { recorder.ended.append(id) }
        }
        let methods = [("beginBackgroundTaskWithName:expirationHandler:", imp_implementationWithBlock(begin)),
                       ("endBackgroundTask:", imp_implementationWithBlock(end))]
            .map { (class_getInstanceMethod(UIApplication.self, NSSelectorFromString($0.0))!, $0.1) }
        let originals = methods.map { method_setImplementation($0.0, $0.1) }
        defer { zip(methods, originals).forEach { method_setImplementation($0.0, $1) } }
        try body(recorder)
    }
}

// MARK: - Fakes
private final class FakeAudioSession: AudioSessionManaging {
    var currentOutputsStub: [AVAudioSession.Port] = [.builtInSpeaker]
    var otherAudioIsPlayingStub: Bool = false

    var currentOutputs: [AVAudioSession.Port] { currentOutputsStub }

    var otherAudioIsPlaying: Bool { otherAudioIsPlayingStub }
}

private final class FakeSlimProtoCoordinator: SlimProtoControlling {
    var commandsSent: [String] = []

    func sendLockScreenCommand(_ command: String) {
        commandsSent.append(command)
    }

    func toggleLockScreenPlayPause() {
        commandsSent.append("toggle")
    }

    func toggleShuffleMode(completion: ((Int) -> Void)?) {
        completion?(0)
    }

    var holdsPauseCompletion = false
    var pauseCompletion: ((Bool) -> Void)?
    func sendPauseWithConfirmation(maxRetries: Int, completion: ((Bool) -> Void)?) {
        if holdsPauseCompletion { pauseCompletion = completion } else { completion?(true) }
    }

    var interruptionsReported: [Bool] = []
    func outageHoldInterruptionBegan(isSiri: Bool) {
        interruptionsReported.append(isSiri)
    }

    var mediaServicesEvents: [String] = []
    func mediaServicesWereLost() {
        mediaServicesEvents.append("lost")
    }
    func mediaServicesWereReset() {
        mediaServicesEvents.append("reset")
    }
}

private final class FakePlaybackController: AudioPlaybackControlling {
    var isPlayingStub = false

    var isPlaying: Bool { isPlayingStub }
}
