import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import ScreenCaptureKit
import simd

/// Wraps an SCStream and turns each new frame into a CapturedFrame in the FrameStore.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var filter: SCContentFilter
    private let config: SCStreamConfiguration
    private let store: FrameStore
    private let stats: Stats
    private let textureCache: CVMetalTextureCache
    private let detector: ChangeDetector
    private let flow: FlowEstimator?
    private let neural: NeuralFlow?
    private let neuralQueue = DispatchQueue(label: "midframe.neural", qos: .userInteractive)
    private let queue = DispatchQueue(label: "midframe.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var frameIndex: UInt64 = 0
    /// Cleared by the session if the model can't keep up; frames then use the classic flow only.
    var neuralEnabled = true
    /// The last accepted frame (the store may not have it yet while its inference runs).
    private var last: CapturedFrame?
    private let pendingLock = NSLock()
    private var neuralPending = 0
    /// Called (on an arbitrary queue) if the stream stops by itself.
    var onError: ((Error) -> Void)?

    private static let ticksToSeconds: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1_000_000_000
    }()

    init(device: MTLDevice, filter: SCContentFilter, pixelSize: CGSize, maxFPS: Int,
         store: FrameStore, stats: Stats, flow: FlowEstimator?, neural: NeuralFlow? = nil) throws {
        self.flow = flow
        self.neural = neural
        self.filter = filter
        self.store = store
        self.stats = stats

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw FGError("failed to create CVMetalTextureCache")
        }
        textureCache = cache
        detector = try ChangeDetector(device: device, pool: flow?.pool ?? TexturePool(device: device))

        let c = SCStreamConfiguration()
        c.width = max(Int(pixelSize.width), 2)
        c.height = max(Int(pixelSize.height), 2)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(maxFPS, 30)))
        c.queueDepth = 8           // up to 5 frames held in the store + one being processed + in-flight GPU work
        c.showsCursor = false      // the real cursor is drawn above our overlay by the system
        c.capturesAudio = false
        c.ignoreShadowsSingleWindow = true
        c.scalesToFit = false
        config = c
        super.init()
    }

    /// Part of the display to capture (points), for a display filter standing in for a window.
    var crop: CGRect?

    func start() async throws {
        config.sourceRect = crop ?? .null
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        let s = stream
        stream = nil
        try? await s?.stopCapture()
    }

    /// Replace the stream with a new one on `filter`. A window's stream stops delivering frames
    /// after the window moves into or out of a fullscreen Space, and only a new stream recovers it.
    func restart(filter: SCContentFilter) async throws {
        await stop()
        self.filter = filter
        reset()
        try await start()
    }

    /// Forget the previous frame (discontinuity: Space switch, resize).
    func reset() {
        queue.async { self.last = nil }
    }

    func setMaxFPS(_ fps: Int) {
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 30)))
        stream?.updateConfiguration(config) { error in
            if let error { fputs("warning: stream rate change failed: \(error.localizedDescription)\n", stderr) }
        }
    }

    func resize(to pixelSize: CGSize) {
        let w = max(Int(pixelSize.width), 2), h = max(Int(pixelSize.height), 2)
        guard w != config.width || h != config.height else { return }
        config.width = w
        config.height = h
        stream?.updateConfiguration(config) { error in
            if let error { fputs("warning: stream resize failed: \(error.localizedDescription)\n", stderr) }
        }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,   // skip .idle (content unchanged) etc.
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        let arrival = CACurrentMediaTime()
        var displayTime = arrival
        if let ticks = (info[.displayTime] as? NSNumber)?.uint64Value {
            displayTime = Double(ticks) * Self.ticksToSeconds
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTexture)
        guard rc == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return }

        stats.recordDelivery()
        let prev = last
        var changeMask: MTLTexture?
        var changedFraction = 1.0
        if let prev {
            let (changed, mask) = detector.compare(prev.texture, texture)
            if let mask { changedFraction = Double(changed) / Double(mask.width * mask.height) }
            if changed == 0 {
                if let mask { detector.recycle(mask) }
                return   // duplicate of the last new frame
            }
            changeMask = mask
        }

        var aux: FrameAux?
        if let flow {
            let (a, gpuSeconds) = flow.process(frame: texture, prev: prev?.aux, changeMask: changeMask)
            changeMask = nil   // now owned by the aux
            let hasDominantMotion = a.globalMotion.contains { simd_length($0) >= 0.5 }
            a.isCut = changedFraction > 0.5 && !hasDominantMotion
            aux = a
            stats.recordFlow(gpuSeconds: gpuSeconds)
        }

        if let changeMask { detector.recycle(changeMask) }

        frameIndex += 1
        let frame = CapturedFrame(index: frameIndex, pixelBuffer: pixelBuffer, cvTexture: cvTexture,
                                  texture: texture, displayTime: displayTime, arrivalTime: arrival, aux: aux)
        last = frame

        guard let neural, neuralEnabled, let a = aux else {
            store.push(frame, readyTime: CACurrentMediaTime())
            stats.recordCapture(latency: arrival - displayTime)
            return
        }
        // The model runs on its own queue, pipelined with capture: this queue moves on to the next
        // frame while the Neural Engine works, so the model gets a whole source interval. Frames go
        // to the store in order, each once its motion is ready. If the previous inference is still
        // running, this frame skips the model (the warp then uses the classic fields) rather than
        // building a backlog.
        a.small = neural.shrink(texture)
        let prevSmall = prev?.aux?.small
        pendingLock.lock()
        let busy = neuralPending > 0
        neuralPending += 1
        pendingLock.unlock()
        neuralQueue.async { [store, stats] in
            if !busy, let prevSmall, let small = a.small, a.flowFromPrev != nil, !a.isCut {
                let t0 = CACurrentMediaTime()
                do {
                    a.neural = try neural.infer(prevSmall, small)
                    a.neuralOwner = neural
                    stats.recordNeural(seconds: CACurrentMediaTime() - t0)
                } catch { stats.recordNeuralFailure() }
            } else if a.flowFromPrev != nil {
                stats.recordNeuralSkip()
            }
            store.push(frame, readyTime: CACurrentMediaTime())
            stats.recordCapture(latency: arrival - displayTime)
            self.pendingLock.lock()
            self.neuralPending -= 1
            self.pendingLock.unlock()
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stream === self.stream else { return }   // an old stream replaced by restart()
        onError?(error)
    }
}
