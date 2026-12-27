import XCTest
@testable import Midframe

final class AutoStartTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "AutoStartTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testWindowsInspectionMigratesEnabledProfilesAndRespectsSavedKeys() async throws {
        let defaults = try isolatedDefaults()
        let key = "name:Game.EXE"
        let profile = AppProfile(content: .games, mode: .x2, engine: .neural, halfResolution: false, autoStart: true)
        defaults.set(try JSONEncoder().encode([key: profile]), forKey: "appProfiles")
        defaults.set(key, forKey: "selectedApp")

        let model = AppModel(defaults: defaults)
        XCTAssertTrue(model.autoStartForSelectedApp)
        XCTAssertTrue(model.shouldInspectWindowsProgram(forBundleID: "com.example.native"))
        XCTAssertEqual(defaults.stringArray(forKey: "midframe.autoStartApps"), [key])

        defaults.set([String](), forKey: "midframe.autoStartApps")
        let reloaded = AppModel(defaults: defaults)
        XCTAssertFalse(reloaded.autoStartForSelectedApp)
        XCTAssertFalse(reloaded.shouldInspectWindowsProgram(forBundleID: "com.example.native"))
    }

    @MainActor
    func testWindowsInspectionTracksTogglesUntilLastPathIsRemoved() async throws {
        let defaults = try isolatedDefaults()
        let native = "com.example.native"
        let path = "name:Games/First"
        defaults.set([native, path], forKey: "midframe.autoStartApps")
        let model = AppModel(defaults: defaults)
        XCTAssertTrue(model.shouldInspectWindowsProgram(forBundleID: native))

        model.selectedApp = path
        model.autoStartForSelectedApp = false
        XCTAssertFalse(model.shouldInspectWindowsProgram(forBundleID: native))
        model.selectedApp = #"name:Games\Second"#
        model.autoStartForSelectedApp = true
        XCTAssertTrue(model.shouldInspectWindowsProgram(forBundleID: native))
        model.selectedApp = path
        model.autoStartForSelectedApp = true
        model.autoStartForSelectedApp = false
        XCTAssertTrue(model.shouldInspectWindowsProgram(forBundleID: native))
        model.selectedApp = #"name:Games\Second"#
        model.autoStartForSelectedApp = false
        XCTAssertFalse(model.shouldInspectWindowsProgram(forBundleID: native))
        XCTAssertEqual(defaults.stringArray(forKey: "midframe.autoStartApps"), [native])
    }

    @MainActor
    func testWineLaunchersAndMissingBundlesAlwaysInspectWindowsProgram() async throws {
        let defaults = try isolatedDefaults()
        defaults.set(["name:P3R", "com.example.exe", "Name:Game.exe"], forKey: "midframe.autoStartApps")
        let model = AppModel(defaults: defaults)
        XCTAssertFalse(model.shouldInspectWindowsProgram(forBundleID: "com.example.native"))
        XCTAssertTrue(model.shouldInspectWindowsProgram(forBundleID: nil))
        for bundleID in ["", "org.WineHQ.wine64", "com.codeweavers.CrossOver", "app.Whisky", "com.PortingKit"] {
            XCTAssertTrue(model.shouldInspectWindowsProgram(forBundleID: bundleID), bundleID)
        }
    }

    func testWineGameUsesWindowsProgramName() {
        XCTAssertEqual(AppModel.autoStartCandidateKeys(bundleIdentifier: nil, localizedName: "wine64-preloader",
                                                       windowsProgram: "P3R"),
                       ["name:P3R", "name:wine64-preloader"])
    }

    func testCrossOverGameKeepsBundleIdentifierAndWindowsProgramName() {
        XCTAssertEqual(AppModel.autoStartCandidateKeys(bundleIdentifier: "com.codeweavers.CrossOver",
                                                       localizedName: "CrossOver", windowsProgram: "P3R"),
                       ["com.codeweavers.CrossOver", "name:P3R", "name:CrossOver"])
    }

    func testNativeAppUsesBundleIdentifierAndLocalizedName() {
        XCTAssertEqual(AppModel.autoStartCandidateKeys(bundleIdentifier: "com.miHoYo.GenshinImpact",
                                                       localizedName: "Genshin Impact", windowsProgram: nil),
                       ["com.miHoYo.GenshinImpact", "name:Genshin Impact"])
    }

    func testCandidateKeysOmitEmptyValuesAndDeduplicateInOrder() {
        XCTAssertEqual(AppModel.autoStartCandidateKeys(bundleIdentifier: "", localizedName: "", windowsProgram: ""), [])
        XCTAssertEqual(AppModel.autoStartCandidateKeys(bundleIdentifier: "", localizedName: "P3R", windowsProgram: "P3R"),
                       ["name:P3R"])
    }

    func testNewLaunchIsEligibleAndSeededPIDIsIgnored() {
        var tracker = AutoStartPIDTracker()
        tracker.record(100)

        XCTAssertFalse(tracker.isEligible(100))
        XCTAssertTrue(tracker.isEligible(101))
        tracker.record(101)
        XCTAssertFalse(tracker.isEligible(101))
    }

    func testManualStopKeepsLivingPIDHandledWhileRelaunchIsEligible() {
        var tracker = AutoStartPIDTracker()
        tracker.record(100)

        // The stopped session's process still exists while its window is absent.
        tracker.prune { $0 == 100 }

        XCTAssertFalse(tracker.isEligible(100))
        XCTAssertTrue(tracker.isEligible(101))
    }

    func testDeadPIDIsPrunedAndTerminatedPIDCanBeRemoved() {
        var tracker = AutoStartPIDTracker()
        tracker.record(100)
        tracker.record(101)

        tracker.prune { $0 == 101 }
        XCTAssertTrue(tracker.isEligible(100))
        XCTAssertFalse(tracker.isEligible(101))

        tracker.remove(101)
        XCTAssertTrue(tracker.isEligible(101))
    }
}
