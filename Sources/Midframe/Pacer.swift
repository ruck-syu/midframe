import Foundation

/// Decides, for each vsync, which content time to show and how to make it.
///
/// Output runs `delay` behind, so at vsync T we show the scene as of r = T − delay.
/// Interpolating between real frames A and B requires both to be ready.
/// With a locked cadence, reserve only the generated portion of a source interval.
struct Pacer {
    /// Output frames per source frame: 2 or 3 quantise the phase to k/N; 0 = auto (continuous phase).
    let multiplier: Int
    /// Steady pacing (video/anime): a stable delay so the A/V offset set in the player stays right.
    /// Holds caused by duplicate source frames are expected and don't grow the delay.
    let steady: Bool
    private(set) var delay: Double = 0
    /// Extra safety margin for source-timing jitter; grows on every starved vsync, decays slowly.
    private(set) var jitterMargin: Double = 0.0015
    private var starving = false
    private var lastUpdate: Double?
    private var lastInterval: Double = 0
    private var lastRefresh: Double = 0
    private var lastStarved = -Double.infinity
    private(set) var lockedRefresh: Double = 0
    private(set) var lockedSteps: Int = 0
    private var lockedPhase: Double?
    private var snappedRefresh: Double = 0
    private var lowerStepSince: Double?
    private var requirements: [(time: Double, ready: Double, lead: Double)] = []
    private var requirementsRefresh: Double = 0
    private var lastTarget: Double?
    private var cadenceAnchor: (time: Double, refresh: Double)?
    private var cadenceLast: Double?
    private var cadenceMultiple = 0
    private var cadenceRefresh: Double = 0

    var isNativePassthrough: Bool { lockedRefresh > 0 && cadenceMultiple == 1 }

    private static func refreshChanged(_ a: Double, _ b: Double) -> Bool {
        abs(a - b) > max(a, b) * 0.02
    }

    private func effectiveMultiplier(interval: Double) -> Int {
        guard lastRefresh > 0 else { return multiplier }
        let grid = max(1, (interval / lastRefresh).rounded())
        return Int(min(Double(multiplier), grid))
    }

    /// Qualify distinct source frames, not display callbacks. Grid alignment alone is
    /// insufficient: irregular games also deliver every frame on the display grid.
    private mutating func qualifyCadence(refresh: Double, times: [Double]) -> Bool {
        guard refresh > 0, times.count >= 4 else { return false }
        let n = Int(((times[1] - times[0]) / refresh).rounded())
        let newest = times.last!
        let sourceInterval = (newest - times[0]) / Double(times.count - 1)
        let consistent = n >= 1 && n <= 12 && zip(times, times.dropFirst()).allSatisfy {
            abs(($1 - $0) - Double(n) * refresh) < refresh * 0.06
        }
        guard consistent, !Self.refreshChanged(sourceInterval, Double(n) * refresh) else {
            // An established native cadence can bridge one missed refresh on the same grid.
            if isNativePassthrough, times.count == 5, !Self.refreshChanged(cadenceRefresh, refresh),
               let anchor = cadenceAnchor, let last = cadenceLast,
               newest >= last, newest - last < 2.12 * refresh {
                let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
                let steps = (newest - anchor.time) / anchor.refresh
                if abs(steps - steps.rounded()) < 0.06,
                   gaps.filter({ abs($0 - refresh) < refresh * 0.06 }).count == 3,
                   gaps.contains(where: { abs($0 - 2 * refresh) < refresh * 0.12 }) {
                    cadenceLast = newest
                    return true
                }
            }
            cadenceAnchor = nil; cadenceLast = nil
            return false
        }
        if cadenceMultiple != n || Self.refreshChanged(cadenceRefresh, refresh)
            || newest < (cadenceLast ?? newest)
            || newest - (cadenceLast ?? newest) > Double(n) * refresh * 1.5 {
            cadenceAnchor = nil
            cadenceRefresh = refresh
        }
        cadenceMultiple = n
        // Measure accumulated phase on the source clock so refresh noise doesn't grow with the span.
        let sourceRefresh = sourceInterval / Double(n)
        let anchor = cadenceAnchor ?? (time: times[0], refresh: sourceRefresh)
        cadenceAnchor = anchor
        let steps = (newest - anchor.time) / anchor.refresh
        if abs(steps - steps.rounded()) >= 0.06 {
            cadenceAnchor = (newest, sourceRefresh)
            cadenceLast = newest
            return false
        }
        cadenceLast = newest
        // Slow acquisition, immediate rejection of contradictory source evidence.
        // Repeated callbacks with unchanged frames cannot qualify a short burst.
        return newest - anchor.time >= 1 - 1e-6
    }

    /// A new capture timeline must not inherit delay, peak history, or starvation state.
    mutating func reset() {
        self = Pacer(multiplier: multiplier, steady: steady)
    }

    private var sourceSteps: Int {
        multiplier >= 2 ? max(1, cadenceMultiple / multiplier) : 1
    }

    private mutating func resetLock() {
        lockedRefresh = 0
        lockedSteps = 0
        lockedPhase = nil
        snappedRefresh = 0
        lowerStepSince = nil
    }

    private mutating func stepsWithHysteresis(current: Int, required: Int, hasSlack: Bool, now: Double) -> Int {
        guard required <= current, hasSlack else {
            lowerStepSince = nil
            return max(current, required)
        }
        let since = lowerStepSince ?? now
        lowerStepSince = since
        guard now - since >= 1 else { return current }
        lowerStepSince = nil
        return current - 1
    }

    private(set) var intervalPart: Double = 0
    private(set) var readyPart: Double = 0
    private(set) var leadPart: Double = 0

    init(multiplier: Int, steady: Bool = false) {
        self.multiplier = multiplier
        self.steady = steady
        if steady { jitterMargin = 0.004 }
    }

    enum Decision: Equatable {
        case single(index: Int, kind: Stats.PresentKind)   // index into the frames array
        case interpolate(a: Int, b: Int, t: Double)
    }

    /// Update the smoothed delay. `now` and `target` are CACurrentMediaTime seconds.
    mutating func updateDelay(interval: Double, readyLatency: Double, now: Double, target: Double,
                              refresh: Double = 0, times: [Double] = []) {
        if let previous = lastUpdate,
           now < previous || now - previous > 0.25 || target < (lastTarget ?? target) {
            reset()
        }
        let elapsed = max(0, now - (lastUpdate ?? now))
        lastTarget = target
        lastUpdate = now
        lastInterval = interval
        lastRefresh = refresh
        if !steady { jitterMargin = max(0.0015, jitterMargin - elapsed * 0.001) }
        let nextRefresh: Double
        // At native cadence, every refresh is a source step regardless of the multiplier.
        if qualifyCadence(refresh: refresh, times: times),
           multiplier == 0 || cadenceMultiple == 1 || (multiplier >= 2 && cadenceMultiple % multiplier == 0) {
            nextRefresh = refresh
        } else {
            nextRefresh = 0
        }
        if Self.refreshChanged(nextRefresh, lockedRefresh) {
            resetLock()
            lockedRefresh = nextRefresh
        }
        let activeRefresh = lockedRefresh > 0 ? lockedRefresh : refresh
        let steps = multiplier >= 2 ? effectiveMultiplier(interval: interval) : multiplier
        if lockedRefresh > 0 {
            intervalPart = Double(cadenceMultiple - sourceSteps) * activeRefresh
        } else if multiplier >= 2 {
            intervalPart = interval * Double(steps - 1) / Double(steps)
        } else {
            intervalPart = interval
        }
        readyPart = max(readyLatency, 0)
        leadPart = max(target - now, 0)
        if refresh > 0 {
            if Self.refreshChanged(refresh, requirementsRefresh) {
                requirements.removeAll(keepingCapacity: true)
                requirementsRefresh = refresh
            }
            // Keep the 0.5 s peak window warm across lock transitions so relocking doesn't dip.
            requirements.removeAll { now - $0.time > 0.5 }
            requirements.append((now, readyPart, leadPart))
            if lockedRefresh > 0 {
                readyPart = requirements.map(\.ready).max() ?? readyPart
                leadPart = requirements.map(\.lead).max() ?? leadPart
            }
        } else {
            requirements.removeAll(keepingCapacity: true)
            requirementsRefresh = 0
        }
        var wanted = intervalPart + readyPart + leadPart + jitterMargin
        var snapped = false
        if lockedRefresh == 0, refresh > 0, steps < multiplier,
           let newest = times.last, let previous = times.dropLast().last {
            let span = newest - previous
            let grid = (span / refresh).rounded()
            if grid >= 1, abs(span - grid * refresh) < refresh * 0.15 {
                // Align the readiness budget to the source's display grid when the panel caps the multiplier.
                let offset = floor((target - newest - wanted) / refresh + 1e-6)
                wanted = target - newest - offset * refresh
                snapped = true
            }
        }
        if lockedRefresh > 0, let anchor = times.last {
            // Include the source grid phase: rounding the duration alone is insufficient when
            // capture and display timestamps have a fixed phase offset.
            var phase = (target - anchor).truncatingRemainder(dividingBy: activeRefresh)
            if phase < 0 { phase += activeRefresh }
            if phase < activeRefresh * 1e-6 || activeRefresh - phase < activeRefresh * 1e-6 { phase = 0 }
            // Use the equivalent phase closest to the last tick across modulo wraparound.
            let halfRefresh = 0.5 * activeRefresh
            if let previousPhase = lockedPhase {
                phase = previousPhase + (phase - previousPhase).remainder(dividingBy: activeRefresh)
            }
            let requiredSteps = max(0, Int(ceil((wanted - phase) / activeRefresh - 1e-6)))
            if lockedPhase == nil {
                let currentSteps = steady && delay > 0 ? max(0, Int(((delay - phase) / activeRefresh).rounded())) : 0
                lockedSteps = max(requiredSteps, currentSteps)
                lowerStepSince = nil
            } else {
                let hasSlack = !steady && lockedSteps > 0
                    && wanted <= Double(lockedSteps - 1) * activeRefresh + phase - 0.002
                lockedSteps = stepsWithHysteresis(current: lockedSteps, required: requiredSteps,
                                                  hasSlack: hasSlack, now: now)
            }
            // Re-center sustained drift by moving one refresh between phase and steps.
            if phase < -halfRefresh {
                phase += activeRefresh
                lockedSteps -= 1
            } else if phase >= activeRefresh + halfRefresh {
                phase -= activeRefresh
                lockedSteps += 1
            }
            lockedPhase = phase
            delay = Double(lockedSteps) * activeRefresh + phase
        } else if snapped, !steady {
            if Self.refreshChanged(snappedRefresh, refresh) { lowerStepSince = nil }
            snappedRefresh = refresh
            // Project the previous delay onto the current source phase before changing steps.
            let requiredSteps = Int((wanted / refresh).rounded())
            let phase = wanted - Double(requiredSteps) * refresh
            let currentSteps = Int(((delay - phase) / refresh).rounded())
            let nextSteps = stepsWithHysteresis(current: currentSteps, required: requiredSteps,
                                                hasSlack: currentSteps > requiredSteps, now: now)
            delay = Double(nextSteps) * refresh + phase
        } else {
            snappedRefresh = 0
            lowerStepSince = nil
            if delay == 0 {
                delay = wanted
            } else if steady {
                delay += (wanted > delay ? 0.02 : 0.003) * (wanted - delay)
            } else {
                let rate = wanted > delay ? 0.25 : (now - lastStarved > 0.5 ? 0.1 : 0.02)
                delay += (1 - pow(1 - rate, elapsed * 60)) * (wanted - delay)
            }
        }
    }

    /// Call when a vsync had to hold the newest frame because the next one wasn't ready.
    /// Bumps the margin once per starvation episode, not once per held vsync.
    mutating func noteStarved() {
        // Steady mode: smaller steps and no decay (see updateDelay), so the A/V offset settles once
        // and then stays put.
        lastStarved = lastUpdate ?? lastStarved
        if !starving { jitterMargin = min(jitterMargin + (steady ? 0.001 : 0.0015), steady ? 0.015 : 0.008) }
        if !starving, lockedRefresh > 0 {
            lockedSteps += 1
            delay += lockedRefresh
            lowerStepSince = nil
        }
        starving = true
    }

    mutating func noteFed() {
        starving = false
    }

    /// `times` are the display times of the held frames, oldest first.
    func decide(times: [Double], contentTime r: Double) -> Decision? {
        guard let last = times.indices.last else { return nil }
        let newest = times[last]
        if lockedRefresh > 0 {
            let offset = r - newest
            let tolerance = lockedRefresh * 0.06
            if offset > -tolerance, offset < Double(sourceSteps - 1) * lockedRefresh + tolerance {
                return .single(index: last, kind: .source)
            }
        }
        if r >= newest {
            // The source phase can use the newest frame on its own.
            if lockedRefresh == 0, multiplier >= 2 {
                let recentSpan = last > 0 ? newest - times[last - 1] : 0
                let interval = lastInterval > 0
                    ? (recentSpan > 0 ? min(lastInterval, recentSpan) : lastInterval)
                    : recentSpan
                let steps = effectiveMultiplier(interval: interval)
                // With one retained frame, preserve the nominal source phase for multi-step cadence.
                let sourcePhase = steps == 1 ? min(interval, lastRefresh)
                    : interval / Double(recentSpan > 0 ? steps : multiplier)
                if r < newest + sourcePhase - 1e-6 {
                    return .single(index: last, kind: .source)
                }
            }
            return .single(index: last, kind: .held)
        }
        if r <= times[0] { return .single(index: 0, kind: .source) }
        var i = last - 1
        while i > 0 && times[i] > r { i -= 1 }
        let span = times[i + 1] - times[i]
        guard span > 0 else { return .single(index: i + 1, kind: .source) }
        var t = (r - times[i]) / span
        let refresh = lockedRefresh > 0 ? lockedRefresh : lastRefresh
        var steps = multiplier
        if refresh > 0, lockedRefresh > 0 || multiplier >= 2 {
            let grid = max(1, (span / refresh).rounded())
            if grid == 1 { return .single(index: t < 0.5 ? i : i + 1, kind: .source) }
            if multiplier >= 2 { steps = Int(min(Double(multiplier), grid)) }
            if lockedRefresh > 0 || abs(span - grid * refresh) < refresh * 0.15 {
                let step = lockedRefresh > 0 ? (t * grid).rounded() : (t * grid + 1e-6).rounded(.down)
                if step >= grid { return .single(index: i + 1, kind: .source) }
                t = step / grid
            }
        }
        if steps >= 2 {
            t = (t * Double(steps) + 1e-6).rounded(.down) / Double(steps)
        }
        if t <= 1e-4 { return .single(index: i, kind: .source) }
        return .interpolate(a: i, b: i + 1, t: t)
    }
}
