import CoreVideo
import Foundation
import Metal

/// One captured source frame, already wrapped as a Metal texture (zero-copy via IOSurface).
final class CapturedFrame {
    let index: UInt64
    let texture: MTLTexture
    /// Keeps the IOSurface-backed buffer alive while the texture is in use.
    let pixelBuffer: CVPixelBuffer?
    let cvTexture: CVMetalTexture?
    /// When the window server displayed this content (CACurrentMediaTime base, seconds).
    let displayTime: Double
    /// When the frame reached our process (CACurrentMediaTime base, seconds).
    let arrivalTime: Double
    /// Pyramid + motion from the previous stored frame (nil in passthrough mode).
    let aux: FrameAux?

    init(index: UInt64, pixelBuffer: CVPixelBuffer? = nil, cvTexture: CVMetalTexture? = nil, texture: MTLTexture,
         displayTime: Double, arrivalTime: Double, aux: FrameAux?) {
        self.index = index
        self.pixelBuffer = pixelBuffer
        self.cvTexture = cvTexture
        self.texture = texture
        self.displayTime = displayTime
        self.arrivalTime = arrivalTime
        self.aux = aux
    }
}

/// Thread-safe ring of the most recent *distinct* source frames, plus cadence estimates.
final class FrameStore {
    private let lock = NSLock()
    private var frames: [CapturedFrame] = []
    private let capacity: Int
    private var interval: Double = 1.0 / 60.0
    private var readyLatency: Double = 0.005
    private var recentIntervals: [Double] = []
    private var generation: UInt64 = 0

    init(capacity: Int = 5) {
        self.capacity = capacity
    }

    /// `readyTime` is when the frame (and its flow) became usable by the renderer.
    func push(_ frame: CapturedFrame, readyTime: Double) {
        lock.lock(); defer { lock.unlock() }
        if let prev = frames.last {
            let dt = frame.displayTime - prev.displayTime
            if dt <= 0 || dt >= 0.25 { clearLocked() }
            if dt > 0.002 && dt < 0.25 {
                interval += 0.1 * (dt - interval)
                recentIntervals.append(dt)
                if recentIntervals.count > 48 { recentIntervals.removeFirst() }
            }
        }
        let lat = readyTime - frame.displayTime
        if lat > -0.05 && lat < 0.1 { readyLatency += 0.1 * (lat - readyLatency) }
        frames.append(frame)
        if frames.count > capacity { frames.removeFirst(frames.count - capacity) }
    }

    func latest() -> CapturedFrame? {
        lock.lock(); defer { lock.unlock() }
        return frames.last
    }

    /// Oldest first.
    func all() -> [CapturedFrame] {
        lock.lock(); defer { lock.unlock() }
        return frames
    }

    /// Pair the frame timeline with its reset generation under the same lock.
    func snapshot() -> (frames: [CapturedFrame], generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (frames, generation)
    }

    /// Smoothed time between distinct source frames, and from display time to ready-to-render.
    func cadence() -> (interval: Double, readyLatency: Double, baseInterval: Double, gameInterval: Double) {
        lock.lock(); defer { lock.unlock() }
        // The source's real frame period: a low percentile of recent gaps. Gaps where the whole
        // frame stayed identical (dropped as duplicates, e.g. a still anime shot) are multiples of
        // it and shouldn't stretch the estimate.
        var base = interval
        if recentIntervals.count >= 6 {
            let sorted = recentIntervals.sorted()
            base = sorted[sorted.count / 4]
        }
        let recent = recentIntervals.suffix(8).sorted()
        let median = recent.isEmpty ? interval : recent[recent.count / 2]
        var game = median
        if recent.count >= 6 {
            let p75 = recent[(recent.count * 3) / 4]
            // Follow common slower frames while excluding doubled gaps from dropped frames.
            if p75 > median * 1.12, p75 < median * 2.0 - 1e-9 { game = p75 }
        }
        return (interval, readyLatency, base, game)
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        clearLocked()
    }

    private func clearLocked() {
        generation &+= 1
        frames.removeAll()
        recentIntervals.removeAll()
        interval = 1.0 / 60.0
        readyLatency = 0.005
    }
}
