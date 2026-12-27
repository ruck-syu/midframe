import XCTest
@testable import Midframe

final class EvalBranchCountsTests: XCTestCase {
    private func reference(_ bgra: [UInt8], usesNeural: Bool) -> [Int] {
        var counts = [Int](repeating: 0, count: 6)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            let branch: Int
            switch (bgra[i + 2], bgra[i + 1], bgra[i]) {
            case (38...39, 38...39, 38...39): branch = 0
            case (76...77, 76...77, 76...77): branch = 1
            case (51, 102, 255): branch = 2
            case (255, 0, 255): branch = 3
            case (0, 153, 0): branch = usesNeural ? 4 : 2
            default: branch = 5
            }
            counts[branch] += 1
        }
        return counts
    }

    private func check(_ bgra: [UInt8], file: StaticString = #filePath, line: UInt = #line) {
        for neural in [false, true] {
            XCTAssertEqual(Eval.BranchCounts(bgra, usesNeural: neural).counts,
                           reference(bgra, usesNeural: neural),
                           "bytes=\(bgra.count), neural=\(neural)", file: file, line: line)
        }
    }

    func testExactPaletteAndSingleChannelMisses() {
        var colors: [[UInt8]] = [[255, 102, 51], [255, 0, 255], [0, 153, 0]]
        for gray: UInt8 in [38, 76] {
            for bits: UInt8 in 0..<8 {
                colors.append([gray | (bits & 1), gray | ((bits >> 1) & 1), gray | (bits >> 2)])
            }
        }
        for color in colors {
            check(color)
            for channel in 0..<3 {
                var pixels = [UInt8]()
                for value in UInt8.min...UInt8.max {
                    var bgr = color
                    bgr[channel] = value
                    pixels += bgr + [255 &- value]
                }
                check(pixels)
            }
        }
    }

    func testTinyFramesAndIncompleteVectors() {
        var pixels = [UInt8]()
        check(pixels)
        for color: [UInt8] in [[38, 39, 39], [0, 153, 0], [255, 102, 51], [255, 0, 255],
                               [77, 76, 76], [0, 0, 255], [191, 64, 255], [0, 153, 0]] {
            pixels += color
            check(pixels)
            pixels.append(UInt8(pixels.count))
            check(pixels)
        }
    }

    func testOddFrameAcrossBlocksAndGroupMerge() {
        let colors: [[UInt8]] = [[39, 38, 39, 0], [76, 76, 77, 1], [255, 102, 51, 2],
                                 [255, 0, 255, 3], [0, 153, 0, 4], [255, 1, 255, 5]]
        let width = 1537, height = 1025
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                pixels += colors[(y / 31 + x / 43) % colors.count]
            }
        }
        check(pixels)
        var group = Eval.BranchCounts(pixels, usesNeural: true)
        group.merge(Eval.BranchCounts([0, 153, 0, 255], usesNeural: false))
        var expected = reference(pixels, usesNeural: true)
        expected[2] += 1
        XCTAssertEqual(group.counts, expected)
    }
}
