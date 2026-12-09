import XCTest
@testable import Midframe

final class QualityGateTests: XCTestCase {
    func testHysteresisGatesImmediatelyAndReleasesAfterTwoCleanPairs() {
        var hysteresis = QualityGate.Hysteresis()
        XCTAssertFalse(hysteresis.isGated)

        XCTAssertTrue(hysteresis.update(rawGate: true))
        XCTAssertTrue(hysteresis.isGated)
        XCTAssertTrue(hysteresis.update(rawGate: false))
        XCTAssertFalse(hysteresis.update(rawGate: false))
        XCTAssertFalse(hysteresis.isGated)

        XCTAssertTrue(hysteresis.update(rawGate: true))
        XCTAssertTrue(hysteresis.isGated)
    }

    func testHysteresisRestartsCleanStreakWhenAGateInterruptsIt() {
        var hysteresis = QualityGate.Hysteresis()
        XCTAssertTrue(hysteresis.update(rawGate: true))
        XCTAssertTrue(hysteresis.update(rawGate: false))
        XCTAssertTrue(hysteresis.update(rawGate: true))
        XCTAssertTrue(hysteresis.update(rawGate: false))
        XCTAssertFalse(hysteresis.update(rawGate: false))
    }

    func testHysteresisReleasesAfterOneCleanPairWhenConfigured() {
        var hysteresis = QualityGate.Hysteresis()
        XCTAssertTrue(hysteresis.update(rawGate: true, releaseAfter: 1))
        XCTAssertFalse(hysteresis.update(rawGate: false, releaseAfter: 1))
        XCTAssertFalse(hysteresis.isGated)
        XCTAssertTrue(hysteresis.update(rawGate: true, releaseAfter: 1))
        XCTAssertFalse(hysteresis.update(rawGate: false, releaseAfter: 1))
    }

    func testHysteresisResetClearsGateWithACleanPairPending() {
        var hysteresis = QualityGate.Hysteresis()
        XCTAssertTrue(hysteresis.update(rawGate: true))
        XCTAssertTrue(hysteresis.update(rawGate: false))

        hysteresis.reset()

        XCTAssertFalse(hysteresis.isGated)
        XCTAssertFalse(hysteresis.update(rawGate: false))
        XCTAssertTrue(hysteresis.update(rawGate: true))
    }
}
