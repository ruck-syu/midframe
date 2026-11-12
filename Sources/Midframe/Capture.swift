import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import ScreenCaptureKit
import simd

/// Wraps an SCStream and turns each new frame into a CapturedFrame in the FrameStore.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let filter: SCContentFilter
    private let config: SCStreamConfiguration
    private let store: FrameStore
    private let stats: Stats
    private let textureCache: CVMetalTextureCache
    private let detector: ChangeDetector
    private let flow: FlowEstimator?
    private let queue = DispatchQueue(label: "midframe.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var frameIndex: UInt64 = 0
    /// Called (on an arbitrary queue) if the stream stops by itself.
    var onError: ((Error) -> Void)?

    private static let ticksToSeconds: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1_000_000_000
    }()

    init(device: MTLDevice, filter: SCContentFilter, pixelSize: CGSize, maxFPS: Int,
         store: FrameStore, stats: Stats, flow: FlowEstimator?) throws {
        self.flow = flow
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

    func start() async throws {
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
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
        let prev = store.latest()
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
        store.push(frame, readyTime: CACurrentMediaTime())
        stats.recordCapture(latency: arrival - displayTime)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
