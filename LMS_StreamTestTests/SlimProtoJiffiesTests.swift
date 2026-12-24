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
}
