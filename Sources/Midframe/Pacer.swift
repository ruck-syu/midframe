import Foundation

/// Decides, for each vsync, which content time to show and how to make it.
///
/// Interpolating between real frames A and B requires B to exist, so output runs `delay` behind:
/// at vsync T we show the scene as of r = T − delay, which must lie between two frames we hold.
/// delay ≈ one source interval + capture/flow latency + the time until T.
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
    mutating func updateDelay(interval: Double, readyLatency: Double, now: Double, target: Double) {
        if !steady { jitterMargin = max(0.0015, jitterMargin - 0.000002) }   // ≈ −0.25 ms/s at 120 Hz
        let wanted = interval + max(readyLatency, 0) + max(target - now, 0) + jitterMargin
        if delay == 0 { delay = wanted; return }
        if steady {
            // Converge slowly in both directions: the offset should be effectively constant.
            delay += (wanted > delay ? 0.02 : 0.003) * (wanted - delay)
        } else {
            // Grow quickly (avoid starving), shrink slowly (avoid phase jitter).
            delay += (wanted > delay ? 0.25 : 0.02) * (wanted - delay)
        }
    }

    /// Call when a vsync had to hold the newest frame because the next one wasn't ready.
    /// Bumps the margin once per starvation episode, not once per held vsync.
    mutating func noteStarved() {
        // Steady mode: smaller steps and no decay (see updateDelay), so the A/V offset settles once
        // and then stays put.
        if !starving { jitterMargin = min(jitterMargin + (steady ? 0.001 : 0.0015), steady ? 0.015 : 0.02) }
        starving = true
    }

    mutating func noteFed() {
        starving = false
    }

    /// `times` are the display times of the held frames, oldest first.
    func decide(times: [Double], contentTime r: Double) -> Decision? {
        guard let last = times.indices.last else { return nil }
        if r >= times[last] { return .single(index: last, kind: .held) }
        if r <= times[0] { return .single(index: 0, kind: .source) }
        var i = last - 1
        while i > 0 && times[i] > r { i -= 1 }
        let span = times[i + 1] - times[i]
        guard span > 0 else { return .single(index: i + 1, kind: .source) }
        var t = (r - times[i]) / span
        if multiplier >= 2 {
            t = (t * Double(multiplier) + 1e-6).rounded(.down) / Double(multiplier)
        }
        if t <= 1e-4 { return .single(index: i, kind: .source) }
        return .interpolate(a: i, b: i + 1, t: t)
    }
}
