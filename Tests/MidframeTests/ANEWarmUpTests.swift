import XCTest
@testable import Midframe

final class ANEWarmUpTests: XCTestCase {
    func testGameplayGapsDoNotTriggerWarmUp() {
        for idleSeconds in [0.020, 0.035, 0.055, 0.100] {
            XCTAssertFalse(Capture.shouldWarmANE(idleFor: idleSeconds, sinceLastFrame: idleSeconds,
                                                 inferenceBusy: false, deadlineSkips: 0),
                           "Neural idle for \(idleSeconds) seconds")
        }
    }

    func testNeuralIdleTriggersWarmUpWhileFramesAreRecentEnough() {
        XCTAssertTrue(Capture.shouldWarmANE(idleFor: 0.120, sinceLastFrame: 0.120,
                                            inferenceBusy: false, deadlineSkips: 0))
        XCTAssertTrue(Capture.shouldWarmANE(idleFor: 0.500, sinceLastFrame: 0.499,
                                            inferenceBusy: false, deadlineSkips: 0))
    }

    func testFrameTimeoutPreventsWarmUp() {
        for secondsSinceLastFrame in [0.500, 0.600] {
            XCTAssertFalse(Capture.shouldWarmANE(idleFor: secondsSinceLastFrame, sinceLastFrame: secondsSinceLastFrame,
                                                 inferenceBusy: false, deadlineSkips: 0))
        }
    }

    func testBusyInferencePreventsWarmUp() {
        XCTAssertFalse(Capture.shouldWarmANE(idleFor: 0.120, sinceLastFrame: 0.120,
                                             inferenceBusy: true, deadlineSkips: 0))
    }

    func testDeadlineSkipsPreventWarmUp() {
        XCTAssertFalse(Capture.shouldWarmANE(idleFor: 0.120, sinceLastFrame: 0.120,
                                             inferenceBusy: false, deadlineSkips: 1))
    }
}
