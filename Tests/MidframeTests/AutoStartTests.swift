import XCTest
@testable import Midframe

final class AutoStartTests: XCTestCase {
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
