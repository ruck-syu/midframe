import Metal
import XCTest
@testable import Midframe

final class PacerTests: XCTestCase {
    func testUnlockedGameDelayBudgetsForFrequentSlowerFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("CapturedFrame requires a Metal texture")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: 1, height: 1, mipmapped: false)
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let store = FrameStore()
        let fast = 1.0 / 60, slow = 1.0 / 50
        let gaps = [0, fast, fast, slow, fast, slow, fast, fast, slow]
        var time = 0.0
        for (index, gap) in gaps.enumerated() {
            time += gap
            let frame = CapturedFrame(index: UInt64(index), texture: texture, displayTime: time,
                                      arrivalTime: time, aux: nil)
            store.push(frame, readyTime: time + 0.005)
        }

        let cadence = store.cadence()
        XCTAssertEqual(cadence.baseInterval, fast, accuracy: 1e-9)
        var pacer = Pacer(multiplier: 2)
        pacer.updateDelay(interval: cadence.gameInterval, readyLatency: cadence.readyLatency,
                          now: time, target: time)
        XCTAssertEqual(pacer.intervalPart, slow / 2, accuracy: 1e-9)
    }

    func testNewestFrameCanFillPhaseZeroWithoutSuccessor() {
        let interval = 1.0 / 30
        let times = [0, interval, 2 * interval]

        for multiplier in [2, 3] {
            var pacer = Pacer(multiplier: multiplier)
            let phase = interval / Double(multiplier)
            pacer.updateDelay(interval: interval, readyLatency: 0, now: 0, target: 0)
            XCTAssertEqual(pacer.decide(times: times, contentTime: times[2] + phase * 0.9),
                           .single(index: 2, kind: .source), "\(multiplier)× phase zero")
            XCTAssertEqual(pacer.decide(times: [times[2]], contentTime: times[2] + phase * 0.9),
                           .single(index: 0, kind: .source), "\(multiplier)× with just one retained frame")
            XCTAssertEqual(pacer.decide(times: times, contentTime: times[2] + phase * 1.1),
                           .single(index: 2, kind: .held), "\(multiplier)× after phase zero")
        }
    }

    func testCompatibleCadencesLockWithoutHoldsOrStepFlips() {
        for (sourceHz, displayHz, multiplier, content) in [
            (60, 120, 2, ContentType.games), (60, 120, 2, .video),
            (30, 60, 2, .games), (30, 120, 2, .games), (40, 120, 3, .games),
        ] {
            let interval = 1.0 / Double(sourceHz)
            let refresh = 1.0 / Double(displayHz)
            let grid = displayHz / sourceHz
            let ticksPerPhase = grid / multiplier
            let sourceOffset = 0.002
            let leadJitter = [-0.003, 0.003, -0.001, 0.001]
            let name = "\(sourceHz)→\(displayHz) Hz \(multiplier)× \(content.rawValue)"
            var pacer = Pacer(multiplier: multiplier, steady: content.steadyPacing)
            var steps = 0, holds = 0, flips = 0, cadenceErrors = 0, newestSources = 0
            var firstGridTick = 0
            let firstMeasuredTick = displayHz * 2

            for tick in 0..<(displayHz * 6) {
                let target = Double(tick) * refresh
                let now = target - refresh - leadJitter[tick % leadJitter.count]
                let latest = Int(floor((now - 0.014 - sourceOffset) / interval))
                guard latest >= 0 else { continue }
                let first = max(0, latest - 4)
                let times = (first...latest).map { Double($0) * interval + sourceOffset }
                pacer.updateDelay(interval: interval, readyLatency: 0.014, now: now, target: target,
                                  refresh: refresh, times: times)

                guard tick >= firstMeasuredTick else { continue }
                let contentTime = target - pacer.delay
                let decision = pacer.decide(times: times, contentTime: contentTime)
                if case .single(_, .held) = decision { holds += 1; pacer.noteStarved() }
                else { pacer.noteFed() }
                if tick == firstMeasuredTick {
                    steps = pacer.lockedSteps
                    firstGridTick = Int(((contentTime - sourceOffset) / refresh).rounded())
                }
                if pacer.lockedRefresh != refresh || pacer.lockedSteps != steps { flips += 1 }
                let gridTick = firstGridTick + tick - firstMeasuredTick
                let index = gridTick / grid - first
                let phase = gridTick % grid / ticksPerPhase
                let expected: Pacer.Decision = phase == 0 ? .single(index: index, kind: .source)
                    : .interpolate(a: index, b: index + 1, t: Double(phase) / Double(multiplier))
                if decision != expected || abs(contentTime - sourceOffset - Double(gridTick) * refresh) > 1e-6 {
                    cadenceErrors += 1
                }
                if decision == .single(index: times.count - 1, kind: .source) { newestSources += 1 }
            }

            XCTAssertGreaterThan(steps, 0, name)
            XCTAssertEqual(holds, 0, name)
            XCTAssertEqual(flips, 0, name)
            XCTAssertEqual(cadenceErrors, 0, name)
            XCTAssertEqual(pacer.intervalPart, Double(grid - ticksPerPhase) * refresh, accuracy: 1e-9, name)
            if sourceHz == 60 { XCTAssertGreaterThan(newestSources, 0, name) }
        }
    }

    func testCadenceLockSurvivesRefreshWobbleAndClearsOnRefreshChange() throws {
        let interval = 1.0 / 30
        let sourceOffset = 0.002
        func history(at now: Double) -> [Double] {
            let latest = Int(floor((now - 0.016 - sourceOffset) / interval))
            return ((latest - 4)...latest).map { Double($0) * interval + sourceOffset }
        }

        for (displayHz, wobble) in [(120, 0.00004), (60, 0.00008)] {
            let refresh = 1.0 / Double(displayHz)
            let peakTick = 2 * displayHz
            var pacer = Pacer(multiplier: 2)
            var firstLock: (tick: Int, refresh: Double, steps: Int)?
            var resets = 0, flips = 0, gridErrors = 0

            for tick in 0..<(4 * displayHz) {
                let measuredRefresh = refresh + (tick.isMultiple(of: 2) ? wobble : -wobble)
                let target = Double(tick) * refresh
                let now = target - measuredRefresh
                let readyLatency = tick == peakTick ? 0.016 : 0.014
                let times = history(at: now)
                pacer.updateDelay(interval: interval, readyLatency: readyLatency, now: now, target: target,
                                  refresh: measuredRefresh, times: times)

                if let firstLock {
                    if pacer.lockedRefresh != firstLock.refresh { resets += 1 }
                    if pacer.lockedSteps != firstLock.steps { flips += 1 }
                    let gridOffset = (target - pacer.delay - times.last!) / firstLock.refresh
                    if abs(gridOffset - gridOffset.rounded()) > 1e-6 { gridErrors += 1 }
                } else if pacer.lockedRefresh > 0 {
                    firstLock = (tick, pacer.lockedRefresh, pacer.lockedSteps)
                }
                if tick == peakTick + 1 {
                    XCTAssertEqual(pacer.readyPart, 0.016, accuracy: 1e-9, "\(displayHz) Hz peak survives wobble")
                }
            }

            let lock = try XCTUnwrap(firstLock, "\(displayHz) Hz acquires despite wobble")
            XCTAssertLessThanOrEqual(lock.tick, displayHz, "\(displayHz) Hz lock acquisition")
            XCTAssertGreaterThan(lock.steps, 0)
            XCTAssertEqual(resets, 0, "\(displayHz) Hz lock resets")
            XCTAssertEqual(flips, 0, "\(displayHz) Hz step flips")
            XCTAssertEqual(gridErrors, 0, "\(displayHz) Hz delay stays on the locked grid")

            if displayHz == 120 {
                let newRefresh = 1.0 / 60
                let now = 4.0
                pacer.updateDelay(interval: interval, readyLatency: 0.014, now: now, target: now + newRefresh,
                                  refresh: newRefresh, times: history(at: now))
                XCTAssertEqual(pacer.lockedRefresh, 0)
                XCTAssertEqual(pacer.lockedSteps, 0)
            }
        }
    }

    func testLockedDelayStaysContinuousAcrossZeroPhaseJitter() {
        for (displayHz, jitter) in [(120, 0.00017), (60, 0.00025)] {
            let refresh = 1.0 / Double(displayHz)
            let interval = 2 * refresh
            let readyLatency = 0.014
            let firstMeasuredTick = 2 * displayHz
            var pacer = Pacer(multiplier: 2)
            var previousGridTick: Int?
            var largestDelayChange = 0.0

            for tick in 0..<(4 * displayHz) {
                let phase = tick < firstMeasuredTick ? 0 : (tick.isMultiple(of: 2) ? jitter : -jitter)
                let target = Double(tick) * refresh + phase
                let now = target - refresh
                let latest = Int(floor((now - readyLatency) / interval))
                let times = ((latest - 4)...latest).map { Double($0) * interval }
                let previousDelay = pacer.delay
                let previousSteps = pacer.lockedSteps
                pacer.updateDelay(interval: interval, readyLatency: readyLatency, now: now, target: target,
                                  refresh: refresh, times: times)

                guard tick >= firstMeasuredTick else { continue }
                let context = "\(displayHz) Hz, tick \(tick)"
                XCTAssertEqual(pacer.lockedRefresh, refresh, context)
                XCTAssertEqual(pacer.lockedSteps, previousSteps, context)
                largestDelayChange = max(largestDelayChange, abs(pacer.delay - previousDelay))
                let gridTime = (target - pacer.delay) / refresh
                let gridTick = Int(gridTime.rounded())
                XCTAssertEqual(gridTime, Double(gridTick), accuracy: 1e-6, context)
                if let previousGridTick {
                    XCTAssertEqual(gridTick, previousGridTick + 1, context)
                }
                previousGridTick = gridTick
            }

            XCTAssertLessThan(largestDelayChange, 0.001, "\(displayHz) Hz")
        }
    }

    func testLockedDelayTracksDriftAcrossARefresh() {
        let refresh = 1.0 / 120
        let interval = 2 * refresh
        let driftStart = 3 * 120

        for (driftPerTick, driftTicks) in [(-0.0001, 100), (0.0001, 150)] {
            var pacer = Pacer(multiplier: 2, steady: true)
            var initialDelay = 0.0
            var initialSteps = 0

            for tick in 0...(driftStart + driftTicks) {
                // Let the peak readiness budget expire before drifting so no extra step is needed.
                let readyLatency = tick < 2 * 120 ? 0.030 : 0.014
                let phase = Double(max(0, tick - driftStart)) * driftPerTick
                let target = Double(tick) * refresh + phase
                let now = target - refresh
                let latest = Int(floor((now - readyLatency) / interval))
                let times = ((latest - 4)...latest).map { Double($0) * interval }
                pacer.updateDelay(interval: interval, readyLatency: readyLatency, now: now, target: target,
                                  refresh: refresh, times: times)

                guard tick >= driftStart else { continue }
                if tick == driftStart {
                    initialDelay = pacer.delay
                    initialSteps = pacer.lockedSteps
                }
                XCTAssertEqual(pacer.lockedRefresh, refresh)
                XCTAssertEqual(pacer.delay, initialDelay + phase, accuracy: 1e-9, "tick \(tick)")
            }

            XCTAssertEqual(pacer.lockedSteps, initialSteps + (driftPerTick < 0 ? -1 : 1))
        }
    }

    func testIncompatibleCadencesUseUnlockedSourcePhase() {
        let refresh = 1.0 / 120
        for (sourceHz, multiplier) in [(24, 2), (60, 3)] {
            let interval = 1.0 / Double(sourceHz)
            var pacer = Pacer(multiplier: multiplier)
            var locks = 0, holds = 0, newestSources = 0
            for tick in 1...240 {
                let target = Double(tick) * refresh
                let now = target - refresh
                let latest = Int(floor((now - 0.012) / interval))
                guard latest >= 0 else { continue }
                let times = (max(0, latest - 4)...latest).map { Double($0) * interval }
                pacer.updateDelay(interval: interval, readyLatency: 0.012, now: now, target: target,
                                  refresh: refresh, times: times)
                if pacer.lockedRefresh != 0 || pacer.lockedSteps != 0 { locks += 1 }
                let decision = pacer.decide(times: times, contentTime: target - pacer.delay)
                if case .single(_, .held) = decision { holds += 1 }
                if decision == .single(index: times.count - 1, kind: .source) { newestSources += 1 }
            }
            let name = "\(sourceHz)→120 Hz \(multiplier)×"
            XCTAssertEqual(locks, 0, name)
            XCTAssertEqual(holds, 0, name)
            XCTAssertGreaterThan(newestSources, 0, name)
        }
    }

    func testSteadyPacerRelocksSmoothlyAfterADuplicate() {
        let refresh = 1.0 / 120
        let interval = 2 * refresh
        let sourceOffset = 0.002
        var pacer = Pacer(multiplier: 2, steady: true)

        func times(at now: Double, latency: Double, dropping duplicate: Int? = nil) -> [Double] {
            let latest = Int(floor((now - latency - sourceOffset) / interval))
            return ((latest - 5)...latest).filter { $0 != duplicate }.suffix(5)
                .map { Double($0) * interval + sourceOffset }
        }

        let duplicateTick = 240
        for tick in 0..<duplicateTick {
            let target = Double(tick) * refresh
            let now = target - refresh
            pacer.updateDelay(interval: interval, readyLatency: 0.016, now: now, target: target,
                              refresh: refresh, times: times(at: now, latency: 0.016))
        }
        XCTAssertEqual(pacer.lockedRefresh, refresh)
        let lockedDelay = pacer.delay

        let target = Double(duplicateTick) * refresh
        let lead = refresh - 0.003
        let now = target - lead
        let duplicate = Int(floor((now - 0.010 - sourceOffset) / interval)) - 1
        pacer.updateDelay(interval: interval, readyLatency: 0.010, now: now, target: target,
                          refresh: refresh, times: times(at: now, latency: 0.010, dropping: duplicate))
        XCTAssertEqual(pacer.lockedRefresh, 0)
        XCTAssertEqual(pacer.lockedSteps, 0)
        let unlockedBudget = interval / 2 + 0.010 + lead + pacer.jitterMargin
        XCTAssertEqual(pacer.delay, lockedDelay + 0.003 * (unlockedBudget - lockedDelay), accuracy: 1e-9)

        var relocked = false
        var largestDip = 0.0
        for tick in (duplicateTick + 1)...(duplicateTick + 240) {
            let target = Double(tick) * refresh
            let now = target - lead
            let previousDelay = pacer.delay
            pacer.updateDelay(interval: interval, readyLatency: 0.010, now: now, target: target,
                              refresh: refresh, times: times(at: now, latency: 0.010, dropping: duplicate))
            if pacer.lockedRefresh > 0, !relocked {
                XCTAssertLessThanOrEqual(abs(pacer.delay - previousDelay), refresh / 2 + 1e-6)
                relocked = true
            } else if relocked {
                XCTAssertEqual(pacer.lockedRefresh, refresh)
                largestDip = max(largestDip, previousDelay - pacer.delay)
            }
        }
        XCTAssertTrue(relocked)
        XCTAssertEqual(largestDip, 0, accuracy: 1e-9)
    }

    func testDelayRecoversWithinOneSecondAfterHitch() {
        let interval = 1.0 / 30
        let lead = 1.0 / 60
        var pacer = Pacer(multiplier: 0)
        pacer.updateDelay(interval: 0.125, readyLatency: 0.014, now: 0, target: lead)
        for tick in 1...60 {
            let now = Double(tick) / 60
            pacer.updateDelay(interval: interval, readyLatency: 0.014, now: now, target: now + lead)
        }
        XCTAssertEqual(pacer.delay, interval + 0.014 + lead + 0.0015, accuracy: 0.005)
    }

    func testNewTimelineClearsLockDelayAndStarvation() {
        let refresh = 1.0 / 120
        let interval = 2 * refresh
        var pacer = Pacer(multiplier: 2, steady: true)
        for frame in 4...65 {
            let now = Double(frame) * interval
            let times = ((frame - 4)...frame).map { Double($0) * interval }
            pacer.updateDelay(interval: interval, readyLatency: 0.014, now: now,
                              target: now + refresh, refresh: refresh, times: times)
        }
        XCTAssertEqual(pacer.lockedRefresh, refresh)
        pacer.noteStarved()
        XCTAssertGreaterThan(pacer.jitterMargin, 0.004)

        pacer.updateDelay(interval: interval, readyLatency: 0.010, now: 0,
                          target: refresh, refresh: refresh, times: [0])
        XCTAssertEqual(pacer.lockedRefresh, 0)
        XCTAssertEqual(pacer.lockedSteps, 0)
        XCTAssertEqual(pacer.jitterMargin, 0.004)
        XCTAssertEqual(pacer.delay, interval / 2 + 0.010 + refresh + 0.004, accuracy: 1e-9)

        pacer.reset()
        XCTAssertEqual(pacer.delay, 0)
        XCTAssertEqual(pacer.multiplier, 2)
        XCTAssertTrue(pacer.steady)
    }
}
