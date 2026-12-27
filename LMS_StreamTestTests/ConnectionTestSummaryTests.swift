import Testing
@testable import LMS_StreamTest

struct ConnectionTestSummaryTests {
    /// The primary failed the test, the backup passed. Nothing switched servers.
    @Test(arguments: [true, false])
    func thePrimaryIsStillInUseWhileItIsTheActiveServer(automaticFailover: Bool) {
        let text = ConnectionTestSheet.backupStatus(primaryIsActive: true, automaticFailover: automaticFailover)
        #expect(text.contains("still uses the primary"))
        #expect(text.contains("Automatic Failover is off") == !automaticFailover)
    }

    @Test func aSwitchIsPromisedOnlyWithAutomaticFailoverOn() {
        #expect(ConnectionTestSheet.bothReachable(automaticFailover: true).contains("LyrPlay switches"))
        #expect(!ConnectionTestSheet.bothReachable(automaticFailover: false).contains("LyrPlay switches"))
    }
}
