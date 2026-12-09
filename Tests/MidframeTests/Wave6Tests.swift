import CoreVideo
import XCTest
@testable import Midframe

final class Wave6Tests: XCTestCase {
    private let size = CGSize(width: 640, height: 480)
    private let resized = CGSize(width: 1280, height: 960)

    private func configuration(size: CGSize, hdr: Bool = false, nv12: Bool = false) -> Capture.Configuration {
        Capture.Configuration(pixelSize: size, maxFPS: 60, crop: nil, useNV12: nv12, useHDR: hdr)
    }

    private func started(with settings: Capture.Configuration) -> Capture.FormatTransition {
        var transition = Capture.FormatTransition()
        transition.beginUpdate(settings)
        _ = transition.finishUpdate(succeeded: true, desired: settings)
        return transition
    }

    func testFailedHDRSwitchRejectsOldFormatInFlightThenRecoversOnRollback() {
        let sdr = configuration(size: size, nv12: true)
        let hdr = configuration(size: size, hdr: true)
        var transition = started(with: sdr)

        transition.beginUpdate(hdr)
        // While HDR switch is in flight, old SDR frames must not be fed into the HDR renderer.
        XCTAssertFalse(transition.acceptsSample(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                size: size))
        let restored = transition.finishUpdate(succeeded: false, desired: hdr)

        XCTAssertEqual(restored, sdr)
        XCTAssertEqual(transition.appliedConfiguration, sdr)
        XCTAssertNil(transition.inFlightConfiguration)
        XCTAssertTrue(transition.acceptsSample(pixelFormat: sdr.pixelFormat, size: size))
        XCTAssertFalse(transition.acceptsSample(pixelFormat: hdr.pixelFormat, size: size))
    }

    func testEarlyFramePromotesPendingFormatAndSizeTogether() {
        let sdr = configuration(size: size)
        let hdr = configuration(size: resized, hdr: true)
        var transition = started(with: sdr)

        transition.beginUpdate(hdr)
        XCTAssertFalse(transition.acceptsSample(pixelFormat: hdr.pixelFormat, size: size))
        XCTAssertFalse(transition.acceptsSample(pixelFormat: sdr.pixelFormat, size: resized))
        XCTAssertFalse(transition.acceptsSample(pixelFormat: sdr.pixelFormat, size: size))
        XCTAssertEqual(transition.appliedConfiguration, sdr)

        XCTAssertTrue(transition.acceptsSample(pixelFormat: hdr.pixelFormat, size: resized))
        XCTAssertEqual(transition.appliedConfiguration, hdr)
        XCTAssertEqual(transition.inFlightConfiguration, hdr)
        XCTAssertFalse(transition.acceptsSample(pixelFormat: sdr.pixelFormat, size: size))

        XCTAssertNil(transition.finishUpdate(succeeded: true, desired: hdr))
        XCTAssertFalse(transition.acceptsSample(pixelFormat: sdr.pixelFormat, size: resized))
        XCTAssertTrue(transition.acceptsSample(pixelFormat: hdr.pixelFormat, size: resized))
    }

    func testSuccessfulResizeRejectsStaleSizeAfterCompletion() {
        let original = configuration(size: size)
        let larger = configuration(size: resized)
        var transition = started(with: original)

        transition.beginUpdate(larger)
        XCTAssertTrue(transition.acceptsSample(pixelFormat: original.pixelFormat, size: size))
        XCTAssertNil(transition.finishUpdate(succeeded: true, desired: larger))

        XCTAssertEqual(transition.appliedConfiguration, larger)
        XCTAssertNil(transition.inFlightConfiguration)
        XCTAssertFalse(transition.acceptsSample(pixelFormat: original.pixelFormat, size: size))
        XCTAssertTrue(transition.acceptsSample(pixelFormat: larger.pixelFormat, size: resized))
    }

    func testEarlyPromotedResizeStaysAppliedEvenIfCompletionReportsError() {
        let original = configuration(size: size)
        let larger = configuration(size: resized)
        var transition = started(with: original)

        transition.beginUpdate(larger)
        XCTAssertTrue(transition.acceptsSample(pixelFormat: larger.pixelFormat, size: resized))
        XCTAssertNil(transition.finishUpdate(succeeded: false, desired: larger))

        XCTAssertEqual(transition.appliedConfiguration, larger)
        XCTAssertTrue(transition.acceptsSample(pixelFormat: larger.pixelFormat, size: resized))
        XCTAssertFalse(transition.acceptsSample(pixelFormat: original.pixelFormat, size: size))
    }

    func testOddNV12DimensionsWithinTwoPixelsAreAccepted() {
        let odd = configuration(size: CGSize(width: 1001, height: 501), nv12: true)
        var transition = started(with: odd)

        XCTAssertTrue(transition.acceptsSample(pixelFormat: odd.pixelFormat, size: CGSize(width: 1000, height: 500)))
        XCTAssertTrue(transition.acceptsSample(pixelFormat: odd.pixelFormat, size: CGSize(width: 1002, height: 502)))
        XCTAssertFalse(transition.acceptsSample(pixelFormat: odd.pixelFormat, size: size))
    }

    func testFailedUpdatePreservesNewerFormatRequest() {
        let original = configuration(size: size)
        let hdr = configuration(size: size, hdr: true)
        let nv12 = configuration(size: size, nv12: true)
        var transition = started(with: original)

        transition.beginUpdate(hdr)
        XCTAssertNil(transition.finishUpdate(succeeded: false, desired: nv12))
        XCTAssertEqual(transition.appliedConfiguration, original)
    }

    func testAnimatedMoveStaysPausedUntilStationaryAndOnScreen() {
        XCTAssertFalse(Session.canSettleAnimatedMove(elapsed: 1, onScreen: true,
                                                     intersectsAnyScreen: true, stillMoving: true))
        XCTAssertFalse(Session.canSettleAnimatedMove(elapsed: 0.249, onScreen: true,
                                                     intersectsAnyScreen: true, stillMoving: false))
        XCTAssertFalse(Session.canSettleAnimatedMove(elapsed: 1, onScreen: false,
                                                     intersectsAnyScreen: true, stillMoving: false))
        XCTAssertFalse(Session.canSettleAnimatedMove(elapsed: 1, onScreen: true,
                                                     intersectsAnyScreen: false, stillMoving: false))
    }

    func testStationaryWindowStraddlingDisplaysSettlesAtThreshold() {
        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                       CGRect(x: 1920, y: 0, width: 1920, height: 1080)]
        let frame = CGRect(x: 1800, y: 20, width: 400, height: 300)
        XCTAssertTrue(screens.allSatisfy { $0.intersects(frame) })
        XCTAssertFalse(screens.contains { $0.insetBy(dx: -4, dy: -4).contains(frame) })
        XCTAssertTrue(Session.canSettleAnimatedMove(elapsed: 0.25, onScreen: true,
                                                    intersectsAnyScreen: screens.contains { $0.intersects(frame) },
                                                    stillMoving: false))
    }
}
