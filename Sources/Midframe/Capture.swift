import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import ScreenCaptureKit
import simd

/// Wraps an SCStream and turns each new frame into a CapturedFrame in the FrameStore.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var filter: SCContentFilter
    private let store: FrameStore
    private let stats: Stats
    private let textureCache: CVMetalTextureCache
    private let detector: ChangeDetector
    private let flow: FlowEstimator?
    private let neural: NeuralFlow?
    private let neuralQueue = DispatchQueue(label: "midframe.neural", qos: .userInteractive)
    private let publicationQueue = DispatchQueue(label: "midframe.publish", qos: .userInteractive)
    private let queue = DispatchQueue(label: "midframe.capture", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var streamStarted = false
    private var streamRevision: UInt64 = 0
    private var configurationPending = false
    private var updatingConfiguration = false
    private var activeMaxFPS: Int
    private var pixelSize: CGSize
    private var paused = false
    private var generation: UInt64 = 0
    private var frameIndex: UInt64 = 0
    /// Cleared by the session if the model can't keep up; frames then use the classic flow only.
    var neuralEnabled = true
    /// The last accepted frame (the store may not have it yet while its inference runs).
    private var last: CapturedFrame?
    private let inferenceLock = NSLock()
    private var inferenceBusy = false
    /// Called (on an arbitrary queue) if the stream stops by itself.
    var onError: ((Error) -> Void)?
    /// Called on the queue that publishes a distinct frame.
    private var newFrameHandler: (() -> Void)?
    var onNewFrame: (() -> Void)? {
        get { stateLock.withLock { newFrameHandler } }
        set { stateLock.withLock { newFrameHandler = newValue } }
    }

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
        self.activeMaxFPS = max(maxFPS, 30)
        self.pixelSize = Self.clampedSize(pixelSize)

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw FGError("failed to create CVMetalTextureCache")
        }
        textureCache = cache
        detector = try ChangeDetector(device: device, pool: flow?.pool ?? TexturePool(device: device), queue: flow?.queue)
        super.init()
    }

    private static func clampedSize(_ size: CGSize) -> CGSize {
        CGSize(width: max(Int(size.width), 2), height: max(Int(size.height), 2))
    }

    private struct Configuration: Equatable {
        let pixelSize: CGSize
        let maxFPS: Int
        let crop: CGRect?
    }

    /// Called with stateLock held.
    private var configuration: Configuration {
        Configuration(pixelSize: pixelSize, maxFPS: paused ? 1 : activeMaxFPS, crop: sourceCrop)
    }

    private func makeConfiguration(_ settings: Configuration) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = Int(settings.pixelSize.width)
        c.height = Int(settings.pixelSize.height)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.maxFPS))
        c.queueDepth = flow == nil ? 8 : 5
        c.showsCursor = false      // the real cursor is drawn above our overlay by the system
        c.capturesAudio = false
        c.ignoreShadowsSingleWindow = true
        c.scalesToFit = false
        c.sourceRect = settings.crop ?? .null
        return c
    }

    /// Part of the display to capture (points), for a display filter standing in for a window.
    private var sourceCrop: CGRect?
    var crop: CGRect? {
        get { stateLock.withLock { sourceCrop } }
        set { stateLock.withLock { sourceCrop = newValue } }
    }

    func start() async throws {
        try await start(expectedRevision: nil)
    }

    private func start(expectedRevision: UInt64?) async throws {
        guard let (filter, settings, revision) = stateLock.withLock({ () -> (SCContentFilter, Configuration, UInt64)? in
            guard stream == nil, expectedRevision == nil || expectedRevision == streamRevision else { return nil }
            return (self.filter, configuration, streamRevision)
        }) else { return }
        let s = SCStream(filter: filter, configuration: makeConfiguration(settings), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let installed = stateLock.withLock {
            guard stream == nil, streamRevision == revision else { return false }
            stream = s
            configurationPending = configuration != settings
            return true
        }
        guard installed else { return }
        do {
            try await s.startCapture()
        } catch {
            stateLock.withLock {
                if stream === s { _ = detachStream() }
            }
            throw error
        }
        let started = stateLock.withLock {
            guard stream === s else { return false }
            streamStarted = true
            return true
        }
        if started { updateConfiguration() } else { try? await s.stopCapture() }
    }

    func stop() async {
        let s = stateLock.withLock { detachStream() }
        try? await s?.stopCapture()
    }

    /// Called with stateLock held.
    private func detachStream() -> SCStream? {
        let s = stream
        stream = nil
        streamRevision &+= 1
        streamStarted = false
        updatingConfiguration = false
        resetHistory()
        return s
    }

    /// Replace the stream with a new one on `filter`. A window's stream stops delivering frames
    /// after the window moves into or out of a fullscreen Space, and only a new stream recovers it.
    func restart(filter: SCContentFilter) async throws {
        let (s, revision) = stateLock.withLock {
            self.filter = filter
            let s = detachStream()
            return (s, streamRevision)
        }
        try? await s?.stopCapture()
        try await start(expectedRevision: revision)
    }

    /// Drop both ready frames and any in-flight work from the previous timeline.
    func reset() {
        stateLock.withLock { resetHistory() }
    }

    /// Called with stateLock held.
    private func resetHistory() {
        generation &+= 1
        last = nil
        store.clear()
    }

    func setPaused(_ paused: Bool) {
        stateLock.withLock {
            guard self.paused != paused else { return }
            self.paused = paused
            resetHistory()
            configurationPending = true
        }
        updateConfiguration()
    }

    func setMaxFPS(_ fps: Int) {
        stateLock.withLock {
            let fps = max(fps, 30)
            guard fps != activeMaxFPS else { return }
            activeMaxFPS = fps
            guard !paused else { return }
            configurationPending = true
        }
        updateConfiguration()
    }

    func resize(to pixelSize: CGSize) {
        stateLock.withLock {
            let pixelSize = Self.clampedSize(pixelSize)
            guard pixelSize != self.pixelSize else { return }
            self.pixelSize = pixelSize
            configurationPending = true
        }
        updateConfiguration()
    }

    /// Apply the latest settings after any in-flight update for this stream finishes.
    private func updateConfiguration() {
        guard let (stream, settings) = stateLock.withLock({ () -> (SCStream, Configuration)? in
            guard streamStarted, configurationPending, !updatingConfiguration, let stream else { return nil }
            configurationPending = false
            updatingConfiguration = true
            return (stream, configuration)
        }) else { return }
        stream.updateConfiguration(makeConfiguration(settings)) { [weak self] error in
            if let error { fputs("warning: stream configuration update failed: \(error.localizedDescription)\n", stderr) }
            self?.queue.async { [weak self] in
                guard let self else { return }
                let isCurrent = self.stateLock.withLock {
                    guard self.stream === stream else { return false }
                    self.updatingConfiguration = false
                    return true
                }
                if isCurrent { self.updateConfiguration() }
            }
        }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let (generation, prev) = stateLock.withLock({ () -> (UInt64, CapturedFrame?)? in
            guard !paused, self.stream === stream else { return nil }
            return (self.generation, last)
        }) else { return }
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete || status == .started,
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
        defer { withExtendedLifetime(cvTexture) {} }

        stats.recordDelivery()
        var changeMask: MTLTexture?
        var changedFraction = 1.0
        if let prev {
            let (changed, mask) = detector.compare(prev.aux?.copy ?? prev.texture, texture)
            if let mask { changedFraction = Double(changed) / Double(mask.width * mask.height) }
            if changed == 0 {
                if let mask { detector.recycle(mask) }
                return   // duplicate of the last new frame
            }
            changeMask = mask
        }

        var aux: FrameAux?
        var flowGroup: DispatchGroup?
        let neural = neuralEnabled ? self.neural : nil
        let prevSmall = neural == nil ? nil : prev?.aux?.small
        var reservedInference = false
        defer {
            if reservedInference { inferenceLock.withLock { inferenceBusy = false } }
        }
        if let flow {
            let a: FrameAux
            if let neural {
                let wantsInference = changedFraction >= 0.015 && prevSmall != nil
                if wantsInference {
                    reservedInference = inferenceLock.withLock {
                        guard !inferenceBusy else { return false }
                        inferenceBusy = true
                        return true
                    }
                }
                (a, flowGroup) = flow.processPipelined(frame: texture, prev: prev?.aux, changeMask: changeMask,
                                                       neural: neural, subpixel: !reservedInference,
                                                       onFlowComplete: stats.recordFlow(gpuSeconds:))
            } else {
                let (result, gpuSeconds) = flow.process(frame: texture, prev: prev?.aux, changeMask: changeMask)
                a = result
                stats.recordFlow(gpuSeconds: gpuSeconds)
            }
            changeMask = nil   // now owned by the aux
            let hasDominantMotion = a.globalMotion.contains { simd_length($0) >= 0.5 }
            a.isCut = a.isCut || (changedFraction > 0.5 && !hasDominantMotion)
            aux = a
        }

        if let changeMask { detector.recycle(changeMask) }

        frameIndex += 1
        let frame: CapturedFrame
        if let copy = aux?.copy {
            frame = CapturedFrame(index: frameIndex, pixelBuffer: nil, cvTexture: nil,
                                  texture: copy, displayTime: displayTime, arrivalTime: arrival, aux: aux)
        } else {
            frame = CapturedFrame(index: frameIndex, pixelBuffer: pixelBuffer, cvTexture: cvTexture,
                                  texture: texture, displayTime: displayTime, arrivalTime: arrival, aux: aux)
        }
        guard stateLock.withLock({
            guard self.generation == generation else { return false }
            last = frame
            return true
        }) else { return }

        guard self.neural != nil, let a = aux else {
            prev?.aux?.releaseAnalysisInputs()
            publish(frame, generation: generation)
            return
        }
        let prevAux = prev?.aux
        let pendingFlow = flowGroup
        let inference = DispatchGroup()
        // Keep the downscale for the next frame, but leave tiny changes to classic flow.
        if let neural, !a.isCut, changedFraction >= 0.015, a.flowFromPrev != nil {
            if reservedInference, let prevSmall, let small = a.small {
                reservedInference = false   // the queued inference now owns the reservation
                neuralQueue.async(group: inference) { [self] in
                    let t0 = CACurrentMediaTime()
                    let result = Result {
                        defer { inferenceLock.withLock { inferenceBusy = false } }
                        return try neural.infer(prevSmall, small)
                    }
                    switch result {
                    case .success(let output):
                        a.neural = output
                        a.neuralOwner = neural
                        stats.recordNeural(seconds: CACurrentMediaTime() - t0)
                    case .failure:
                        stats.recordNeuralFailure()
                    }
                }
            } else {
                stats.recordNeuralSkip()
            }
        }
        // Keep publication in order without blocking inference on classic GPU flow.
        publicationQueue.async {
            inference.wait()
            pendingFlow?.wait()
            prevAux?.releaseAnalysisInputs()
            self.publish(frame, generation: generation)
        }
    }

    private func publish(_ frame: CapturedFrame, generation: UInt64) {
        let (published, handler) = stateLock.withLock { () -> (Bool, (() -> Void)?) in
            guard self.generation == generation else { return (false, nil) }
            store.push(frame, readyTime: CACurrentMediaTime())
            return (true, newFrameHandler)
        }
        guard published else { return }
        stats.recordCapture(latency: frame.arrivalTime - frame.displayTime)
        handler?()
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stateLock.withLock({ streamStarted && stream === self.stream }) else { return }
        onError?(error)
    }
}
