import ScreenCaptureKit
import simd
import XCTest
@testable import Midframe

final class StabilityTests: XCTestCase {
    func testGlobalMotionValidatePeakRejectsNonFiniteAndWeakPeaks() {
        XCTAssertNil(GlobalMotion.validatePeak(dx: .nan, dy: 0, strength: 0.5))
        XCTAssertNil(GlobalMotion.validatePeak(dx: 0, dy: .infinity, strength: 0.5))
        XCTAssertNil(GlobalMotion.validatePeak(dx: -.infinity, dy: 0, strength: 0.5))
        XCTAssertNil(GlobalMotion.validatePeak(dx: 1, dy: 2, strength: .nan))
        XCTAssertNil(GlobalMotion.validatePeak(dx: 1, dy: 2, strength: .infinity))
        XCTAssertNil(GlobalMotion.validatePeak(dx: 1, dy: 2, strength: 0.06))
        XCTAssertNil(GlobalMotion.validatePeak(dx: 1, dy: 2, strength: -0.5))

        let valid = GlobalMotion.validatePeak(dx: 3.5, dy: -2.0, strength: 0.25)
        XCTAssertEqual(valid?.v, SIMD2<Float>(7.0, -4.0))
        XCTAssertEqual(valid?.strength, 0.25)
    }

    func testGlobalMotionEstimateHandlesNonFiniteTilesSafely() {
        let gm = GlobalMotion()
        let count = GlobalMotion.tileSize * GlobalMotion.tileSize
        var tilesA = [Float](repeating: 0, count: count)
        var tilesB = [Float](repeating: .nan, count: count)
        for i in 0..<count {
            tilesA[i] = sin(Float(i) * 0.13)
            if i % 7 == 0 { tilesB[i] = .infinity }
        }

        let result = tilesA.withUnsafeBufferPointer { ptrA in
            tilesB.withUnsafeBufferPointer { ptrB in
                gm.estimate(tilesA: ptrA.baseAddress!, tilesB: ptrB.baseAddress!, count: 1,
                            tileSetIDA: 1, tileSetIDB: 2)
            }
        }
        XCTAssertTrue(result.allSatisfy { $0.x.isFinite && $0.y.isFinite })
    }

    func testFlowEstimatorClampMotionRadius() {
        XCTAssertEqual(FlowEstimator.clampMotionRadius(.nan), 0)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(.infinity), 0)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(-.infinity), 0)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(-12.5), 0)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(0), 0)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(1.2), 2)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(1e20), 4096)
        XCTAssertEqual(FlowEstimator.clampMotionRadius(100, maxRadius: 64), 64)
    }

    func testNeuralFlowValidateOutputLayout() {
        let w = 4, h = 3, pixels = w * h
        // Valid 5-channel contiguous Float16 layout.
        XCTAssertTrue(NeuralFlow.validateOutputLayout(strides: [5 * pixels, pixels, w, 1],
                                                      channels: 5, height: h, width: w,
                                                      elementSize: 2, byteCount: 5 * pixels * 2))
        // Valid 6-channel contiguous Float32 layout.
        XCTAssertTrue(NeuralFlow.validateOutputLayout(strides: [6 * pixels, pixels, w, 1],
                                                      channels: 6, height: h, width: w,
                                                      elementSize: 4, byteCount: 6 * pixels * 4))
        // Reject buffer 1 byte too short.
        XCTAssertFalse(NeuralFlow.validateOutputLayout(strides: [5 * pixels, pixels, w, 1],
                                                       channels: 5, height: h, width: w,
                                                       elementSize: 2, byteCount: 5 * pixels * 2 - 1))
        // Reject wrong stride count.
        XCTAssertFalse(NeuralFlow.validateOutputLayout(strides: [pixels, w, 1],
                                                       channels: 5, height: h, width: w,
                                                       elementSize: 2, byteCount: 5 * pixels * 2))
        // Reject negative strides.
        XCTAssertFalse(NeuralFlow.validateOutputLayout(strides: [5 * pixels, -pixels, w, 1],
                                                       channels: 5, height: h, width: w,
                                                       elementSize: 2, byteCount: 5 * pixels * 2))
        // Reject fewer than 5 channels.
        XCTAssertFalse(NeuralFlow.validateOutputLayout(strides: [4 * pixels, pixels, w, 1],
                                                       channels: 4, height: h, width: w,
                                                       elementSize: 2, byteCount: 5 * pixels * 2))
        // Reject overflow-inducing strides.
        XCTAssertFalse(NeuralFlow.validateOutputLayout(strides: [0, Int.max, 0, 0],
                                                       channels: 5, height: h, width: w,
                                                       elementSize: 2, byteCount: Int.max))
    }

    func testTargetingErrorClassification() {
        let userDeclined = NSError(domain: SCStreamErrorDomain, code: -3801,
                                   userInfo: [NSLocalizedDescriptionKey: "user declined"])
        let transientSCK = NSError(domain: SCStreamErrorDomain, code: -3811,
                                   userInfo: [NSLocalizedDescriptionKey: "internal error"])
        let genericError = NSError(domain: "TestDomain", code: 42,
                                   userInfo: [NSLocalizedDescriptionKey: "window server busy"])

        // Missing Screen Recording access always classifies as permission denial.
        XCTAssertTrue(Targeting.isPermissionDenied(genericError, hasAccess: false))
        XCTAssertTrue((Targeting.classifyContentError(genericError, hasAccess: false) as? FGError)?.isPermission == true)

        // Explicit SCStreamError.userDeclined (-3801) classifies as permission denial even when preflight is true.
        XCTAssertTrue(Targeting.isPermissionDenied(userDeclined, hasAccess: true))
        XCTAssertTrue((Targeting.classifyContentError(userDeclined, hasAccess: true) as? FGError)?.isPermission == true)

        // Transient SCK / WindowServer errors with access granted must NOT be misclassified as permission errors.
        XCTAssertFalse(Targeting.isPermissionDenied(transientSCK, hasAccess: true))
        let classifiedSCK = Targeting.classifyContentError(transientSCK, hasAccess: true) as? FGError
        XCTAssertNotNil(classifiedSCK)
        XCTAssertEqual(classifiedSCK?.isPermission, false)

        XCTAssertFalse(Targeting.isPermissionDenied(genericError, hasAccess: true))
        let classifiedGeneric = Targeting.classifyContentError(genericError, hasAccess: true) as? FGError
        XCTAssertNotNil(classifiedGeneric)
        XCTAssertEqual(classifiedGeneric?.isPermission, false)
    }
}
