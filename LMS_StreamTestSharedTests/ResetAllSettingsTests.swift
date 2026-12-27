import XCTest
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

/// bd 92bz.11: Reset All Settings puts every preference back, not only the
/// servers, and every UserDefaults key the app writes is listed in
/// `SettingsManager` as either reset or kept.
///
/// Runs on the shared SettingsManager (bd 92bz.29: its defaults can't be
/// injected yet) with its own Keychain service. The app's defaults are put
/// back and read again afterwards; the app's Keychain items are never used.
/// A run that dies mid-test leaves the test host on the test Keychain's
/// state until the next run's setUp puts the defaults back; a stored login
/// in the test host can be discarded by that (bd 92bz.24, 92bz.29).
/// A `-Lifeboat` launch argument overrides the stored value for the running
/// process, so the offline assertions assume the tests run without one.
final class ResetAllSettingsTests: XCTestCase {

    private let bundleID = Bundle.main.bundleIdentifier ?? "elm.LMS-StreamTest"
    private let settings = SettingsManager.shared
    private let keychain = KeychainManager(service: "LyrPlay-LMS-Auth-ResetTests")
    private var savedDefaults: [String: Any]?
    private var protectedDataCheck: (() -> Bool)?

    /// Copy of the app's defaults while a test runs, for `setUp` to put back
    /// if the run dies before `tearDown`.
    private let defaultsBackup = FileManager.default.temporaryDirectory
        .appendingPathComponent("ResetAllSettingsTests-defaults.plist")

    override func setUp() {
        super.setUp()
        if let leftover = NSDictionary(contentsOf: defaultsBackup) as? [String: Any] {
            UserDefaults.standard.setPersistentDomain(leftover, forName: bundleID)
        }
        savedDefaults = UserDefaults.standard.persistentDomain(forName: bundleID)
        ((savedDefaults ?? [:]) as NSDictionary).write(to: defaultsBackup, atomically: true)
        keychain.delete(for: .primary)
        keychain.delete(for: .backup)
        settings.keychain = keychain
        protectedDataCheck = settings.isProtectedDataAvailable
        settings.isProtectedDataAvailable = { true }
    }

    override func tearDown() {
        keychain.delete(for: .primary)
        keychain.delete(for: .backup)
        settings.keychain = KeychainManager.shared
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: bundleID)
        try? FileManager.default.removeItem(at: defaultsBackup)
        settings.isProtectedDataAvailable = { true }
        settings.loadAtLaunch()   // the app's own settings back in memory
        if let protectedDataCheck { settings.isProtectedDataAvailable = protectedDataCheck }
        super.tearDown()
    }

    private func stored() -> [String: Any] {
        UserDefaults.standard.persistentDomain(forName: bundleID) ?? [:]
    }

    private func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return (a as AnyObject).isEqual(b)
        default: return false
        }
    }

    /// A stored value that differs from the fresh-install one and survives a
    /// load + save (so it is really in memory when the reset runs).
    private func changed(_ key: String, from fresh: Any?) -> Any {
        let special: [String: Any] = [
            "ServerHost": "192.0.2.10", "BackupServerHost": "192.0.2.20",   // documentation addresses
            "DSDGainDB": 6, "CurrentActiveServer": 1,
            "Lifeboat": 2, "LifeboatMinutes": 60, "LifeboatFlacVariants": ["192.0.2.10:3483": "flc"],
            "SyncGroupID": "1234567890",
            "lyrplay_recovery_index": 3, "lyrplay_recovery_position": 42.5,
            "lyrplay_recovery_timestamp": Date(), "lyrplay_backgrounded_at": Date(),
            "lyrplay_recovery_index_bumped_at": 1_800_000_000.0,
            "lyrplay_visualizer_preset": 2, "lyrplay_visualizer_seen_swap_hint": true,
        ]
        if let value = special[key] { return value }
        guard let fresh else { return "reset-test" }
        if let number = fresh as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return !number.boolValue }
            return number.intValue + 1
        }
        if let text = fresh as? String { return text + "x" }
        return "reset-test"
    }

    // MARK: - The reset

    func testResetPutsEveryResetKeyBackToAFreshInstallAndKeepsTheRest() {
        let resetKeys = SettingsManager.keysResetByResetAll
        let keptKeys = SettingsManager.keysKeptByResetAll
        let defaults = UserDefaults.standard

        // A fresh install: none of the reset keys stored, then a launch.
        resetKeys.forEach { defaults.removeObject(forKey: $0) }
        settings.loadAtLaunch()
        var fresh = stored()
        fresh["CurrentActiveServer"] = 0   // a launch doesn't write it; the reset writes the default
        XCTAssertEqual(fresh["IsConfigured"] as? Bool, false)

        // A used app: every reset key changed (IsConfigured stays false: the
        // test host's ContentView would connect), and a launch that loads it.
        for key in resetKeys where key != "IsConfigured" {
            defaults.set(changed(key, from: fresh[key]), forKey: key)
        }
        defaults.set(false, forKey: "SeamlessReconnect")
        defaults.set("reset-test-icon", forKey: "lyrplay_selected_app_icon")
        defaults.set(0.25, forKey: "VolumeRockerSavedSystemVolume")
        settings.loadAtLaunch()
        settings.serverUsername = "reset-test-user"
        settings.serverPassword = "reset-test-pass"
        settings.saveSettings()
        let used = stored()
        for key in resetKeys where key != "IsConfigured" {
            XCTAssertFalse(same(used[key], fresh[key]), "precondition: \(key) differs from a fresh install")
        }
        XCTAssertEqual(settings.audioFormat, .aacPreferred, "precondition: the changed values are in memory")
        XCTAssertEqual(settings.lifeboatMode, 2)
        XCTAssertNotNil(keychain.load(for: .primary), "precondition: login saved")
        settings.pluginExtraRegistryToken = "192.0.2.10:9000"   // tvOS: plugin shelves fetched from the old server
        settings.lastSeenLastScan = ["192.0.2.10:9000": 1]

        settings.resetConfiguration()

        let after = stored()
        for key in resetKeys.sorted() {
            XCTAssertTrue(same(after[key], fresh[key]),
                          "\(key) after a reset: \(String(describing: after[key])), fresh install: \(String(describing: fresh[key]))")
        }
        for key in keptKeys.sorted() {
            XCTAssertTrue(same(after[key], used[key]),
                          "\(key) must survive a reset: \(String(describing: used[key])) became \(String(describing: after[key]))")
        }
        XCTAssertFalse((after["PlayerMACAddress"] as? String ?? "").isEmpty, "the player keeps its ID")
        XCTAssertNil(keychain.load(for: .primary), "the login goes too (bd c7gl)")

        // In memory too: the Settings screen and the next connect read these.
        XCTAssertFalse(settings.isConfigured)
        XCTAssertEqual(settings.serverHost, "")
        XCTAssertEqual(settings.audioFormat, .flac)
        XCTAssertEqual(settings.customFormatCodes, "")
        XCTAssertEqual(settings.maxSampleRate, 192000)
        XCTAssertTrue(settings.enableAppOpenRecovery)
        XCTAssertFalse(settings.hardwareVolumeButtonsEnabled)
        XCTAssertFalse(settings.iOSPlayerFocus)
        XCTAssertEqual(settings.lifeboatMode, 0)
        XCTAssertEqual(settings.lifeboatMinutes, 30)
        XCTAssertNil(settings.loadSyncGroupID())
        // Or the same server, set up again, would skip plugin shelf discovery.
        XCTAssertNil(settings.pluginExtraRegistryToken)
        XCTAssertTrue(settings.pluginExtraRegistry.isEmpty)
        XCTAssertTrue(settings.lastSeenLastScan.isEmpty)
        XCTAssertTrue(settings.lastShelfFetchDate.isEmpty)
    }

    /// Before the first unlock the settings read as empty: a reset then must
    /// not write (it would replace the stored ones).
    func testResetWritesNothingWhileTheStoreCannotBeRead() {
        let onDisk: [String: Any] = ["ServerHost": "192.0.2.10", "IsConfigured": true, "Lifeboat": 2,
                                     "AudioFormat": 2, "lyrplay_recovery_index": 3,
                                     "PlayerMACAddress": "02:00:00:00:00:01", "SettingsVersion": 3]
        UserDefaults.standard.setPersistentDomain([:], forName: bundleID)
        settings.isProtectedDataAvailable = { false }
        settings.loadAtLaunch()
        XCTAssertTrue(settings.settingsStoreUnreadable, "precondition: a launch before the first unlock")
        UserDefaults.standard.setPersistentDomain(onDisk, forName: bundleID)

        settings.resetConfiguration()

        XCTAssertTrue((stored() as NSDictionary).isEqual(to: onDisk), "nothing written: \(stored())")
    }

    // MARK: - The key lists

    func testNoKeyIsInBothLists() {
        XCTAssertEqual(SettingsManager.keysResetByResetAll.intersection(SettingsManager.keysKeptByResetAll), [])
    }

    /// Reads the app's Swift sources (the simulator sees the Mac's files) for
    /// UserDefaults keys: a new one must be added to one of the two lists.
    func testEveryDefaultsKeyInTheSourcesIsResetOrKept() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let listed = SettingsManager.keysResetByResetAll.union(SettingsManager.keysKeptByResetAll)
        let patterns = try [
            #"forKey:\s*"([^"\\]+)""#,                               // UserDefaults.standard.set(…, forKey: "X")
            #"@AppStorage\("([^"\\]+)"\)"#,
            #"(?:static|private) let \w*[Kk]ey\w* = "([^"\\]+)""#,   // static let savedVolumeKey = "X"
        ].map { try NSRegularExpression(pattern: $0) }
        let keysEnumEntry = try NSRegularExpression(pattern: #"static let \w+ = "([^"\\]+)""#)

        var found: [String: String] = [:]   // key → file
        var filesRead = 0
        for folder in ["LMS_StreamTest", "LMS_StreamTest-tvOS"] {
            let directory = root.appendingPathComponent(folder)
            guard let names = FileManager.default.enumerator(atPath: directory.path) else { continue }
            for case let name as String in names where name.hasSuffix(".swift") {
                guard let source = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8),
                      source.contains("UserDefaults") || source.contains("@AppStorage") else { continue }
                filesRead += 1
                var expressions = patterns
                var text = source
                if name == "SettingsManager.swift",
                   let start = source.range(of: "private enum Keys {"),
                   let end = source.range(of: "\n    }", range: start.upperBound..<source.endIndex) {
                    // The Keys enum: every entry is a UserDefaults key.
                    let block = String(source[start.upperBound..<end.lowerBound])
                    for match in keysEnumEntry.matches(in: block, range: NSRange(block.startIndex..., in: block)) {
                        found[String(block[Range(match.range(at: 1), in: block)!])] = name
                    }
                    expressions = Array(patterns.prefix(2))
                    text = source
                }
                for expression in expressions {
                    for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                        found[String(text[Range(match.range(at: 1), in: text)!])] = name
                    }
                }
            }
        }
        try XCTSkipIf(filesRead == 0, "the app's sources are not at \(root.path)")
        XCTAssertGreaterThan(found.count, 40, "the scan found too few keys to be trusted")

        for (key, file) in found.sorted(by: { $0.key < $1.key }) where !listed.contains(key) {
            XCTFail("\"\(key)\" (\(file)) is in neither SettingsManager.keysResetByResetAll nor keysKeptByResetAll")
        }
        for key in listed.sorted() where found[key] == nil {
            XCTFail("\"\(key)\" is listed in SettingsManager but no source writes or reads it")
        }
    }
}
