import XCTest
@testable import Midframe

final class HDRSwitchingTests: XCTestCase {
    func testHeadroomThresholds() {
        XCTAssertTrue(OverlayWindow.hdrActive(headroom: 1.16, currentlyHDR: false))
        XCTAssertFalse(OverlayWindow.hdrActive(headroom: 1.15, currentlyHDR: false))
        XCTAssertFalse(OverlayWindow.hdrActive(headroom: 1.10, currentlyHDR: false))

        XCTAssertTrue(OverlayWindow.hdrActive(headroom: 1.05, currentlyHDR: true))
        XCTAssertFalse(OverlayWindow.hdrActive(headroom: 1.02, currentlyHDR: true))
        XCTAssertFalse(OverlayWindow.hdrActive(headroom: 1.01, currentlyHDR: true))
    }

    func testDisplayChangeSwitchesImmediatelyAndClearsPendingState() {
        var pending: (target: Bool, count: Int)? = (true, 2)
        XCTAssertTrue(Session.nextHDRState(current: false, desired: true, screenChanged: true, pending: &pending))
        XCTAssertNil(pending)
    }

    func testSameDisplayRequiresSixConsecutiveObservationsInEitherDirection() {
        for current in [false, true] {
            let desired = !current
            var pending: (target: Bool, count: Int)?
            for poll in 1...5 {
                XCTAssertEqual(Session.nextHDRState(current: current, desired: desired, screenChanged: false,
                                                    pending: &pending), current)
                XCTAssertEqual(pending?.target, desired)
                XCTAssertEqual(pending?.count, poll)
            }
            XCTAssertEqual(Session.nextHDRState(current: current, desired: desired, screenChanged: false,
                                                pending: &pending), desired)
            XCTAssertNil(pending)
        }
    }

    func testDesiredStateReturningToCurrentResetsStreak() {
        var pending: (target: Bool, count: Int)? = (true, 5)
        XCTAssertFalse(Session.nextHDRState(current: false, desired: false, screenChanged: false, pending: &pending))
        XCTAssertNil(pending)

        XCTAssertFalse(Session.nextHDRState(current: false, desired: true, screenChanged: false, pending: &pending))
        XCTAssertEqual(pending?.target, true)
        XCTAssertEqual(pending?.count, 1)
    }

    func testDifferentPendingTargetStartsAtOne() {
        var pending: (target: Bool, count: Int)? = (true, 5)
        XCTAssertTrue(Session.nextHDRState(current: true, desired: false, screenChanged: false, pending: &pending))
        XCTAssertEqual(pending?.target, false)
        XCTAssertEqual(pending?.count, 1)
    }
}
