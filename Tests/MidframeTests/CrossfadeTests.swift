import XCTest
@testable import Midframe

final class CrossfadeTests: XCTestCase {
    func testAllBytePairsMatchRoundedDoubleBlend() {
        // Exercise the large-buffer loops with every pair and an odd-length tail.
        let pairs = 0..<(4 * 256 * 256 + 17)
        let a = pairs.map { UInt8(truncatingIfNeeded: $0 >> 8) }
        let b = pairs.map { UInt8(truncatingIfNeeded: $0) }
        let phases = [0.0, Double.leastNonzeroMagnitude, 0.05, 1.0 / 6, 0.25,
                      1.0 / 3, Double(Float(1.0 / 3)), 0.3333, 0.35, Double(Float(0.35)),
                      0.5.nextDown, 0.5, 0.5.nextUp, 2.0 / 3, Double(Float(2.0 / 3)),
                      0.75, Double(Float(0.95)), 1.0.nextDown, 1.0]
        for t in phases {
            let result = SelfTest.crossfade(a: a, b: b, t: t)
            XCTAssertEqual(result.count, pairs.count)
            for i in pairs where i < result.count {
                let expected = UInt8((Double(a[i]) * (1 - t) + Double(b[i]) * t).rounded())
                if result[i] != expected {
                    XCTFail("Blending \(a[i]) and \(b[i]) at \(t) gave \(result[i]), expected \(expected)")
                    return
                }
            }
        }
    }

    func testNonMidpointSmallBuffersAndTableThreshold() {
        for count in Array(0...33) + [262143, 262144, 262145] {
            let a = (0..<count).map { UInt8(truncatingIfNeeded: $0 * 31) }
            let b = (0..<count).map { UInt8(truncatingIfNeeded: $0 * 17 + 1) }
            for t in [Double(Float(1.0 / 3)), 0.5.nextDown] {
                let expected = zip(a, b).map { UInt8((Double($0) * (1 - t) + Double($1) * t).rounded()) }
                XCTAssertEqual(SelfTest.crossfade(a: a, b: b, t: t), expected, "count \(count), t \(t)")
            }
        }
    }

    func testMidpointIncludesAlphaAndPartialBlocks() {
        let a: [UInt8] = [0, 255, 254, 17]
        let b: [UInt8] = [1, 255, 255, 240]
        let expected: [UInt8] = [1, 255, 255, 129]
        for count in 0...129 {
            let first = (0..<count).map { a[$0 % 4] }
            let last = (0..<count).map { b[$0 % 4] }
            XCTAssertEqual(SelfTest.crossfade(a: first, b: last, t: 0.5),
                           (0..<count).map { expected[$0 % 4] }, "count \(count)")
        }
    }
}
