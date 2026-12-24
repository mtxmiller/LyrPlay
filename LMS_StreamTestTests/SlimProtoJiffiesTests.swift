import XCTest
@testable import LMS_StreamTest

/// Locks in the fix for bd LMS_StreamTest-7a8: jiffies (system uptime in ms,
/// sent in every STAT packet) must wrap at UInt32.max like squeezelite's
/// gettime_ms. The old `UInt32(uptime * 1000)` conversion trapped once device
/// uptime exceeded ~49.7 days, crashing the app on every STAT send — 21 of 26
/// App Store crash logs in 1.7.6–1.7.8 were this one bug.
final class SlimProtoJiffiesTests: XCTestCase {

    func testNormalUptime_convertsToMilliseconds() {
        XCTAssertEqual(SlimProtoClient.jiffies(uptimeSeconds: 0), 0)
        XCTAssertEqual(SlimProtoClient.jiffies(uptimeSeconds: 1.5), 1500)
        // 10 days
        XCTAssertEqual(SlimProtoClient.jiffies(uptimeSeconds: 864_000), 864_000_000)
    }

    func testUptimeBeyond49Days_wrapsInsteadOfTrapping() {
        // 60 days of uptime = 5_184_000_000 ms, past UInt32.max (4_294_967_295).
        // The old code trapped here (Swift runtime failure: Double value cannot
        // be converted to UInt32); the fix wraps modulo 2^32.
        let sixtyDays: TimeInterval = 60 * 24 * 60 * 60
        let expected = UInt32(UInt64(sixtyDays * 1000) % (UInt64(UInt32.max) + 1))
        XCTAssertEqual(SlimProtoClient.jiffies(uptimeSeconds: sixtyDays), expected)
    }

    func testUptimeExactlyAtWrapBoundary_wrapsToZero() {
        let boundarySeconds = (Double(UInt32.max) + 1) / 1000.0
        XCTAssertEqual(SlimProtoClient.jiffies(uptimeSeconds: boundarySeconds), 0)
    }

    func testVeryLongUptime_stillDoesNotTrap() {
        // A year of uptime — absurd but must not crash.
        let oneYear: TimeInterval = 365 * 24 * 60 * 60
        _ = SlimProtoClient.jiffies(uptimeSeconds: oneYear)
    }

    // MARK: - Incoming start-at time (strm 'u'), bd LMS_StreamTest-92bz.7
    //
    // LMS sends the synchronized start time in the same wrapping 32-bit clock.
    // It used to be compared with unwrapped uptime, so past ~49.7 days of
    // uptime every target looked overdue and the player started early.

    private let oneDay: TimeInterval = 24 * 60 * 60
    private let wrapMs = Int64(UInt32.max) + 1
    private let wrapSeconds = (Double(UInt32.max) + 1) / 1000.0

    /// Uptime half a millisecond past `ms`, so truncation to ms is unambiguous.
    private func uptime(ms: Int64) -> TimeInterval {
        return (Double(ms) + 0.5) / 1000.0
    }

    /// What the start timers do: start once uptime reaches the deadline.
    private func isDue(target: UInt32, uptime: TimeInterval) -> Bool {
        return uptime >= SlimProtoClient.syncStartDeadline(targetJiffies: target, uptimeSeconds: uptime)
    }

    private func target(msAhead: Int64, ofUptime uptime: TimeInterval) -> UInt32 {
        return UInt32(truncatingIfNeeded: Int64(uptime * 1000) + msAhead)
    }

    func testJiffiesUntil_isSignedAndWrapSafe() {
        XCTAssertEqual(SlimProtoClient.jiffiesUntil(1500, now: 1000), 500)
        XCTAssertEqual(SlimProtoClient.jiffiesUntil(1000, now: 1500), -500)
        XCTAssertEqual(SlimProtoClient.jiffiesUntil(1000, now: 1000), 0)
        // Target just after the wrap, now just before it.
        XCTAssertEqual(SlimProtoClient.jiffiesUntil(300, now: UInt32.max - 199), 500)
        XCTAssertEqual(SlimProtoClient.jiffiesUntil(UInt32.max - 199, now: 300), -500)
    }

    func testTarget500msAhead_dayOne_notYetDue() {
        let uptime = oneDay + 0.25
        let startAt = target(msAhead: 500, ofUptime: uptime)
        let deadline = SlimProtoClient.syncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime)

        XCTAssertFalse(isDue(target: startAt, uptime: uptime))
        XCTAssertEqual(deadline, uptime + 0.5, accuracy: 0.0001)
        // Below the wrap the deadline is exactly what the old conversion gave.
        XCTAssertEqual(deadline, TimeInterval(startAt) / 1000.0)
        // ...and it comes due when the clock gets there.
        XCTAssertFalse(uptime + 0.4 >= deadline)
        XCTAssertTrue(uptime + 0.5 >= deadline)
    }

    func testTarget500msAhead_daySixty_notYetDue() {
        let uptime = 60 * oneDay + 0.25
        let startAt = target(msAhead: 500, ofUptime: uptime)
        let deadline = SlimProtoClient.syncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime)

        // The old comparison: unwrapped uptime against the wrapped target.
        XCTAssertTrue(uptime >= TimeInterval(startAt) / 1000.0, "precondition: old logic saw this as overdue")
        XCTAssertFalse(isDue(target: startAt, uptime: uptime))
        XCTAssertEqual(deadline, uptime + 0.5, accuracy: 0.0001)
        XCTAssertFalse(uptime + 0.4 >= deadline)
        XCTAssertTrue(uptime + 0.5 >= deadline)
    }

    func testOverdueTarget_isDue() {
        for uptime in [oneDay, 60 * oneDay] {
            XCTAssertTrue(isDue(target: target(msAhead: -500, ofUptime: uptime), uptime: uptime))
            XCTAssertTrue(isDue(target: target(msAhead: 0, ofUptime: uptime), uptime: uptime))
        }
    }

    func testTargetAcrossWrap_notYetDue() {
        // 200 ms before the 32-bit wrap; the target lands 300 ms after it.
        let uptime = self.uptime(ms: wrapMs - 200)
        let startAt = target(msAhead: 500, ofUptime: uptime)
        XCTAssertEqual(startAt, 300)

        let deadline = SlimProtoClient.syncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime)
        XCTAssertFalse(isDue(target: startAt, uptime: uptime))
        XCTAssertEqual(deadline, wrapSeconds + 0.3, accuracy: 0.0001)
    }

    func testTargetBeforeWrap_nowAfterWrap_isDue() {
        let uptime = self.uptime(ms: wrapMs + 300)
        XCTAssertTrue(isDue(target: target(msAhead: -500, ofUptime: uptime), uptime: uptime))
    }

    func testZeroTarget_isAnOrdinaryTimeHere() {
        // jiffies == 0 means "unpause now" and is handled before conversion
        // (handleUnpauseCommand). Seen by the conversion it is just a time:
        // long past on day one, 500 ms ahead just before the wrap.
        XCTAssertTrue(isDue(target: 0, uptime: oneDay))
        XCTAssertFalse(isDue(target: 0, uptime: uptime(ms: wrapMs - 500)))
    }

    func testLongStartDelay_keepsItsDeadline() {
        // LMS start delays are prefs (syncStartDelay plus per-player delays):
        // 9000 + 2500 ms is a legitimate start 11.5 s ahead and must be kept.
        let uptimes = [oneDay + 0.25, 60 * oneDay + 0.25, uptime(ms: wrapMs - 200)]
        for uptime in uptimes {
            let startAt = target(msAhead: 11_500, ofUptime: uptime)
            let deadline = SlimProtoClient.syncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime)
            let expected = TimeInterval(Int64(uptime * 1000) + 11_500) / 1000.0

            XCTAssertEqual(deadline, expected)
            XCTAssertFalse(isDue(target: startAt, uptime: uptime))
            XCTAssertFalse(uptime + 11.4 >= deadline)
            XCTAssertTrue(uptime + 11.501 >= deadline)
        }
        // Below the wrap that is exactly the old conversion's value.
        let dayOne = uptimes[0]
        let startAt = target(msAhead: 11_500, ofUptime: dayOne)
        XCTAssertEqual(SlimProtoClient.syncStartDeadline(targetJiffies: startAt, uptimeSeconds: dayOne),
                       TimeInterval(startAt) / 1000.0)
    }

    // MARK: - App-relative clock, bd LMS_StreamTest-92bz.12
    //
    // Jiffies sent to LMS count from an in-app event (the base), not from
    // device boot. The start-at time LMS sends back is in that same clock and
    // must land on the right systemUptime deadline for the start timers.

    /// A device that had been up 12 days when the app read the clock.
    private let base: TimeInterval = 12 * 24 * 60 * 60 + 0.125

    func testAppJiffies_areElapsedSinceBase_notUptime() {
        XCTAssertEqual(SlimProtoClient.appJiffies(uptimeSeconds: base, baseUptime: base), 0)
        XCTAssertEqual(SlimProtoClient.appJiffies(uptimeSeconds: base + 1.5, baseUptime: base), 1500)
        XCTAssertEqual(SlimProtoClient.appJiffies(uptimeSeconds: base + 864_000, baseUptime: base), 864_000_000)
        // Same elapsed time, different device uptime: the same value goes out.
        XCTAssertEqual(SlimProtoClient.appJiffies(uptimeSeconds: 42 + 1.5, baseUptime: 42), 1500)
    }

    func testAppJiffies_wrapAfter49DaysOfRunning() {
        XCTAssertEqual(SlimProtoClient.appJiffies(uptimeSeconds: base + wrapSeconds, baseUptime: base), 0)
        XCTAssertEqual(SlimProtoClient.appJiffies(uptimeSeconds: base + wrapSeconds + 0.3, baseUptime: base), 300)
    }

    func testProcessClock_startsOneSecondIn_andAdvances() {
        // The base sits 1 s before the first read, so no early value is 0
        // (0 in a strm 'u' means "unpause now").
        let first = SlimProtoClient.appJiffies()
        XCTAssertGreaterThanOrEqual(first, 1000)
        XCTAssertLessThan(Double(first), ProcessInfo.processInfo.systemUptime * 1000)
        XCTAssertGreaterThanOrEqual(SlimProtoClient.appJiffies(), first)
    }

    /// LMS's side: a start `msAhead` of the jiffies we report at `uptime`.
    private func appTarget(msAhead: Int64, uptime: TimeInterval) -> UInt32 {
        let now = SlimProtoClient.appJiffies(uptimeSeconds: uptime, baseUptime: base)
        return now &+ UInt32(truncatingIfNeeded: msAhead)
    }

    private func assertRoundTrip(elapsedMs: Int64, msAhead: Int64, file: StaticString = #filePath, line: UInt = #line) {
        // Half a millisecond past the tick, so truncation to ms is unambiguous.
        let uptime = base + (Double(elapsedMs) + 0.5) / 1000.0
        let startAt = appTarget(msAhead: msAhead, uptime: uptime)
        let deadline = SlimProtoClient.appSyncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime, baseUptime: base)
        let expected = base + Double(elapsedMs + msAhead) / 1000.0

        XCTAssertEqual(deadline, expected, accuracy: 0.0001, file: file, line: line)
        // What the start timers do: wait until uptime reaches the deadline.
        XCTAssertEqual(uptime >= deadline, msAhead <= 0, file: file, line: line)
        if msAhead > 100 {
            XCTAssertFalse(uptime + Double(msAhead) / 1000.0 - 0.1 >= deadline, file: file, line: line)
        }
        XCTAssertTrue(uptime + Double(msAhead) / 1000.0 >= deadline, file: file, line: line)
    }

    func testStartAtRoundTrip_justAfterLaunch() {
        assertRoundTrip(elapsedMs: 1000, msAhead: 500)
        assertRoundTrip(elapsedMs: 1000, msAhead: 11_500)
        assertRoundTrip(elapsedMs: 1200, msAhead: -150)
    }

    func testStartAtRoundTrip_afterDaysOfRunning() {
        let tenDaysMs: Int64 = 10 * 24 * 60 * 60 * 1000
        assertRoundTrip(elapsedMs: tenDaysMs, msAhead: 500)
        assertRoundTrip(elapsedMs: tenDaysMs, msAhead: -500)
        // Past the wrap: 60 days of running.
        assertRoundTrip(elapsedMs: 6 * tenDaysMs, msAhead: 500)
        assertRoundTrip(elapsedMs: 6 * tenDaysMs, msAhead: 11_500)
    }

    func testStartAtRoundTrip_acrossTheWrap() {
        // 200 ms before the app clock wraps; the target lands 300 ms after it.
        let uptime = base + (Double(wrapMs - 200) + 0.5) / 1000.0
        XCTAssertEqual(appTarget(msAhead: 500, uptime: uptime), 300)
        assertRoundTrip(elapsedMs: wrapMs - 200, msAhead: 500)
        // Target before the wrap, now after it: overdue.
        assertRoundTrip(elapsedMs: wrapMs + 300, msAhead: -500)
    }

    func testStartAtDeadline_isOffByTheBase_ifReadAsUptime() {
        // The bug this guards: a target in the app clock read on the raw
        // uptime clock is wrong by the uptime at launch.
        let uptime = base + 30.0005
        let startAt = appTarget(msAhead: 500, uptime: uptime)
        let wrong = SlimProtoClient.syncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime)
        let right = SlimProtoClient.appSyncStartDeadline(targetJiffies: startAt, uptimeSeconds: uptime, baseUptime: base)
        XCTAssertEqual(right, uptime + 0.5, accuracy: 0.001)
        XCTAssertNotEqual(wrong, right, accuracy: 1.0)
    }

    // MARK: - The call sites use the app clock (one base for both directions)

    /// STAT body: event(4) crlf(1) mas(2) buffer(4) fullness(4) bytes(8) signal(2), then jiffies.
    private func jiffiesField(_ stat: Data) -> UInt32 {
        return stat.subdata(in: 25..<29).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    func testStatPacket_carriesAppJiffies_notUptime() {
        let client = SlimProtoClient()
        let uptime = base + 12.3455
        for code in ["STMt", "STMp", "STMs"] {
            let sent = jiffiesField(client.statusPayload(code, uptimeSeconds: uptime, baseUptime: base))
            XCTAssertEqual(sent, 12345, code)
            XCTAssertEqual(sent, SlimProtoClient.appJiffies(uptimeSeconds: uptime, baseUptime: base), code)
            XCTAssertNotEqual(sent, SlimProtoClient.jiffies(uptimeSeconds: uptime), code)
        }
    }

    func testStatPacket_asSent_usesTheProcessClock() {
        // No injected clock: what sendStatus puts on the wire.
        let before = SlimProtoClient.appJiffies()
        let sent = jiffiesField(SlimProtoClient().statusPayload("STMt"))
        let after = SlimProtoClient.appJiffies()
        XCTAssertGreaterThanOrEqual(sent, before)
        XCTAssertLessThanOrEqual(sent, after)
    }

    private final class SyncStartRecorder: SlimProtoCommandHandlerDelegate, SlimProtoSyncStartTarget {
        var deadlines: [TimeInterval] = []
        var resumes = 0
        func startAtJiffies(_ deadline: TimeInterval) { deadlines.append(deadline) }
        func didResumeStream() { resumes += 1 }
        func didStartStream(url: String, format: String, startTime: Double, replayGain: Float) {}
        func didStartDirectStream(url: String, format: String, startTime: Double, replayGain: Float, autostart: UInt8) {}
        func didPauseStream() {}
        func didStopStream() {}
        func didReceiveStatusRequest() {}
    }

    func testUnpauseCommand_handsOverTheAppClockDeadline() {
        let handler = SlimProtoCommandHandler()
        let recorder = SyncStartRecorder()
        handler.delegate = recorder

        // 30 s after the base; LMS asks for a start 500 ms ahead of our jiffies.
        let uptime = base + 30.0005
        let startAt = appTarget(msAhead: 500, uptime: uptime)
        handler.handleUnpauseCommand(jiffies: startAt, uptimeSeconds: uptime, baseUptime: base)

        XCTAssertEqual(recorder.deadlines.count, 1)
        XCTAssertEqual(recorder.resumes, 0)
        let deadline = recorder.deadlines.first ?? 0
        XCTAssertEqual(deadline, SlimProtoClient.appSyncStartDeadline(
            targetJiffies: startAt, uptimeSeconds: uptime, baseUptime: base))
        XCTAssertEqual(deadline, uptime + 0.5, accuracy: 0.001)
    }

    func testUnpauseCommand_zeroIsAnImmediateResume() {
        let handler = SlimProtoCommandHandler()
        let recorder = SyncStartRecorder()
        handler.delegate = recorder
        handler.handleUnpauseCommand(jiffies: 0, uptimeSeconds: base + 30, baseUptime: base)
        XCTAssertEqual(recorder.resumes, 1)
        XCTAssertTrue(recorder.deadlines.isEmpty)
    }
}
