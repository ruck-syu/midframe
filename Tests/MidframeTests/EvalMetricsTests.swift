import XCTest
@testable import Midframe

final class EvalMetricsTests: XCTestCase {
    func testFramePSNRIncludesStaticTilesAndPartialEdges() {
        let width = 129, height = 129
        let truth = [UInt8](repeating: 0, count: width * height * 4)
        let classic = [UInt8](repeating: 255, count: truth.count)
        var neural = truth, fade = truth, end = truth
        // Only the bottom-right 1x1 tile moves, below the moving-tile threshold.
        end[truth.count - 4] = 100
        fade[truth.count - 4] = 50
        neural[(width - 1) * 4 + 1] = 23
        neural[(height - 1) * width * 4 + 2] = 71

        let scores = Eval.artifactScores(a: truth, b: truth, c: end, classic: classic, neural: neural,
                                         fade: fade, width: width, height: height)
        XCTAssertEqual(scores.classic.movingTiles, 0)
        XCTAssertEqual(scores.classicPSNR, Eval.psnr(classic, truth))
        XCTAssertEqual(scores.neuralPSNR, Eval.psnr(neural, truth))
        XCTAssertEqual(scores.fadePSNR, Eval.psnr(fade, truth))
    }

    func testFramePSNRIgnoresAlphaForPerfectMatches() {
        let truth: [UInt8] = [1, 2, 3, 255]
        let prediction: [UInt8] = [1, 2, 3, 0]
        let scores = Eval.artifactScores(a: truth, b: truth, c: truth, classic: prediction, neural: prediction,
                                         fade: prediction, width: 1, height: 1)
        XCTAssertEqual(scores.classicPSNR, 99)
        XCTAssertEqual(scores.neuralPSNR, 99)
        XCTAssertEqual(scores.fadePSNR, 99)
    }

    func testMotionThresholdAndPartialRows() {
        // Every width exercises the same 15/16 moving-pixel boundary with a different row tail.
        for width in 16...19 {
            for moving in [15, 16] {
                let truth = [UInt8](repeating: 0, count: 4 * width)
                var start = truth, end = truth, classic = truth, neural = truth
                for x in 0..<width {
                    let i = x * 4
                    let channel = i + x % 3
                    // Move just one channel in either direction. Start from the right
                    // so the last pixel always counts, even on a short row.
                    let change: UInt8 = x >= width - moving ? 3 : 2
                    if x.isMultiple(of: 2) { start[channel] = change } else { end[channel] = change }
                    start[i + 3] = 255
                    classic[i + 3] = 255
                    classic[i] = 1; classic[i + 1] = 2; classic[i + 2] = 3
                    neural[channel] = 255
                }
                let scores = Eval.artifactScores(a: start, b: truth, c: end, classic: classic, neural: neural,
                                                 fade: truth, width: width, height: 1)
                for score in [scores.classic, scores.neural] {
                    XCTAssertEqual(score.movingPixels, moving)
                    XCTAssertEqual(score.movingTiles, moving == 16 ? 1 : 0)
                    XCTAssertEqual(score.worseTiles, score.movingTiles)
                    XCTAssertNil(score.hudMaxError)
                }
                XCTAssertEqual(scores.classic.movingSquaredError, Int64(moving * 14))
                XCTAssertEqual(scores.neural.movingSquaredError, Int64(moving * 255 * 255))
                XCTAssertEqual(scores.classic.worstTilePSNRSum.bitPattern,
                               (moving == 16 ? Eval.psnr(classic, truth) : 0).bitPattern)
                XCTAssertEqual(scores.neural.worstTilePSNRSum.bitPattern,
                               (moving == 16 ? Eval.psnr(neural, truth) : 0).bitPattern)
            }
        }
    }

    func testStaticRangeIncludesMiddleFrameAndIgnoresAlpha() {
        for width in 1...7 {
            let start = [UInt8](repeating: 0, count: width * 4)
            var end = start, truth = start, prediction = start
            let last = start.count - 4
            end[last] = 2
            end[last + 3] = 255
            prediction[last + 2] = 19
            prediction[last + 3] = 255
            for value: UInt8 in [2, 3] {
                truth[last] = value
                let scores = Eval.artifactScores(a: start, b: truth, c: end, classic: prediction, neural: truth,
                                                 fade: end, width: width, height: 1)
                XCTAssertEqual(scores.classic.movingPixels, 0)
                XCTAssertEqual(scores.classic.hudMaxError, value == 2 ? 19 : nil)
                XCTAssertEqual(scores.neural.hudMaxError, value == 2 ? 0 : nil)
            }
        }
    }

    func testFullTileMaximumSquaredError() {
        let dark = [UInt8](repeating: 0, count: 64 * 64 * 4)
        let light = [UInt8](repeating: 255, count: dark.count)
        let scores = Eval.artifactScores(a: light, b: dark, c: dark, classic: light, neural: light,
                                         fade: light, width: 64, height: 64)
        for score in [scores.classic, scores.neural] {
            XCTAssertEqual(score.movingSquaredError, 64 * 64 * 3 * 255 * 255)
            XCTAssertEqual(score.movingPixels, 4096)
            XCTAssertEqual(score.worseTiles, 0)
        }
        XCTAssertEqual(scores.classicPSNR, 0)
        XCTAssertEqual(scores.neuralPSNR, 0)
        XCTAssertEqual(scores.fadePSNR, 0)
    }

    func testArtifactMetricsOnSyntheticMovingAndStaticTiles() {
        let tileSize = 64
        let movingTiles = 21
        let staticTileStart = tileSize * movingTiles
        let width = staticTileStart + 16
        var start: [UInt8] = [], truth: [UInt8] = [], end: [UInt8] = []
        var classic: [UInt8] = [], neural: [UInt8] = [], fade: [UInt8] = []

        func appendPixel(_ value: Int, alpha: UInt8 = 255, to buffer: inout [UInt8]) {
            let channel = UInt8(value)
            buffer.append(contentsOf: [channel, channel, channel, alpha])
        }

        for x in 0..<width {
            let tile = x / tileSize
            let isHUD = x >= staticTileStart
            let stillPixelInMovingTile = x == 2 * tileSize
            let midpoint = isHUD ? 80 : 32
            let first: Int, last: Int
            if isHUD || stillPixelInMovingTile {
                first = midpoint
                last = midpoint
            } else if tile == 2 {
                // Repeating the first frame beats crossfade here.
                first = 30
                last = 50
            } else {
                first = 16
                last = 56
            }

            let (classicError, neuralError) = switch tile {
            case 0: (16, 8)
            case 1: (12, 6)
            case movingTiles: (0, 0)
            default: (4, 2)
            }
            // This stationary pixel is excluded from moving PSNR but included in its tile's score.
            appendPixel(midpoint + (stillPixelInMovingTile ? 40 : classicError), alpha: 0, to: &classic)
            appendPixel(midpoint + (stillPixelInMovingTile ? 0 : neuralError), alpha: 0, to: &neural)
            appendPixel(first, to: &start)
            appendPixel(midpoint, to: &truth)
            appendPixel(last, to: &end)
            appendPixel((first + last) / 2, to: &fade)
        }
        classic[staticTileStart * 4 + 1] = 67
        neural[staticTileStart * 4 + 2] = 87

        let scores = Eval.artifactScores(a: start, b: truth, c: end, classic: classic, neural: neural,
                                         fade: fade, width: width, height: 1)
        XCTAssertEqual(scores.classicPSNR, Eval.psnr(classic, truth))
        XCTAssertEqual(scores.neuralPSNR, Eval.psnr(neural, truth))
        XCTAssertEqual(scores.fadePSNR, Eval.psnr(fade, truth))

        let movingPixels = staticTileStart - 1
        let ordinaryMovingPixels = movingPixels - 2 * tileSize

        func check(_ score: Eval.ArtifactScore, worst: Double, secondWorst: Double, ordinary: Double,
                   worseTiles: Int, hudMaxError: Int, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(score.movingPixels, movingPixels, file: file, line: line)
            XCTAssertEqual(score.movingTiles, movingTiles, file: file, line: line)
            XCTAssertEqual(score.framesWithMovingTiles, 1, file: file, line: line)

            let expectedMSE = (Double(tileSize) * (worst * worst + secondWorst * secondWorst)
                               + Double(ordinaryMovingPixels) * ordinary * ordinary) / Double(movingPixels)
            let mse = Double(score.movingSquaredError) / Double(score.movingPixels * 3)
            XCTAssertEqual(10 * log10(255 * 255 / mse), 10 * log10(255 * 255 / expectedMSE),
                           accuracy: 1e-9, file: file, line: line)

            // Five percent of 21 tiles rounds up to two. Average their individual PSNR scores.
            let tail = (20 * log10(255 / worst) + 20 * log10(255 / secondWorst)) / 2
            XCTAssertEqual(score.worstTilePSNRSum / Double(score.framesWithMovingTiles), tail,
                           accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(Double(score.worseTiles) / Double(score.movingTiles),
                           Double(worseTiles) / Double(movingTiles), accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(score.hudMaxError, hudMaxError, file: file, line: line)
        }

        check(scores.classic, worst: 16, secondWorst: 12, ordinary: 4, worseTiles: 3, hudMaxError: 13)
        check(scores.neural, worst: 8, secondWorst: 6, ordinary: 2, worseTiles: 2, hudMaxError: 7)
    }
}
