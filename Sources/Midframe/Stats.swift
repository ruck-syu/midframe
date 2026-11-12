import Foundation
import QuartzCore

/// Rolling counters for the HUD. Written from the capture queue and the main thread.
final class Stats {
    enum PresentKind { case source, generated, held }

    struct Snapshot {
        var deliveredFPS: Double = 0    // raw frames delivered by ScreenCaptureKit (incl. repeats)
        var sourceFPS: Double = 0       // frames whose content actually changed
        var presentFPS: Double = 0      // frames we drew (one per vsync)
        var generatedFPS: Double = 0    // presents that were synthesized in-between frames
        var heldFPS: Double = 0         // presents that had to repeat a frame (source starved)
        var captureLatencyMs: Double = 0 // window-server display → our process
        var glassLatencyMs: Double = 0   // content time → the vsync that shows it
        var flowMs: Double = 0           // GPU time for pyramid + flow per source frame
        var delayMs: Double = 0          // how far output runs behind (≈ audio offset to set)
    }

    private let lock = NSLock()
    private var windowStart = CACurrentMediaTime()
    private var deliveries = 0
    private var captures = 0
    private var presents = 0
    private var generated = 0
    private var held = 0
    private var flows = 0
    private var latencySamples = 0
    private var captureLatencySum = 0.0
    private var glassLatencySum = 0.0
    private var flowSum = 0.0
    private var last = Snapshot()

    func recordDelivery() {
        lock.lock(); defer { lock.unlock() }
        deliveries += 1
    }

    func recordCapture(latency: Double) {
        lock.lock(); defer { lock.unlock() }
        captures += 1
        captureLatencySum += latency
    }

    func recordFlow(gpuSeconds: Double) {
        lock.lock(); defer { lock.unlock() }
        flows += 1
        flowSum += gpuSeconds
    }

    /// `glassLatency` is nil when the content is static (nothing new to be late for).
    func recordPresent(_ kind: PresentKind, glassLatency: Double?) {
        lock.lock(); defer { lock.unlock() }
        presents += 1
        if let glassLatency { glassLatencySum += glassLatency; latencySamples += 1 }
        switch kind {
        case .source: break
        case .generated: generated += 1
        case .held: held += 1
        }
    }

    /// Returns averages over the window since the previous call.
    func roll() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        let dt = max(now - windowStart, 1e-6)
        var s = Snapshot()
        s.deliveredFPS = Double(deliveries) / dt
        s.sourceFPS = Double(captures) / dt
        s.presentFPS = Double(presents) / dt
        s.generatedFPS = Double(generated) / dt
        s.heldFPS = Double(held) / dt
        s.captureLatencyMs = captures > 0 ? captureLatencySum / Double(captures) * 1000 : last.captureLatencyMs
        s.glassLatencyMs = latencySamples > 0 ? glassLatencySum / Double(latencySamples) * 1000 : last.glassLatencyMs
        s.flowMs = flows > 0 ? flowSum / Double(flows) * 1000 : last.flowMs
        windowStart = now
        deliveries = 0; captures = 0; presents = 0; generated = 0; held = 0; flows = 0; latencySamples = 0
        captureLatencySum = 0; glassLatencySum = 0; flowSum = 0
        last = s
        return s
    }
}
