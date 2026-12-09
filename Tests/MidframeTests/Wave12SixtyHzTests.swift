import XCTest
@testable import Midframe

final class Wave12SixtyHzTests: XCTestCase {
    func testNormalSourceCadenceAndCaptureLatencyDoNotActivateRelief() {
        var relief = Session.GPUContentionRelief()
        for sourceFPS in [40.0, 50.0, 60.0] {
            XCTAssertFalse(update(&relief, captureLatencyMs: 15, sourceFPS: sourceFPS), "\(sourceFPS) fps")
        }
        XCTAssertFalse(update(&relief, captureLatencyMs: 18.3, sourceFPS: 78))
    }

    func testReliefStillRespondsToOverload() {
        var relief = Session.GPUContentionRelief()
        XCTAssertTrue(update(&relief, drawableWaitMs: 3.6))
        relief.reset()
        XCTAssertTrue(update(&relief, drawableMisses: 1))
        relief.reset()
        XCTAssertTrue(update(&relief, captureLatencyMs: 18.5))
        relief.reset()
        XCTAssertTrue(update(&relief, sourceFPS: 78.1))
    }

    func testReliefRecoversAtSixtyFPSWithCleanCaptureLatency() {
        var relief = Session.GPUContentionRelief()
        XCTAssertTrue(update(&relief, drawableMisses: 1))
        for _ in 0..<5 { XCTAssertTrue(update(&relief, captureLatencyMs: 9.9)) }
        XCTAssertTrue(update(&relief, captureLatencyMs: 10))
        for _ in 0..<5 { XCTAssertTrue(update(&relief, captureLatencyMs: 9.9)) }
        XCTAssertFalse(update(&relief, captureLatencyMs: 9.9))
    }

    func testNativeCadencePresentsEachSourceFrameAtBothFixedMultipliers() {
        let refresh = 1.0 / 60
        let readyLatency = 0.010
        let sourceOffset = 0.002
        let firstMeasuredTick = 2 * 60

        for multiplier in [2, 3] {
            var pacer = Pacer(multiplier: multiplier)
            for tick in 4..<(4 * 60) {
                let target = Double(tick) * refresh
                let leadJitter = tick.isMultiple(of: 2) ? 0.001 : -0.001
                let now = target - refresh + leadJitter
                let latest = Int(floor((now - readyLatency - sourceOffset) / refresh))
                let times = (max(0, latest - 4)...latest).map { Double($0) * refresh + sourceOffset }
                pacer.updateDelay(interval: refresh, readyLatency: readyLatency, now: now, target: target,
                                  refresh: refresh, times: times)

                guard tick >= firstMeasuredTick else { continue }
                let context = "\(multiplier)×, tick \(tick)"
                XCTAssertEqual(pacer.lockedRefresh, refresh, context)
                XCTAssertEqual(pacer.intervalPart, 0, context)
                XCTAssertEqual(latest, tick - 2, context)
                XCTAssertEqual(pacer.decide(times: times, contentTime: target - pacer.delay),
                               .single(index: times.count - 1, kind: .source), context)
            }
        }
    }

    func testNeuralDeadlineBudgetUsesDisplayFloorAndSourcePeriod() {
        for sourceFPS in [40.0, 50.0, 55.0] {
            let period = 1 / sourceFPS
            XCTAssertEqual(Session.neuralDeadlineBudget(period: period, maxFPS: 60), 0.85 / 60, accuracy: 1e-9)
            XCTAssertEqual(Session.neuralDeadlineBudget(period: period, maxFPS: 120), period * 0.50, accuracy: 1e-9)
        }
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 120, maxFPS: 120), 0.85 / 120, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 75, maxFPS: 30), 0.0145, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 120, maxFPS: 0), 0.006, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 24, maxFPS: 60), 0.018, accuracy: 1e-9)
    }

    private func update(_ relief: inout Session.GPUContentionRelief, drawableWaitMs: Double = 1,
                        drawableMisses: Int = 0, captureLatencyMs: Double = 5, sourceFPS: Double = 60) -> Bool {
        relief.update(drawableWaitMs: drawableWaitMs, drawableMisses: drawableMisses, flowMs: 3,
                      captureLatencyMs: captureLatencyMs, sourceFPS: sourceFPS, maxFPS: 60)
    }
}
