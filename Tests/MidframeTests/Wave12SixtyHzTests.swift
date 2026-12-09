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

    func testNativeCadencePresentsEachSourceFrameInAutoAndAtFixedMultipliers() {
        let refresh = 1.0 / 60
        let readyLatency = 0.010
        let sourceOffset = 0.002
        let firstMeasuredTick = 2 * 60

        for multiplier in [0, 2, 3] {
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
                let context = "multiplier \(multiplier), tick \(tick)"
                XCTAssertTrue(pacer.isNativePassthrough, context)
                XCTAssertEqual(pacer.lockedRefresh, refresh, context)
                XCTAssertEqual(pacer.intervalPart, 0, context)
                XCTAssertEqual(latest, tick - 2, context)
                XCTAssertEqual(pacer.decide(times: times, contentTime: target - pacer.delay),
                               .single(index: times.count - 1, kind: .source), context)
            }
        }
    }

    func testFixedMultiplierUsesEachSixtyHzSourceTickAndFillsReadyDrops() {
        let refresh = 1.0 / 60
        let firstMeasuredTick = 2 * 60
        let endTick = firstMeasuredTick + 1500

        for (fps, dropEvery) in [(59, 60), (58, 30), (50, 6), (45, 4), (60, 120)] {
            let capturedTicks = (0..<endTick).filter { $0 == 0 || !$0.isMultiple(of: dropEvery) }
            let captureTimes = capturedTicks.map { Double($0) * refresh }
            for readyLatency in [0.004, 0.010, 0.0125] {
                var pacer = Pacer(multiplier: 2)
                var source = 0, generated = 0, holds = 0, lockChanges = 0
                var lastNative = fps == 60
                var readyCount = 0
                let context = "\(fps) fps at \(readyLatency * 1000) ms"

                func readyFrames(at deadline: Double) -> [Double] {
                    while readyCount < captureTimes.count, captureTimes[readyCount] + readyLatency <= deadline {
                        readyCount += 1
                    }
                    return Array(captureTimes[max(0, readyCount - 5)..<readyCount])
                }

                for tick in 1..<endTick {
                    let target = Double(tick) * refresh
                    let now = target - refresh
                    var times = readyFrames(at: now)
                    guard !times.isEmpty else { continue }
                    pacer.updateDelay(interval: 1 / Double(fps), readyLatency: readyLatency, now: now,
                                      target: target, refresh: refresh, times: times)
                    let contentTime = target - pacer.delay
                    var decision = pacer.decide(times: times, contentTime: contentTime)
                    if case .single(_, .held) = decision {
                        // Session can latch a successor up until its 3.8 ms render budget.
                        times = readyFrames(at: target - 0.0038)
                        decision = pacer.decide(times: times, contentTime: contentTime)
                    }
                    if case .single(_, .held) = decision { pacer.noteStarved() }
                    else { pacer.noteFed() }

                    guard tick >= firstMeasuredTick else { continue }
                    let expectedTick = tick - 2
                    let expectedTime = Double(expectedTick) * refresh
                    let message = "\(context), tick \(tick)"
                    XCTAssertEqual(pacer.intervalPart, 0, message)
                    if pacer.isNativePassthrough != lastNative { lockChanges += 1 }
                    lastNative = pacer.isNativePassthrough
                    switch decision {
                    case .single(let index, .source):
                        source += 1
                        XCTAssertEqual(times[index], expectedTime, accuracy: 1e-8, message)
                    case .interpolate(let a, let b, let t):
                        generated += 1
                        XCTAssertEqual(t, 0.5, message)
                        XCTAssertEqual(times[a], expectedTime - refresh, accuracy: 1e-8, message)
                        XCTAssertEqual(times[b], expectedTime + refresh, accuracy: 1e-8, message)
                    case .single(_, .held):
                        holds += 1
                    default:
                        XCTFail("Unexpected pacing decision for \(message)")
                    }
                }

                let expectedDrops = ((firstMeasuredTick - 2)..<(endTick - 2)).filter {
                    $0.isMultiple(of: dropEvery)
                }.count
                XCTAssertEqual(source, endTick - firstMeasuredTick - expectedDrops, context)
                XCTAssertEqual(generated, expectedDrops, context)
                XCTAssertEqual(holds, 0, context)
                XCTAssertEqual(lockChanges, 0, context)
                print("60 Hz 2×, \(context): \(source) source, \(generated) generated, \(holds) held, \(lockChanges) lock changes")
            }
        }
    }

    func testPanelCappedDelayStaysOnGridUnderReadyLatencyJitter() {
        let refresh = 1.0 / 60
        let cycleTicks = 3 * 60
        let endTick = 50 * 60

        func latency(at tick: Int) -> Double {
            0.0125 + 0.001 * sin(2 * .pi * Double(tick) / Double(cycleTicks))
        }

        for (fps, dropEvery) in [(50, 6), (45, 4)] {
            let capturedTicks = (0..<endTick).filter { $0 == 0 || !$0.isMultiple(of: dropEvery) }
            let captureTimes = capturedTicks.map { Double($0) * refresh }
            let readyTimes = zip(capturedTicks, captureTimes).map { $1 + latency(at: $0) }
            var pacer = Pacer(multiplier: 2)
            var readyCount = 0
            var previousPresentation: Double?
            var repeatsOrSkips = 0
            var offGridTicks = 0
            var lateStepUps = 0
            var earlyStepDowns = 0
            var holds = 0
            var measuredSteps: Set<Int> = []
            var lastRequiredThreeSteps: Int?

            func readyFrames(at deadline: Double) -> [Double] {
                while readyCount < readyTimes.count, readyTimes[readyCount] <= deadline {
                    readyCount += 1
                }
                return Array(captureTimes[max(0, readyCount - 5)..<readyCount])
            }

            for tick in 2..<endTick {
                let target = Double(tick) * refresh
                // Put the readiness budget across the two-refresh boundary during each cycle.
                let now = target - refresh - 0.0025
                var times = readyFrames(at: now)
                pacer.updateDelay(interval: 1 / Double(fps), readyLatency: latency(at: tick), now: now,
                                  target: target, refresh: refresh, times: times)
                let budget = pacer.intervalPart + pacer.readyPart + pacer.leadPart + pacer.jitterMargin
                let contentTime = target - pacer.delay
                if case .single(_, .held) = pacer.decide(times: times, contentTime: contentTime) {
                    times = readyFrames(at: target - 0.0038)
                }
                let presented: Double
                switch pacer.decide(times: times, contentTime: contentTime) {
                case .single(let index, .source):
                    pacer.noteFed()
                    presented = times[index]
                case .interpolate(let a, let b, let t):
                    pacer.noteFed()
                    presented = times[a] + t * (times[b] - times[a])
                case .single(let index, .held):
                    pacer.noteStarved()
                    if tick >= 120 { holds += 1 }
                    presented = times[index]
                default:
                    XCTFail("Missing pacing decision at \(fps) fps, tick \(tick)")
                    continue
                }

                guard tick >= 120 else { continue }
                let delaySteps = pacer.delay / refresh
                let steps = Int(delaySteps.rounded())
                if abs(delaySteps - Double(steps)) > 1e-6 { offGridTicks += 1 }
                measuredSteps.insert(steps)
                if budget > 2 * refresh + refresh * 1e-6 {
                    lastRequiredThreeSteps = tick
                    if steps < 3 { lateStepUps += 1 }
                } else if let lastRequiredThreeSteps, tick - lastRequiredThreeSteps < 60, steps < 3 {
                    earlyStepDowns += 1
                }
                if let previousPresentation, abs(presented - previousPresentation - refresh) > 1e-6 {
                    repeatsOrSkips += 1
                }
                previousPresentation = presented
            }

            XCTAssertEqual(measuredSteps, [2, 3], "\(fps) fps must exercise both delay steps")
            XCTAssertEqual(offGridTicks, 0, "\(fps) fps off-grid ticks")
            XCTAssertEqual(lateStepUps, 0, "\(fps) fps ticks below required delay")
            XCTAssertEqual(earlyStepDowns, 0, "\(fps) fps ticks below required hold time")
            XCTAssertEqual(holds, 0, "\(fps) fps held frames")
            XCTAssertLessThanOrEqual(repeatsOrSkips, 2 * (endTick / cycleTicks), "\(fps) fps repeats or skips")
        }
    }

    func testSixtyToThirtyFPSHandoffDoesNotRepeatNewFramesEarly() {
        let refresh = 1.0 / 60
        let readyLatency = 0.004
        let switchTick = 10 * 60
        let endTick = 20 * 60
        let captureTimes = (0..<endTick).filter { $0 < switchTick || $0.isMultiple(of: 2) }
            .map { Double($0) * refresh }
        var pacer = Pacer(multiplier: 2)
        var readyCount = 0
        var previousPresentation: Double?
        var repeatsOrSkips = 0

        for tick in 2..<endTick {
            let target = Double(tick) * refresh
            let now = target - refresh
            while readyCount < captureTimes.count, captureTimes[readyCount] + readyLatency <= now {
                readyCount += 1
            }
            let recentTimes = captureTimes[max(0, readyCount - 9)..<readyCount]
            let gaps = zip(recentTimes, recentTimes.dropFirst()).map { $1 - $0 }.sorted()
            let interval = gaps.isEmpty ? refresh : gaps[gaps.count / 2]
            let times = Array(recentTimes.suffix(5))
            pacer.updateDelay(interval: interval, readyLatency: readyLatency, now: now,
                              target: target, refresh: refresh, times: times)
            let presented: Double
            switch pacer.decide(times: times, contentTime: target - pacer.delay) {
            case .single(let index, .source):
                pacer.noteFed()
                presented = times[index]
            case .interpolate(let a, let b, let t):
                pacer.noteFed()
                presented = times[a] + t * (times[b] - times[a])
            case .single(let index, .held):
                pacer.noteStarved()
                presented = times[index]
            default:
                XCTFail("Missing pacing decision at tick \(tick)")
                continue
            }

            if tick == switchTick { XCTAssertTrue(pacer.isNativePassthrough) }
            if tick >= switchTick, let previousPresentation,
               abs(presented - previousPresentation - refresh) > 1e-6 {
                repeatsOrSkips += 1
            }
            previousPresentation = presented
        }

        XCTAssertEqual(pacer.lockedRefresh, refresh)
        XCTAssertEqual(pacer.intervalPart, refresh)
        XCTAssertFalse(pacer.isNativePassthrough)
        XCTAssertLessThanOrEqual(repeatsOrSkips, 4)
    }

    func testNativeLockRejectsTwoMissesAndRelocksAtThirtyFPS() {
        let refresh = 1.0 / 60
        let readyLatency = 0.010
        var pacer = Pacer(multiplier: 2)
        var history = [Double]()

        func push(_ tick: Int) {
            let newest = Double(tick) * refresh
            history.append(newest)
            if history.count > 5 { history.removeFirst() }
            let interval = tick < 124 ? refresh : 2 * refresh
            pacer.updateDelay(interval: interval, readyLatency: readyLatency, now: newest + refresh,
                              target: newest + 2 * refresh, refresh: refresh, times: history)
        }

        for tick in 0..<120 { push(tick) }
        XCTAssertTrue(pacer.isNativePassthrough)
        push(121)
        XCTAssertTrue(pacer.isNativePassthrough)
        XCTAssertEqual(pacer.decide(times: history, contentTime: 120 * refresh),
                       .interpolate(a: 3, b: 4, t: 0.5))
        push(123)
        XCTAssertFalse(pacer.isNativePassthrough)
        XCTAssertEqual(pacer.lockedRefresh, 0)

        for tick in stride(from: 125, through: 195, by: 2) { push(tick) }
        XCTAssertFalse(pacer.isNativePassthrough)
        XCTAssertEqual(pacer.lockedRefresh, refresh)
        XCTAssertEqual(pacer.intervalPart, refresh)
    }

    func testThreeTimesOnSixtyHzUsesTwoStepsInATwoRefreshGap() {
        let refresh = 1.0 / 60
        let interval = 2 * refresh
        for readyLatency in [0.004, 0.010, 0.0125] {
            var pacer = Pacer(multiplier: 3)
            var errors = 0
            for tick in 2..<240 {
                let target = Double(tick) * refresh
                let now = target - refresh
                let latest = Int(floor((now - readyLatency) / interval))
                let first = max(0, latest - 4)
                let times = (first...latest).map { Double($0) * interval }
                pacer.updateDelay(interval: interval, readyLatency: readyLatency, now: now,
                                  target: target, refresh: refresh, times: times)
                guard tick >= 120 else { continue }
                let contentTick = tick - 3
                let index = contentTick / 2 - first
                let expected: Pacer.Decision = contentTick.isMultiple(of: 2)
                    ? .single(index: index, kind: .source) : .interpolate(a: index, b: index + 1, t: 0.5)
                if pacer.decide(times: times, contentTime: target - pacer.delay) != expected { errors += 1 }
            }
            XCTAssertEqual(pacer.intervalPart, refresh)
            XCTAssertEqual(errors, 0, "\(readyLatency * 1000) ms")
        }
    }

    func testNativePassthroughNeuralPolicyResumesWhenCadenceUnlocks() {
        XCTAssertFalse(Capture.shouldRunNeural(enabled: true, relief: false, nativePassthrough: true))
        XCTAssertTrue(Capture.shouldRunNeural(enabled: true, relief: false, nativePassthrough: false))
        XCTAssertFalse(Capture.shouldRunNeural(enabled: false, relief: false, nativePassthrough: false))
        XCTAssertFalse(Capture.shouldRunNeural(enabled: true, relief: true, nativePassthrough: false))
    }

    func testNeuralDeadlineBudgetUsesDisplayFloorAndSourcePeriod() {
        for sourceFPS in [40.0, 50.0, 55.0] {
            let period = 1 / sourceFPS
            XCTAssertEqual(Session.neuralDeadlineBudget(period: period, maxFPS: 60), 0.95 / 60, accuracy: 1e-9)
            XCTAssertEqual(Session.neuralDeadlineBudget(period: period, maxFPS: 120), period * 0.50, accuracy: 1e-9)
        }
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 60, maxFPS: 120), 0.50 / 60, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 120, maxFPS: 120), 0.95 / 120, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 75, maxFPS: 30), 0.0165, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 120, maxFPS: 0), 0.006, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 36, maxFPS: 60), 0.95 / 60, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 35, maxFPS: 60), 0.65 / 35, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 30, maxFPS: 60), 0.65 / 30, accuracy: 1e-9)
        XCTAssertEqual(Session.neuralDeadlineBudget(period: 1.0 / 24, maxFPS: 60), 0.022, accuracy: 1e-9)
    }

    private func update(_ relief: inout Session.GPUContentionRelief, drawableWaitMs: Double = 1,
                        drawableMisses: Int = 0, captureLatencyMs: Double = 5, sourceFPS: Double = 60) -> Bool {
        relief.update(drawableWaitMs: drawableWaitMs, drawableMisses: drawableMisses, flowMs: 3,
                      captureLatencyMs: captureLatencyMs, sourceFPS: sourceFPS, maxFPS: 60)
    }
}
