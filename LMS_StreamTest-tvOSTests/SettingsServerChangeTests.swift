import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// `SettingsServerChange.store` is module-static. Mark the suite serialized so
/// tests don't race on it (Swift Testing parallelizes within a suite by default).
/// Same pattern as `SearchHistoryStoreTests`.
@Suite(.serialized)
struct SettingsServerChangeTests {

    private func makeIsolatedStore() -> (UserDefaults, String) {
        let name = "settings-server-change-test-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        SettingsServerChange.store = suite
        return (suite, name)
    }

    private func resetStore(_ suiteName: String) {
        SettingsServerChange.store = .standard
        UserDefaults().removePersistentDomain(forName: suiteName)
    }

    // MARK: - clearRecoveryKeys

    @Test func clearRecoveryKeys_removesAllThreeKeys() {
        let (suite, name) = makeIsolatedStore()
        defer { resetStore(name) }

        suite.set(7, forKey: "lyrplay_recovery_index")
        suite.set(123.45, forKey: "lyrplay_recovery_position")
        suite.set(Date().timeIntervalSince1970, forKey: "lyrplay_recovery_timestamp")

        SettingsServerChange.clearRecoveryKeys()

        #expect(suite.object(forKey: "lyrplay_recovery_index") == nil)
        #expect(suite.object(forKey: "lyrplay_recovery_position") == nil)
        #expect(suite.object(forKey: "lyrplay_recovery_timestamp") == nil)
    }

    @Test func clearRecoveryKeys_idempotent_whenKeysAlreadyAbsent() {
        let (suite, name) = makeIsolatedStore()
        defer { resetStore(name) }

        // No prior writes — keys should be absent.
        SettingsServerChange.clearRecoveryKeys()
        SettingsServerChange.clearRecoveryKeys()

        #expect(suite.object(forKey: "lyrplay_recovery_index") == nil)
        #expect(suite.object(forKey: "lyrplay_recovery_position") == nil)
        #expect(suite.object(forKey: "lyrplay_recovery_timestamp") == nil)
    }

    // MARK: - aboutInfo

    @Test func aboutInfo_readsHostAndMACFromArgs() {
        let info = SettingsServerChange.aboutInfo(
            serverHost: "192.168.1.42",
            playerMAC: "02:00:00:11:22:33"
        )

        #expect(info.host == "192.168.1.42")
        #expect(info.playerMAC == "02:00:00:11:22:33")
    }

    @Test func aboutInfo_handlesEmptyHost_returnsEmptyString() {
        let info = SettingsServerChange.aboutInfo(
            serverHost: "",
            playerMAC: "02:00:00:11:22:33"
        )

        #expect(info.host == "")
    }
}
