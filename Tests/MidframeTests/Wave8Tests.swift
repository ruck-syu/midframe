import XCTest
@testable import Midframe

final class Wave8Tests: XCTestCase {
    func testReliefActivatesOnAnyOverloadMetric() {
        let overloads: [(drawableWaitMs: Double, flowMs: Double, captureLatencyMs: Double, sourceFPS: Double)] = [
            (3.6, 3, 5, 60),
            (1, 5.1, 5, 60),
            (1, 3, 12.1, 60),
            (1, 3, 5, 80),
        ]
        for overload in overloads {
            var relief = Session.GPUContentionRelief()
            XCTAssertTrue(update(&relief, drawableWaitMs: overload.drawableWaitMs, flowMs: overload.flowMs,
                                 captureLatencyMs: overload.captureLatencyMs, sourceFPS: overload.sourceFPS),
                          "Expected relief for \(overload)")
            XCTAssertTrue(relief.isActive)
        }

        var missRelief = Session.GPUContentionRelief()
        XCTAssertTrue(update(&missRelief, drawableMisses: 1))
        XCTAssertTrue(missRelief.isActive)

        var cleanRelief = Session.GPUContentionRelief()
        XCTAssertFalse(update(&cleanRelief, drawableWaitMs: 3.5, flowMs: 5, captureLatencyMs: 12, sourceFPS: 78))
    }

    func testReliefReleasesOnSixthCleanWindow() {
        var relief = Session.GPUContentionRelief()
        XCTAssertTrue(update(&relief, drawableWaitMs: 4))
        for _ in 0..<5 { XCTAssertTrue(update(&relief)) }
        XCTAssertFalse(update(&relief))
        XCTAssertFalse(relief.isActive)
    }

    func testMidBandWindowRestartsCleanStreak() {
        let midBandWindows: [(drawableWaitMs: Double, sourceFPS: Double)] = [(2.5, 60), (1, 72)]
        for window in midBandWindows {
            var relief = Session.GPUContentionRelief()
            XCTAssertTrue(update(&relief, drawableWaitMs: 4))
            for _ in 0..<5 { XCTAssertTrue(update(&relief)) }
            XCTAssertTrue(update(&relief, drawableWaitMs: window.drawableWaitMs, sourceFPS: window.sourceFPS))
            for _ in 0..<5 { XCTAssertTrue(update(&relief)) }
            XCTAssertFalse(update(&relief))
        }
    }

    func testResetClearsReliefAndCleanStreak() {
        var relief = Session.GPUContentionRelief()
        XCTAssertTrue(update(&relief, drawableWaitMs: 4))
        for _ in 0..<5 { XCTAssertTrue(update(&relief)) }

        relief.reset()

        XCTAssertFalse(relief.isActive)
        XCTAssertFalse(update(&relief))
        XCTAssertTrue(update(&relief, drawableWaitMs: 4))
        for _ in 0..<5 { XCTAssertTrue(update(&relief)) }
        XCTAssertFalse(update(&relief))
    }

    func testOnlyStaleGameSamplesAfterTheFirstFrameAreDropped() {
        XCTAssertTrue(Capture.shouldDropStaleGameSample(content: .games, hasPrevious: true, arrivalLag: 0.031,
                                                        consecutiveDrops: 0))
        XCTAssertTrue(Capture.shouldDropStaleGameSample(content: .games, hasPrevious: true, arrivalLag: 0.031,
                                                        consecutiveDrops: 1))
        XCTAssertFalse(Capture.shouldDropStaleGameSample(content: .games, hasPrevious: true, arrivalLag: 0.031,
                                                         consecutiveDrops: 2))
        for lag in [-0.001, 0, 0.029, 0.030] {
            XCTAssertFalse(Capture.shouldDropStaleGameSample(content: .games, hasPrevious: true, arrivalLag: lag))
        }
        XCTAssertFalse(Capture.shouldDropStaleGameSample(content: .games, hasPrevious: false, arrivalLag: 0.055))
        for content in [ContentType.video, .anime] {
            XCTAssertFalse(Capture.shouldDropStaleGameSample(content: content, hasPrevious: true, arrivalLag: 0.055))
        }
    }

    private func update(_ relief: inout Session.GPUContentionRelief, drawableWaitMs: Double = 1,
                        drawableMisses: Int = 0, flowMs: Double = 3, captureLatencyMs: Double = 5,
                        sourceFPS: Double = 60) -> Bool {
        relief.update(drawableWaitMs: drawableWaitMs, drawableMisses: drawableMisses, flowMs: flowMs,
                      captureLatencyMs: captureLatencyMs, sourceFPS: sourceFPS, maxFPS: 120)
    }
}
