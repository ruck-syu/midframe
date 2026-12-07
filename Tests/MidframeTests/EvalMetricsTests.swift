import XCTest
@testable import Midframe

final class EvalMetricsTests: XCTestCase {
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
