import simd
import XCTest
@testable import Midframe

final class Wave9Tests: XCTestCase {
    func testGlobalMotionRanksMultiTileBackgroundAheadOfSingleStaticTile() {
        let gm = GlobalMotion()
        let n = GlobalMotion.tileSize
        let tileLen = n * n
        let tileCount = 5
        var tilesA = [Float](repeating: 0, count: tileCount * tileLen)
        var tilesB = [Float](repeating: 0, count: tileCount * tileLen)

        func textureValue(_ x: Int, _ y: Int) -> Float {
            let fx = Float(x), fy = Float(y)
            return 0.5
                + 0.22 * sin(fx * 0.13 + fy * 0.07)
                + 0.18 * cos(fx * 0.29 - fy * 0.19)
                + 0.10 * sin(fx * 0.53 + fy * 0.41)
        }

        // Tile 0 (center): static foreground character/HUD (maxDiff == 0 → single-tile strength 1.0).
        // Tiles 1..4 (corners): textured background panning by +16 half-res px (+32 full-res px).
        let panHalfRes = 16
        for tile in 0..<tileCount {
            let base = tile * tileLen
            let shift = tile == 0 ? 0 : panHalfRes
            for y in 0..<n {
                for x in 0..<n {
                    tilesA[base + y * n + x] = textureValue(x + tile * 17, y + tile * 13)
                    tilesB[base + y * n + x] = textureValue(x - shift + tile * 17, y + tile * 13)
                }
            }
        }

        let motions = tilesA.withUnsafeBufferPointer { ptrA in
            tilesB.withUnsafeBufferPointer { ptrB in
                gm.estimate(tilesA: ptrA.baseAddress!, tilesB: ptrB.baseAddress!, count: tileCount,
                            tileSetIDA: 1, tileSetIDB: 2)
            }
        }

        XCTAssertGreaterThanOrEqual(motions.count, 2)
        XCTAssertEqual(motions[0].x, Float(panHalfRes * 2), accuracy: 1.5,
                       "4 panning background tiles should rank ahead of 1 static foreground tile")
        XCTAssertEqual(motions[0].y, 0, accuracy: 1.5)
        XCTAssertEqual(simd_length(motions[1]), 0, accuracy: 0.5)
    }
}
