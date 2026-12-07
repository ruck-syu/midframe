import Foundation
import QuartzCore

/// Rolling counters for the HUD. Written from the capture queue and the main thread.
final class Stats {
    enum PresentKind { case source, generated, held }

    struct Snapshot {
        var deliveredFPS: Double = 0    // raw frames delivered by ScreenCaptureKit (incl. repeats)
        var sourceFPS: Double = 0       // frames whose content actually changed
        var presentFPS: Double = 0      // presentation ticks, including repeated frames
        var generatedFPS: Double = 0    // presentation ticks showing synthesized frames
        var outputFPS: Double = 0       // distinct frames drawn
        var drawnGeneratedFPS: Double = 0 // distinct synthesized frames drawn
        var heldFPS: Double = 0         // presents that had to repeat a frame (source starved)
        var captureLatencyMs: Double = 0 // window-server display → our process
        var glassLatencyMs: Double = 0   // content time → the vsync that shows it
        var flowMs: Double = 0           // GPU time for pyramid + flow per source frame
        var presentOffsetMs: Double = 0 // actual presentation minus display-link target
        var drawableWaitMs: Double = 0
        var drawableMisses = 0
        var delayMs: Double = 0          // how far output runs behind (≈ audio offset to set)
        var neuralMs: Double = 0         // shrink + model inference per source frame (wall)
        var neuralFailures = 0           // inferences that failed this window
        var neuralCoverage = 0.0         // fraction of interpolatable frames that got the model
        var gateFraction: Double = 0    // fraction of interpolatable frames gated this window
        var lateLatchSaves: Int = 0      // holds avoided by late latch this window
        var neuralDeadlineSkips: Int = 0
        var aneWarmTicks: Int = 0
        var powerThrottle: String? = nil
    }

    private let lock = NSLock()
    private var windowStart = CACurrentMediaTime()
    private var deliveries = 0
    private var captures = 0
    private var presents = 0
    private var generated = 0
    private var drawn = 0
    private var drawnGenerated = 0
    private var held = 0
    private var flows = 0
    private var latencySamples = 0
    private var captureLatencySum = 0.0
    private var glassLatencySum = 0.0
    private var flowSum = 0.0
    private var neurals = 0
    private var neuralSum = 0.0
    private var neuralFailures = 0
    private var neuralSkips = 0
    private var gateSamples = 0
    private var gatedFrames = 0
    private var lateLatchSaves = 0
    private var neuralDeadlineSkips = 0
    private var aneWarmTicks = 0
    private var powerThrottle: String?
    private var presentedCount = 0
    private var presentedSum = 0.0
    private var drawableWait = 0.0
    private var drawableRequests = 0
    private var drawableMisses = 0
    private var last = Snapshot()

    func recordDrawable(wait: Double, available: Bool) {
        lock.lock(); defer { lock.unlock() }
        drawableRequests += 1
        drawableWait += wait
        if !available { drawableMisses += 1 }
    }

    func recordPresented(offset: Double) {
        lock.lock(); defer { lock.unlock() }
        presentedCount += 1
        presentedSum += offset
    }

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

    func recordNeural(seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        neurals += 1
        neuralSum += seconds
    }

    func recordNeuralSkip() {
        lock.lock(); defer { lock.unlock() }
        neuralSkips += 1
    }

    func recordNeuralFailure() {
        lock.lock(); defer { lock.unlock() }
        neuralFailures += 1
    }

    func recordGate(gated: Bool) {
        lock.withLock {
            gateSamples += 1
            if gated { gatedFrames += 1 }
        }
    }

    func recordLateLatchSave() {
        lock.withLock { lateLatchSaves += 1 }
    }

    func recordNeuralDeadlineSkip() {
        lock.withLock { neuralDeadlineSkips += 1 }
    }

    func recordANEWarmTick() {
        lock.withLock { aneWarmTicks += 1 }
    }

    func setPowerThrottle(_ reason: String?) {
        lock.withLock { powerThrottle = reason }
    }

    /// `glassLatency` is nil when the content is static (nothing new to be late for).
    func recordPresent(_ kind: PresentKind, drew: Bool = true, glassLatency: Double?) {
        lock.lock(); defer { lock.unlock() }
        presents += 1
        if drew { drawn += 1 }
        if let glassLatency { glassLatencySum += glassLatency; latencySamples += 1 }
        switch kind {
        case .source: break
        case .generated:
            generated += 1
            if drew { drawnGenerated += 1 }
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
        s.outputFPS = Double(drawn) / dt
        s.drawnGeneratedFPS = Double(drawnGenerated) / dt
        s.heldFPS = Double(held) / dt
        s.captureLatencyMs = captures > 0 ? captureLatencySum / Double(captures) * 1000 : last.captureLatencyMs
        s.glassLatencyMs = latencySamples > 0 ? glassLatencySum / Double(latencySamples) * 1000 : last.glassLatencyMs
        s.flowMs = flows > 0 ? flowSum / Double(flows) * 1000 : last.flowMs
        s.neuralMs = neurals > 0 ? neuralSum / Double(neurals) * 1000 : last.neuralMs
        s.presentOffsetMs = presentedCount > 0 ? presentedSum / Double(presentedCount) * 1000 : last.presentOffsetMs
        s.drawableWaitMs = drawableRequests > 0 ? drawableWait / Double(drawableRequests) * 1000 : 0
        s.drawableMisses = drawableMisses
        drawableRequests = 0; drawableWait = 0; drawableMisses = 0
        presentedCount = 0; presentedSum = 0
        s.neuralFailures = neuralFailures
        let attempts = neurals + neuralSkips + neuralFailures
        s.neuralCoverage = attempts > 0 ? Double(neurals) / Double(attempts) : last.neuralCoverage
        neurals = 0; neuralSum = 0; neuralFailures = 0; neuralSkips = 0
        s.gateFraction = gateSamples > 0 ? Double(gatedFrames) / Double(gateSamples) : 0
        s.lateLatchSaves = lateLatchSaves
        s.neuralDeadlineSkips = neuralDeadlineSkips
        s.aneWarmTicks = aneWarmTicks
        s.powerThrottle = powerThrottle
        gateSamples = 0
        gatedFrames = 0
        lateLatchSaves = 0
        neuralDeadlineSkips = 0
        aneWarmTicks = 0
        windowStart = now
        deliveries = 0; captures = 0; presents = 0; generated = 0; held = 0; flows = 0; latencySamples = 0
        drawn = 0; drawnGenerated = 0
        captureLatencySum = 0; glassLatencySum = 0; flowSum = 0
        last = s
        return s
    }
}
