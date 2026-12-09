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

    func testLowFPSGamesTolerateModerateFlowWithoutFalseRelief() {
        var relief = Session.GPUContentionRelief()
        // At 30 fps (33 ms budget), 5.2-7.9 ms flow with zero wait/misses should not trigger relief.
        XCTAssertFalse(relief.update(drawableWaitMs: 0.1, drawableMisses: 0, flowMs: 5.5,
                                     captureLatencyMs: 1.0, sourceFPS: 30, maxFPS: 120))
        XCTAssertFalse(relief.update(drawableWaitMs: 0.1, drawableMisses: 0, flowMs: 7.9,
                                     captureLatencyMs: 1.0, sourceFPS: 30, maxFPS: 120))
        // Above 8 ms flow or any drawable miss still activates relief immediately.
        XCTAssertTrue(relief.update(drawableWaitMs: 0.1, drawableMisses: 0, flowMs: 8.1,
                                    captureLatencyMs: 1.0, sourceFPS: 30, maxFPS: 120))
        // Clean exit allows up to < 5.5 ms flow at 30 fps.
        for _ in 0..<5 {
            XCTAssertTrue(relief.update(drawableWaitMs: 0.2, drawableMisses: 0, flowMs: 4.5,
                                        captureLatencyMs: 1.0, sourceFPS: 30, maxFPS: 120))
        }
        XCTAssertFalse(relief.update(drawableWaitMs: 0.2, drawableMisses: 0, flowMs: 4.5,
                                     captureLatencyMs: 1.0, sourceFPS: 30, maxFPS: 120))
    }

    func testGameCaptureFPSDownscalesFor30FPSAndIdle() {
        var steady = 0
        XCTAssertEqual(Session.nextGameCaptureFPS(current: 120, maxFPS: 120, sourceFPS: 30, idle: false, steadyWindows: &steady), 120)
        XCTAssertEqual(Session.nextGameCaptureFPS(current: 120, maxFPS: 120, sourceFPS: 30, idle: false, steadyWindows: &steady), 120)
        XCTAssertEqual(Session.nextGameCaptureFPS(current: 120, maxFPS: 120, sourceFPS: 30, idle: false, steadyWindows: &steady), 60)
        // A single 36 fps jitter bin on a 30 fps game stays at 60 Hz without flapping.
        XCTAssertEqual(Session.nextGameCaptureFPS(current: 60, maxFPS: 120, sourceFPS: 36, idle: false, steadyWindows: &steady), 60)
        // Idle static screen drops capture to 30 Hz immediately.
        XCTAssertEqual(Session.nextGameCaptureFPS(current: 60, maxFPS: 120, sourceFPS: 0, idle: true, steadyWindows: &steady), 30)
        // High-FPS gameplay snaps straight back to 120 Hz.
        XCTAssertEqual(Session.nextGameCaptureFPS(current: 60, maxFPS: 120, sourceFPS: 58, idle: false, steadyWindows: &steady), 120)
    }

    func testGameCaptureFPSDropsTo30WhenIdleOn60HzDisplay() {
        var steady = 0
        let active = Session.nextGameCaptureFPS(current: 60, maxFPS: 60, sourceFPS: 30,
                                                idle: false, steadyWindows: &steady)
        XCTAssertEqual(active, 60)
        let idle = Session.nextGameCaptureFPS(current: active, maxFPS: 60, sourceFPS: 0,
                                              idle: true, steadyWindows: &steady)
        XCTAssertEqual(idle, 30)
        XCTAssertEqual(Session.nextGameCaptureFPS(current: idle, maxFPS: 60, sourceFPS: 30,
                                                  idle: false, steadyWindows: &steady), 60)
    }

    func testGameDisplayFPSDownscalesFor2x30FPS() {
        var steady = 0
        var uneven = 0
        for _ in 0..<2 {
            XCTAssertEqual(Session.nextGameDisplayFPS(current: 120, maxFPS: 120, multiplier: 2,
                                                      sourceFPS: 30, evenCadence: true, reliefActive: false,
                                                      steadyWindows: &steady, unevenWindows: &uneven), 120)
        }
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 120, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 30, evenCadence: true, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        // Brief FPS readout jitter stays at 60 Hz as long as the cadence remains even.
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 36, evenCadence: true, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        uneven = 1
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 45, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 120)
        XCTAssertEqual(steady, 0)
        XCTAssertEqual(uneven, 0)
    }

    func testGameDisplayFPSAutoHoldsCapUntilRecoveryOrIdle() {
        var steady = 2
        var uneven = 1
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 120, maxFPS: 120, multiplier: 0,
                                                  sourceFPS: 18, evenCadence: false, reliefActive: true,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        XCTAssertEqual(steady, 0)
        XCTAssertEqual(uneven, 0)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 0,
                                                  sourceFPS: 18, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 0,
                                                  sourceFPS: 28, evenCadence: false, reliefActive: true,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 0,
                                                  sourceFPS: 28, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 120)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 0,
                                                  sourceFPS: 1, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 120)
    }

    func testGameDisplayFPSUsesMaxFor2xWithUnevenCadence() {
        var steady = 2
        var uneven = 1
        for sourceFPS in [25.0, 27.0, 29.0, 26.0, 28.0, 30.0] {
            XCTAssertEqual(Session.nextGameDisplayFPS(current: 120, maxFPS: 120, multiplier: 2,
                                                      sourceFPS: sourceFPS, evenCadence: false, reliefActive: false,
                                                      steadyWindows: &steady, unevenWindows: &uneven), 120)
            XCTAssertEqual(steady, 0)
            XCTAssertEqual(uneven, 0)
        }
    }

    func testGameDisplayFPS2xToleratesOneUnevenWindowAt60Hz() {
        var steady = 3
        var uneven = 0
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 30, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        XCTAssertEqual(steady, 0)
        XCTAssertEqual(uneven, 1)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 30, evenCadence: true, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        XCTAssertEqual(uneven, 0)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 30, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 60)
        XCTAssertEqual(uneven, 1)
        XCTAssertEqual(Session.nextGameDisplayFPS(current: 60, maxFPS: 120, multiplier: 2,
                                                  sourceFPS: 30, evenCadence: false, reliefActive: false,
                                                  steadyWindows: &steady, unevenWindows: &uneven), 120)
        XCTAssertEqual(steady, 0)
        XCTAssertEqual(uneven, 0)
    }
}
