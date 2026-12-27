// File: LinkStarvationPolicyTests.swift
// A slow link (cellular, device log 2026-10-24): the user's pause takes effect
// on the phone at once and survives LMS dropping it while buffering; a stream
// that runs dry is reported (STMo) so LMS rebuffers instead of us chopping.
import Testing
@testable import LMS_StreamTest

struct UserPausePolicyTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func playingOrStalledAudioPausesOnThePhone() {
        #expect(UserPausePolicy.pausesLocally(playerState: "Playing"))
        // BASS stalled waiting for data: the listener hears silence and presses pause.
        #expect(UserPausePolicy.pausesLocally(playerState: "Buffering"))
    }

    @Test func alreadyPausedOrNoStreamLeavesTheEngineAlone() {
        #expect(!UserPausePolicy.pausesLocally(playerState: "Paused"))
        #expect(!UserPausePolicy.pausesLocally(playerState: "No Stream"))
        #expect(!UserPausePolicy.pausesLocally(playerState: "Stopped"))
    }

    @Test func unpauseBeforeConfirmationIsHeld() {
        // LMS filled its buffer and resumed: the pause it ignored must be sent again.
        #expect(UserPausePolicy.holdsUnpause(pendingSince: now.addingTimeInterval(-12), now: now, window: 60,
                                             resends: 0, maxResends: 3))
    }

    @Test func unpauseWithNoPendingPauseGoesThrough() {
        #expect(!UserPausePolicy.holdsUnpause(pendingSince: nil, now: now, window: 60, resends: 0, maxResends: 3))
    }

    @Test func staleOrExhaustedPendingPauseGoesThrough() {
        // A pause from long ago must not block a resume made elsewhere.
        #expect(!UserPausePolicy.holdsUnpause(pendingSince: now.addingTimeInterval(-61), now: now, window: 60,
                                              resends: 0, maxResends: 3))
        #expect(!UserPausePolicy.holdsUnpause(pendingSince: now.addingTimeInterval(-5), now: now, window: 60,
                                              resends: 3, maxResends: 3))
    }

    @Test func pollStillPlayingAfterAWhileResends() {
        #expect(UserPausePolicy.resendsOnPoll(pendingSince: now.addingTimeInterval(-5), now: now, serverMode: "play",
                                              minimumAge: 4, resends: 0, maxResends: 3))
    }

    @Test func pollDoesNotResendTooSoonOrWhenPausedOrExhausted() {
        // The first request may still be in flight.
        #expect(!UserPausePolicy.resendsOnPoll(pendingSince: now.addingTimeInterval(-2), now: now, serverMode: "play",
                                               minimumAge: 4, resends: 0, maxResends: 3))
        #expect(!UserPausePolicy.resendsOnPoll(pendingSince: now.addingTimeInterval(-5), now: now, serverMode: "pause",
                                               minimumAge: 4, resends: 0, maxResends: 3))
        #expect(!UserPausePolicy.resendsOnPoll(pendingSince: now.addingTimeInterval(-5), now: now, serverMode: "play",
                                               minimumAge: 4, resends: 3, maxResends: 3))
        #expect(!UserPausePolicy.resendsOnPoll(pendingSince: nil, now: now, serverMode: "play",
                                               minimumAge: 4, resends: 0, maxResends: 3))
    }

    @Test func delayedPauseIsDroppedWhenANewerCommandReplacedIt() {
        let press = UUID()
        // Still the latest press: send.
        #expect(UserPausePolicy.sendsDelayedPause(command: "pause", intentAtPress: press, intentNow: press))
        // Play (clears the intent) or a newer pause came while it waited: drop.
        #expect(!UserPausePolicy.sendsDelayedPause(command: "pause", intentAtPress: press, intentNow: nil))
        #expect(!UserPausePolicy.sendsDelayedPause(command: "pause", intentAtPress: press, intentNow: UUID()))
        // A pause no press started (silent recovery) and other commands go out.
        #expect(UserPausePolicy.sendsDelayedPause(command: "pause", intentAtPress: nil, intentNow: nil))
        #expect(UserPausePolicy.sendsDelayedPause(command: "play", intentAtPress: press, intentNow: nil))
    }
}

struct OutputUnderrunPolicyTests {
    private func reports(state: String = "Buffering", open: Bool = true, complete: Bool = false, copy: Bool = false,
                         deciding: Bool = false, connected: Bool = true, awaiting: Bool = false, soFar: Int = 0) -> Bool {
        OutputUnderrunPolicy.reports(playerState: state, downloadOpen: open, decodeComplete: complete,
                                     playingCopy: copy, deciding: deciding, serverConnected: connected,
                                     awaitingServer: awaiting, reportsSoFar: soFar)
    }

    @Test func starvedServerStreamIsReported() {
        #expect(reports())
    }

    @Test func onlyAnEngineThatWasPlayingCounts() {
        // A trickle of data can have BASS "Playing" again by the time the
        // stall is looked at; paused or stopped, the drain was asked for.
        #expect(reports(state: "Playing"))
        #expect(!reports(state: "Paused"))
        #expect(!reports(state: "Stopped"))
        #expect(!reports(state: "No Stream"))
    }

    @Test func cutDownloadFinishedDecodeAndCopiesAreNotUnderruns() {
        #expect(!reports(open: false))        // the outage path owns a cut download
        #expect(!reports(complete: true))     // drained after the end of the data: STMu's case
        #expect(!reports(copy: true))         // a saved copy plays from disk
        #expect(!reports(deciding: true))     // the strm is still being decided
        #expect(!reports(connected: false))   // nobody to tell
    }

    @Test func oneReportPerStallUntilLMSAnswers() {
        #expect(!reports(awaiting: true))
    }

    @Test func rebuffersPerSongAreBounded() {
        #expect(reports(soFar: OutputUnderrunPolicy.maxReportsPerStream - 1))
        #expect(!reports(soFar: OutputUnderrunPolicy.maxReportsPerStream))
    }

    @Test func pauseRightAfterOurReportIsARebuffer() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(OutputUnderrunPolicy.pauseIsRebuffer(reportedAt: now.addingTimeInterval(-1), now: now))
        #expect(!OutputUnderrunPolicy.pauseIsRebuffer(reportedAt: now.addingTimeInterval(-10), now: now))
        #expect(!OutputUnderrunPolicy.pauseIsRebuffer(reportedAt: nil, now: now))
    }
}

struct DownloadHoldPolicyTests {
    private func holds(holding: Bool = false, state: String = "Playing", open: Bool = true, complete: Bool = false,
                       copy: Bool = false, rebuffering: Bool = false, buffered: Double,
                       capacity: Double = 30) -> Bool {
        DownloadHoldPolicy.holds(holding: holding, playerState: state, downloadOpen: open, decodeComplete: complete,
                                 playingCopy: copy, rebuffering: rebuffering, bufferedSeconds: buffered,
                                 capacitySeconds: capacity)
    }

    /// What the output queue holds at a stereo rate: AudioStreamDecoder's
    /// maxBufferSize (11,520,000 bytes) of 32-bit float samples.
    private func capacity(rate: Int) -> Double { 11_520_000 / Double(rate * 2 * 4) }
    private let rates = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]

    @Test func aStreamBehindHoldsTheDownloads() {
        #expect(holds(buffered: 6))
        // BASS stalled waiting for data: the stream is as far behind as it gets.
        #expect(holds(state: "Buffering", buffered: 0))
    }

    @Test func aHealthyStreamLetsThemRun() {
        #expect(!holds(buffered: 28))
        // Between the marks and not holding: no reason to start.
        #expect(!holds(buffered: 20))
    }

    @Test func aHoldLastsUntilTheQueueIsComfortablyFull() {
        #expect(holds(holding: true, buffered: 20))
        #expect(!holds(holding: true, buffered: 26))
    }

    @Test func lmsRebufferingUsHoldsWhateverTheEngineSays() {
        #expect(holds(state: "Paused", rebuffering: true, buffered: 2))
    }

    @Test func theUsersPauseFreesTheLink() {
        #expect(!holds(state: "Paused", buffered: 2))
        #expect(!holds(holding: true, state: "Paused", buffered: 2))
    }

    @Test func nothingToCompeteWithNeverHolds() {
        #expect(!holds(open: false, buffered: 2))            // the download ended
        #expect(!holds(complete: true, buffered: 2))         // the whole song is decoded
        #expect(!holds(copy: true, buffered: 2))             // a saved copy plays, no stream
        #expect(!holds(holding: true, copy: true, rebuffering: true, buffered: 0))
    }

    // bd 92bz.5: the queue is a fixed number of bytes, 15 s at 96 kHz and
    // 7.5 s at 192 kHz. With fixed 15 s / 25 s marks a hold at 88.2 kHz and
    // above lasted until the song's download ended.

    @Test func theMarksAt44And48kHzAreUnchanged() {
        for rate in [44_100, 48_000] {
            let marks = DownloadHoldPolicy.thresholds(capacitySeconds: capacity(rate: rate))
            #expect(marks.holdBelow == 15)
            #expect(marks.releaseAbove == 25)
        }
    }

    @Test func aFullQueueReleasesTheHoldAtEveryRate() {
        for rate in rates {
            let full = capacity(rate: rate)
            let marks = DownloadHoldPolicy.thresholds(capacitySeconds: full)
            // Reachable with room to spare: the decoder tops the queue up in steps.
            #expect(marks.releaseAbove <= full * 0.9, "\(rate) Hz")
            #expect(!holds(holding: true, buffered: full, capacity: full), "\(rate) Hz")
            // A full queue doesn't start a hold either.
            #expect(!holds(buffered: full, capacity: full), "\(rate) Hz")
        }
    }

    @Test func aStreamBehindStillHoldsAtEveryRate() {
        for rate in rates {
            let full = capacity(rate: rate)
            #expect(holds(buffered: full * 0.25, capacity: full), "\(rate) Hz")
            #expect(holds(state: "Buffering", buffered: 0, capacity: full), "\(rate) Hz")
        }
    }

    @Test func theGapBetweenTheMarksIsKeptAtEveryRate() {
        for rate in rates {
            let full = capacity(rate: rate)
            let marks = DownloadHoldPolicy.thresholds(capacitySeconds: full)
            // A third of the smaller of 30 s and the queue: 10 s at 48 kHz, 2.5 s at 192 kHz.
            #expect(marks.releaseAbove - marks.holdBelow >= min(30, full) / 3 - 0.001, "\(rate) Hz")
            let between = (marks.holdBelow + marks.releaseAbove) / 2
            #expect(!holds(buffered: between, capacity: full), "\(rate) Hz")
            #expect(holds(holding: true, buffered: between, capacity: full), "\(rate) Hz")
        }
    }

    @Test func anUnknownCapacityKeepsTheFixedMarks() {
        let marks = DownloadHoldPolicy.thresholds(capacitySeconds: 0)
        #expect(marks.holdBelow == 15)
        #expect(marks.releaseAbove == 25)
        #expect(holds(buffered: 6, capacity: 0))
    }
}
