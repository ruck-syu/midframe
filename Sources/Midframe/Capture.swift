import CoreMedia
import CoreVideo
import Metal
import os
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
    private let qualityGate: QualityGate?
    private let hudTracker: HUDMaskTracker?
    private let content: ContentType
    private let neuralQueue = DispatchQueue(label: "midframe.neural", qos: .userInteractive)
    private let warmUpQueue = DispatchQueue(label: "midframe.warmup", qos: .utility)
    private let publicationQueue = DispatchQueue(label: "midframe.publish", qos: .userInteractive)
    private let queue = DispatchQueue(label: "midframe.capture", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var streamStarted = false
    private var streamRevision: UInt64 = 0
    private var configurationPending = false
    private var configurationUpdateRetries = 0
    private var formatTransition = FormatTransition()
    private var activeMaxFPS: Int
    private var pixelSize: CGSize
    private var useNV12: Bool
    private var useHDR: Bool
    private var paused = false
    private var generation: UInt64 = 0
    private var frameIndex: UInt64 = 0
    private var usesNeural = true
    var neuralEnabled: Bool {
        get { stateLock.withLock { usesNeural } }
        set {
            stateLock.withLock {
                usesNeural = newValue
                updateWarmTimer()
            }
        }
    }
    private var keepANEWarm = false
    private var gpuContentionRelief = false
    private var nativePassthrough = false
    private var warmTimer: DispatchSourceTimer?
    private var warmUpInProgress = false
    private var lastNeuralActivity: CFTimeInterval = -.infinity
    private var lastFrameArrival: CFTimeInterval = -.infinity
    private var neuralBudgetSeconds: Double?
    private var neuralDurationEMA: Double?
    private var consecutiveDeadlineSkips = 0
    private var consecutiveStaleDrops = 0
    private var deadlineSkipTarget = 10
    /// The last accepted frame (the store may not have it yet while its inference runs).
    private var last: CapturedFrame?
    private var lastSkippedNativeInput = false
    // Reservations span history resets until the capture or neural queue releases them.
    private var inFlightInferences = 0
    private var inferenceBusy: Bool { inFlightInferences > 0 }
    /// Called (on an arbitrary queue) if the stream stops by itself.
    private var errorHandler: ((Error) -> Void)?
    var onError: ((Error) -> Void)? {
        get { stateLock.withLock { errorHandler } }
        set { stateLock.withLock { errorHandler = newValue } }
    }
    /// Called on the capture queue when a failed update restores the previous pixel formats.
    private var formatUpdateFailedHandler: ((_ appliedHDR: Bool, _ appliedNV12: Bool) -> Void)?
    var onFormatUpdateFailed: ((_ appliedHDR: Bool, _ appliedNV12: Bool) -> Void)? {
        get { stateLock.withLock { formatUpdateFailedHandler } }
        set { stateLock.withLock { formatUpdateFailedHandler = newValue } }
    }
    /// Called on the queue that publishes a distinct frame.
    private var newFrameHandler: (() -> Void)?
    var onNewFrame: (() -> Void)? {
        get { stateLock.withLock { newFrameHandler } }
        set { stateLock.withLock { newFrameHandler = newValue } }
    }

    static let warmUpIdleThreshold: Double = 0.120
    private static let warmUpIdleTimeout: CFTimeInterval = 0.5
    private static let neuralChangedFraction = 0.015
    private static let ticksToSeconds: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1_000_000_000
    }()

    init(device: MTLDevice, filter: SCContentFilter, pixelSize: CGSize, maxFPS: Int,
         store: FrameStore, stats: Stats, flow: FlowEstimator?, neural: NeuralFlow? = nil,
         useNV12: Bool = false, useHDR: Bool = false, content: ContentType = .games) throws {
        self.flow = flow
        self.neural = neural
        self.useNV12 = useNV12
        self.useHDR = useHDR
        self.content = content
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
        detector = try ChangeDetector(device: device, pool: flow?.pool)
        if let flow {
            guard let qualityQueue = device.makeCommandQueue() else {
                throw FGError("no Metal command queue for quality gate and HUD tracker")
            }
            qualityGate = try QualityGate(device: device, queue: qualityQueue)
            hudTracker = try HUDMaskTracker(device: device, pool: flow.pool, queue: qualityQueue)
        } else {
            qualityGate = nil
            hudTracker = nil
        }
        super.init()
    }

    deinit { warmTimer?.cancel() }

    private static func clampedSize(_ size: CGSize) -> CGSize {
        let w = Int(size.width), h = Int(size.height)
        return CGSize(width: max(2, w), height: max(2, h))
    }

    struct Configuration: Equatable {
        let pixelSize: CGSize
        let maxFPS: Int
        let crop: CGRect?
        let useNV12: Bool
        let useHDR: Bool

        var pixelFormat: OSType {
            if useHDR { return kCVPixelFormatType_64RGBAHalf }
            return useNV12 ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_32BGRA
        }

        func hasSameFrameLayout(as other: Configuration?) -> Bool {
            pixelSize == other?.pixelSize && pixelFormat == other?.pixelFormat
        }

        func matchesSample(pixelFormat: OSType, size: CGSize) -> Bool {
            self.pixelFormat == pixelFormat
                && abs(size.width - pixelSize.width) <= 2
                && abs(size.height - pixelSize.height) <= 2
        }
    }

    struct FormatTransition {
        private(set) var appliedConfiguration: Configuration?
        private(set) var inFlightConfiguration: Configuration?
        private var configurationBeforeUpdate: Configuration?
        private var promotedInFlight = false

        mutating func beginUpdate(_ settings: Configuration) {
            configurationBeforeUpdate = appliedConfiguration
            inFlightConfiguration = settings
            promotedInFlight = false
        }

        mutating func finishUpdate(succeeded: Bool, desired: Configuration) -> Configuration? {
            guard let settings = inFlightConfiguration else { return nil }
            let previous = configurationBeforeUpdate
            let promoted = promotedInFlight
            appliedConfiguration = (succeeded || promoted) ? settings : previous
            inFlightConfiguration = nil
            configurationBeforeUpdate = nil
            promotedInFlight = false

            // Preserve a newer format request that arrived while this update was pending.
            guard !succeeded, !promoted, let previous,
                  desired.useHDR == settings.useHDR, desired.useNV12 == settings.useNV12,
                  settings.useHDR != previous.useHDR || settings.useNV12 != previous.useNV12 else { return nil }
            return previous
        }

        mutating func acceptsSample(pixelFormat: OSType, size: CGSize) -> Bool {
            if let inFlight = inFlightConfiguration {
                if inFlight.matchesSample(pixelFormat: pixelFormat, size: size) {
                    // WindowServer can deliver the new layout before the update completion runs.
                    appliedConfiguration = inFlight
                    promotedInFlight = true
                    return true
                }
                // While a pixel-format switch is in flight, the overlay/renderer has already
                // switched to the new format; reject old-format samples until completion or rollback.
                if inFlight.pixelFormat != appliedConfiguration?.pixelFormat {
                    return false
                }
            }
            if let applied = appliedConfiguration, applied.matchesSample(pixelFormat: pixelFormat, size: size) {
                return true
            }
            return false
        }
    }

    /// Called with stateLock held.
    private var desiredConfiguration: Configuration {
        Configuration(pixelSize: pixelSize, maxFPS: paused ? 1 : activeMaxFPS, crop: sourceCrop,
                      useNV12: useNV12, useHDR: useHDR)
    }

    private func makeConfiguration(_ settings: Configuration) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = Int(settings.pixelSize.width)
        c.height = Int(settings.pixelSize.height)
        c.pixelFormat = settings.pixelFormat
        if settings.useHDR {
            if #available(macOS 15, *) { c.captureDynamicRange = .hdrLocalDisplay }
            c.colorSpaceName = CGColorSpace.extendedLinearDisplayP3
        } else if settings.useNV12 {
            c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        }
        // SDR formats leave colorSpaceName unset so they use the same capture color space.
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.maxFPS))
        c.queueDepth = flow == nil ? 8 : (content == .games ? 3 : 5)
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
            return (self.filter, desiredConfiguration, streamRevision)
        }) else { return }
        let s = SCStream(filter: filter, configuration: makeConfiguration(settings), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let installed = stateLock.withLock {
            guard stream == nil, streamRevision == revision else { return false }
            stream = s
            formatTransition.beginUpdate(settings)
            configurationPending = desiredConfiguration != settings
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
            let desired = desiredConfiguration
            _ = formatTransition.finishUpdate(succeeded: true, desired: desired)
            streamStarted = true
            updateWarmTimer()
            return true
        }
        if started { updateConfiguration() } else { try? await s.stopCapture() }
    }

    func takeRestartModel() -> NeuralFlow.RestartModel? {
        neural?.takeRestartModel()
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
        updateWarmTimer()
        formatTransition = FormatTransition()
        configurationUpdateRetries = 0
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
        last?.aux?.releaseAnalysisInputs()
        last = nil
        lastSkippedNativeInput = false
        lastFrameArrival = -.infinity
        consecutiveDeadlineSkips = 0
        consecutiveStaleDrops = 0
        deadlineSkipTarget = 10
        store.clear()
        // Order the tracking reset between publications from the old and new generations.
        if flow != nil {
            publicationQueue.async { [qualityGate, hudTracker] in
                qualityGate?.reset()
                hudTracker?.reset()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        stateLock.withLock {
            guard self.paused != paused else { return }
            self.paused = paused
            // Keep the pool warm through short window moves and fullscreen animations.
            if let trim = flow?.pool.updateCapturePause(paused) {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: trim)
            }
            updateWarmTimer()
            resetHistory()
            configurationUpdateRetries = 0
            configurationPending = true
        }
        updateConfiguration()
    }

    func setPixelFormats(useNV12: Bool, useHDR: Bool) {
        let changed = stateLock.withLock {
            guard self.useNV12 != useNV12 || self.useHDR != useHDR else { return false }
            self.useNV12 = useNV12
            self.useHDR = useHDR
            resetHistory()
            configurationUpdateRetries = 0
            configurationPending = true
            return true
        }
        if changed { updateConfiguration() }
    }

    func hasDesiredPixelFormats(useNV12: Bool, useHDR: Bool) -> Bool {
        stateLock.withLock { self.useNV12 == useNV12 && self.useHDR == useHDR }
    }

    func setNeuralDeadlineBudget(_ seconds: Double?) {
        stateLock.withLock {
            neuralBudgetSeconds = seconds
            if seconds == nil {
                consecutiveDeadlineSkips = 0
        consecutiveStaleDrops = 0
                deadlineSkipTarget = 10
            }
        }
    }

    func setKeepANEWarm(_ on: Bool) {
        stateLock.withLock {
            keepANEWarm = on
            updateWarmTimer()
        }
    }

    func setGPUContentionRelief(_ active: Bool) {
        stateLock.withLock {
            guard content == .games, gpuContentionRelief != active else { return }
            gpuContentionRelief = active
            updateWarmTimer()
        }
    }

    func setNativePassthrough(_ active: Bool) {
        stateLock.withLock {
            guard nativePassthrough != active else { return }
            nativePassthrough = active
            updateWarmTimer()
        }
    }

    /// Read with stateLock held.
    private var canRunNeural: Bool {
        Self.shouldRunNeural(enabled: usesNeural, relief: gpuContentionRelief, nativePassthrough: nativePassthrough)
    }

    /// Read with stateLock held.
    private var canKeepANEWarm: Bool {
        keepANEWarm && content == .games && streamStarted && !paused && canRunNeural && neural != nil
    }

    static func shouldWarmANE(idleFor secondsSinceLastNeural: Double, sinceLastFrame secondsSinceLastFrame: Double,
                              inferenceBusy: Bool, deadlineSkips: Int) -> Bool {
        !inferenceBusy && deadlineSkips == 0 && secondsSinceLastFrame < warmUpIdleTimeout
            && secondsSinceLastNeural >= warmUpIdleThreshold
    }

    static func shouldReserveInference(content: ContentType, inFlight: Int) -> Bool {
        inFlight < (content == .video ? 2 : 1)
    }

    static func shouldSuppressClassicFallback(content: ContentType, neuralAvailable: Bool, neuralEnabled: Bool,
                                              isCut: Bool, changedFraction: Double, hasNeuralOutput: Bool) -> Bool {
        content == .video && neuralAvailable && neuralEnabled && !isCut
            && changedFraction >= neuralChangedFraction && !hasNeuralOutput
    }

    /// Called with stateLock held.
    private func updateWarmTimer() {
        guard canKeepANEWarm else {
            stopWarmUpTimer()
            return
        }
        guard warmTimer == nil, CACurrentMediaTime() - lastFrameArrival < Self.warmUpIdleTimeout else { return }

        let timer = DispatchSource.makeTimerSource(queue: warmUpQueue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.warmANEIfIdle() }
        warmTimer = timer
        timer.activate()
    }

    /// Called with stateLock held.
    private func stopWarmUpTimer() {
        warmTimer?.cancel()
        warmTimer = nil
    }

    private func warmANEIfIdle() {
        guard let neural, stateLock.withLock({
            guard warmTimer != nil, canKeepANEWarm, !warmUpInProgress else { return false }
            let now = CACurrentMediaTime()
            let secondsSinceLastFrame = now - lastFrameArrival
            guard secondsSinceLastFrame < Self.warmUpIdleTimeout else {
                stopWarmUpTimer()
                return false
            }
            guard Self.shouldWarmANE(idleFor: now - lastNeuralActivity, sinceLastFrame: secondsSinceLastFrame,
                                     inferenceBusy: inferenceBusy, deadlineSkips: consecutiveDeadlineSkips) else {
                return false
            }
            warmUpInProgress = true
            return true
        }) else { return }
        let warmed = neural.warmUp()
        stateLock.withLock {
            lastNeuralActivity = CACurrentMediaTime()
            warmUpInProgress = false
        }
        if warmed { stats.recordANEWarmTick() }
    }

    func setMaxFPS(_ fps: Int) {
        stateLock.withLock {
            let fps = max(fps, 30)
            guard fps != activeMaxFPS else { return }
            activeMaxFPS = fps
            guard !paused else { return }
            configurationUpdateRetries = 0
            configurationPending = true
        }
        updateConfiguration()
    }

    func resize(to pixelSize: CGSize) {
        stateLock.withLock {
            let pixelSize = Self.clampedSize(pixelSize)
            guard pixelSize != self.pixelSize else { return }
            self.pixelSize = pixelSize
            configurationUpdateRetries = 0
            configurationPending = true
        }
        updateConfiguration()
    }

    /// Apply the latest settings after any in-flight update for this stream finishes.
    private func updateConfiguration() {
        guard let (stream, settings) = stateLock.withLock({ () -> (SCStream, Configuration)? in
            guard streamStarted, configurationPending, formatTransition.inFlightConfiguration == nil,
                  let stream else { return nil }
            configurationPending = false
            let settings = desiredConfiguration
            guard settings != formatTransition.appliedConfiguration else {
                configurationUpdateRetries = 0
                return nil
            }
            formatTransition.beginUpdate(settings)
            return (stream, settings)
        }) else { return }
        stream.updateConfiguration(makeConfiguration(settings)) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self else { return }
                let (isCurrent, restored) = self.stateLock.withLock { () -> (Bool, Configuration?) in
                    guard self.stream === stream else { return (false, nil) }
                    let desired = self.desiredConfiguration
                    let previous = self.formatTransition.appliedConfiguration
                    let restored = self.formatTransition.finishUpdate(succeeded: error == nil, desired: desired)
                    if self.formatTransition.appliedConfiguration != previous,
                       self.formatTransition.appliedConfiguration?.hasSameFrameLayout(as: previous) != true {
                        self.resetHistory()
                    }
                    if let restored {
                        self.useHDR = restored.useHDR
                        self.useNV12 = restored.useNV12
                    }
                    if error == nil {
                        self.configurationUpdateRetries = 0
                    } else if self.desiredConfiguration != self.formatTransition.appliedConfiguration,
                              self.configurationUpdateRetries < 2 {
                        self.configurationUpdateRetries += 1
                        self.configurationPending = true
                    }
                    return (true, restored)
                }
                guard isCurrent else { return }
                if let error {
                    fputs("warning: stream configuration update failed: \(error.localizedDescription)\n", stderr)
                }
                if let restored { self.onFormatUpdateFailed?(restored.useHDR, restored.useNV12) }
                self.updateConfiguration()
            }
        }
    }

    // MARK: SCStreamOutput

    static func shouldDropStaleGameSample(content: ContentType, hasPrevious: Bool, arrivalLag: Double,
                                          consecutiveDrops: Int = 0) -> Bool {
        content == .games && hasPrevious && arrivalLag > 0.030 && consecutiveDrops < 2
    }

    static func shouldUseLightweightFlow(content: ContentType, reservedInference: Bool, relief: Bool) -> Bool {
        content == .games && reservedInference && !relief
    }

    static func shouldRunNeural(enabled: Bool, relief: Bool, nativePassthrough: Bool) -> Bool {
        enabled && !relief && !nativePassthrough
    }

    static func shouldRecoverClassicFlow(hasNeuralOutput: Bool, isCurrent: Bool, reliefActive: Bool) -> Bool {
        !hasNeuralOutput && isCurrent && !reliefActive
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete || status == .started,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let (generation, prev, skippedPreviousNativeInput) = stateLock.withLock({
            () -> (UInt64, CapturedFrame?, Bool)? in
            guard !paused, self.stream === stream else { return nil }
            let previous = formatTransition.appliedConfiguration
            guard formatTransition.acceptsSample(pixelFormat: pixelFormat, size: size) else { return nil }
            if formatTransition.appliedConfiguration != previous { resetHistory() }
            return (self.generation, last, lastSkippedNativeInput)
        }) else { return }

        let arrival = CACurrentMediaTime()
        var displayTime = arrival
        if let ticks = (info[.displayTime] as? NSNumber)?.uint64Value {
            displayTime = Double(ticks) * Self.ticksToSeconds
        }
        let dropStale = stateLock.withLock {
            let drop = Self.shouldDropStaleGameSample(content: content, hasPrevious: prev != nil,
                                                      arrivalLag: arrival - displayTime,
                                                      consecutiveDrops: consecutiveStaleDrops)
            if drop {
                consecutiveStaleDrops += 1
                lastFrameArrival = arrival
            } else {
                consecutiveStaleDrops = 0
            }
            return drop
        }
        if dropStale {
            stats.recordDelivery()
            return
        }

        let input: FlowInput
        let cvTexture: CVMetalTexture
        let cvChroma: CVMetalTexture?
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard flow != nil, CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
                  let (y, yWrapper) = wrap(pixelBuffer, as: .r8Unorm, plane: 0),
                  let (cbcr, chromaWrapper) = wrap(pixelBuffer, as: .rg8Unorm, plane: 1) else { return }
            let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil)
            let is601 = attachment.map { CFEqual($0, kCVImageBufferYCbCrMatrix_ITU_R_601_4) } ?? false
            let location = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, nil)
            let isLeft = location.map {
                CFEqual($0, kCVImageBufferChromaLocation_Left)
                    || CFEqual($0, kCVImageBufferChromaLocation_TopLeft)
                    || CFEqual($0, kCVImageBufferChromaLocation_BottomLeft)
            } ?? false
            input = .nv12(y: y, cbcr: cbcr, matrix: is601 ? .bt601Full : .bt709Full,
                          chromaLocation: isLeft ? .left : .center)
            cvTexture = yWrapper
            cvChroma = chromaWrapper
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf:
            let format: MTLPixelFormat = pixelFormat == kCVPixelFormatType_64RGBAHalf ? .rgba16Float : .bgra8Unorm
            guard let (texture, wrapper) = wrap(pixelBuffer, as: format) else { return }
            input = .bgra(texture)
            cvTexture = wrapper
            cvChroma = nil
        default:
            return
        }
        defer { withExtendedLifetime((pixelBuffer, cvTexture, cvChroma)) {} }

        stats.recordDelivery()
        var changeMask: MTLTexture?
        var changedFraction = 1.0
        var previousAux: FrameAux?
        // At 1080p the shared flag can cost more than the mask on dense motion.
        // Only bypass the mask for large frames when no flow stage consumes it.
        if let prev, flow == nil, case .bgra(let texture) = input, texture.width * texture.height >= 2560 * 1440 {
            guard detector.differs(prev.texture, texture) else { return }
        } else if let prev, let (changed, mask) = compare(input, to: prev) {
            if let mask {
                changedFraction = Double(changed) / Double(mask.width * mask.height)
                previousAux = prev.aux
            }
            if changed == 0 {
                if let mask { detector.recycle(mask) }
                return   // duplicate of the last new frame
            }
            changeMask = mask
        }

        var aux: FrameAux?
        var flowGroup: DispatchGroup?
        var lightweightFlowTiming: OSAllocatedUnfairLock<Double>?
        var hasDominantMotion = false
        let neural = neuralEnabled ? self.neural : nil
        let prevSmall = neural == nil ? nil : previousAux?.small
        // Recreate the previous input only when leaving native passthrough and a pair needs it.
        let previousNeuralFrame = skippedPreviousNativeInput && previousAux != nil && prevSmall == nil ? prev : nil
        var reservedInference = false
        var skippedNeuralDeadline = false
        var skippedNativeInput = false
        defer {
            if reservedInference { stateLock.withLock { inFlightInferences -= 1 } }
        }
        if let flow {
            let a: FrameAux
            if let neural {
                var relief = false
                let prepareNeuralInput = stateLock.withLock {
                    skippedNativeInput = nativePassthrough
                    relief = gpuContentionRelief
                    guard canRunNeural, self.generation == generation else { return false }
                    // Frames that arrive during a warm-up can still use subpixel classic flow.
                    guard previousAux != nil, changedFraction >= Self.neuralChangedFraction, !warmUpInProgress,
                          Self.shouldReserveInference(content: content, inFlight: inFlightInferences) else {
                        return true
                    }
                    if previousNeuralFrame == nil, content == .games,
                       let budget = neuralBudgetSeconds, let duration = neuralDurationEMA,
                       duration > budget, consecutiveDeadlineSkips < deadlineSkipTarget {
                        // Only the last skipped pair needs a model input for the next pair's probe.
                        skippedNeuralDeadline = true
                        return consecutiveDeadlineSkips + 1 == deadlineSkipTarget
                    }
                    reservedInference = prevSmall != nil || previousNeuralFrame != nil
                    if reservedInference { inFlightInferences += 1 }
                    return true
                }
                let lightweightFlow = Self.shouldUseLightweightFlow(content: content,
                                                                   reservedInference: reservedInference, relief: relief)
                let timing = lightweightFlow ? OSAllocatedUnfairLock(initialState: 0.0) : nil
                lightweightFlowTiming = timing
                (a, flowGroup) = flow.processPipelined(frame: input, prev: previousAux, changeMask: changeMask,
                                                       neural: prepareNeuralInput ? neural : nil,
                                                       content: content,
                                                       subpixel: !reservedInference,
                                                       lightweightFlow: lightweightFlow) { [stats] seconds in
                    if let timing { timing.withLock { $0 = seconds } }
                    else { stats.recordFlow(gpuSeconds: seconds) }
                }
            } else {
                let (result, gpuSeconds) = flow.process(frame: input, prev: previousAux, changeMask: changeMask,
                                                        content: content, subpixel: true)
                a = result
                stats.recordFlow(gpuSeconds: gpuSeconds)
            }
            changeMask = nil   // now owned by the aux
            hasDominantMotion = a.globalMotion.contains { simd_length($0) >= 0.5 }
            if content != .games && changedFraction > 0.5 && !hasDominantMotion { a.isCut = true }
            aux = a
        }

        if let changeMask { detector.recycle(changeMask) }

        let nextIndex = frameIndex + 1
        let frame: CapturedFrame
        if let copy = aux?.copy {
            frame = CapturedFrame(index: nextIndex, pixelBuffer: nil, cvTexture: nil,
                                  texture: copy, displayTime: displayTime, arrivalTime: arrival, aux: aux)
        } else if case .bgra(let texture) = input {
            frame = CapturedFrame(index: nextIndex, pixelBuffer: pixelBuffer, cvTexture: cvTexture,
                                  texture: texture, displayTime: displayTime, arrivalTime: arrival, aux: aux)
        } else {
            return  // A failed NV12 conversion has no BGRA frame to publish.
        }
        guard stateLock.withLock({
            guard self.generation == generation else { return false }
            frameIndex = nextIndex
            last = frame
            lastSkippedNativeInput = skippedNativeInput
            lastFrameArrival = arrival
            if warmTimer == nil { updateWarmTimer() }
            return true
        }) else { return }
        // Keep the gate's luma inputs alive until deferred publication.
        let prevLuma = previousAux?.retainLumaLevel0()
        let curLuma = aux?.retainLumaLevel0()
        let classicFallback: (() -> Double)?
        if lightweightFlowTiming != nil, flowGroup != nil, let aux, let previousAux {
            classicFallback = flow?.makeClassicFlowFallback(for: aux, prev: previousAux)
        } else {
            classicFallback = nil
        }
        prev?.aux?.releaseAnalysisInputs()

        guard let a = aux else {
            publish(frame, generation: generation)
            return
        }
        let finish = { [self, changedFraction, hasDominantMotion] in
            guard stateLock.withLock({ self.generation == generation }) else { return }
            if content == .video,
               Self.shouldSuppressClassicFallback(content: content, neuralAvailable: self.neural != nil,
                                                  neuralEnabled: neuralEnabled, isCut: a.isCut,
                                                  changedFraction: changedFraction, hasNeuralOutput: a.neural != nil) {
                a.isCut = true
            }
            var gated: Bool?
            if a.isCut { qualityGate?.reset() }
            if let qualityGate, let prevLuma, let curLuma {
                withExtendedLifetime((prevLuma.token, curLuma.token)) {
                    let field = a.flowFromPrev
                    let result = qualityGate.evaluateAndTrackHUD(
                        hudTracker: hudTracker, prevLuma: prevLuma.texture, curLuma: curLuma.texture,
                        flowA: field?.a, flowB: field?.b, neuralFlow: a.neural?.flow, changeMask: a.changeMask,
                        changedFraction: changedFraction, hasDominantMotion: hasDominantMotion, content: content,
                        evaluateGate: !a.isCut && field != nil)
                    gated = result.assessment?.shouldGate
                    if gated == true {
                        a.qualityGated = true
                        a.isCut = true
                    }
                    a.hudMask = result.hudMask
                }
            }
            publish(frame, generation: generation, gated: gated)
        }
        guard self.neural != nil else {
            publicationQueue.sync(execute: finish)
            return
        }
        let pendingFlow = flowGroup
        let inference = DispatchGroup()
        // Leave tiny changes to classic flow.
        if let neural, !skippedNativeInput, !a.isCut, changedFraction >= Self.neuralChangedFraction,
           a.flowFromPrev != nil {
            if reservedInference, let small = a.small {
                reservedInference = false   // the queued inference now owns the reservation
                neuralQueue.async(group: inference) { [self] in
                    defer { stateLock.withLock { inFlightInferences -= 1 } }
                    guard stateLock.withLock({ canRunNeural && self.generation == generation }) else { return }
                    guard let prevSmall = prevSmall ?? previousNeuralFrame.flatMap({ neural.shrink($0.texture) }),
                          stateLock.withLock({ canRunNeural && self.generation == generation }) else {
                        stats.recordNeuralSkip()
                        return
                    }
                    let started = CACurrentMediaTime()
                    let result = Result { try neural.infer(prevSmall, small) }
                    let finished = CACurrentMediaTime()
                    let duration = finished - started
                    stateLock.withLock {
                        lastNeuralActivity = finished
                        guard self.generation == generation else { return }
                        let wasDeadlineProbe = consecutiveDeadlineSkips > 0
                        consecutiveDeadlineSkips = 0
        consecutiveStaleDrops = 0
                        guard case .success = result else { return }
                        let ema = neuralDurationEMA ?? duration
                        neuralDurationEMA = ema + 0.25 * (duration - ema)
                        if let budget = neuralBudgetSeconds {
                            if duration <= budget {
                                deadlineSkipTarget = 10
                                if ema > budget { neuralDurationEMA = duration }
                            } else if wasDeadlineProbe {
                                deadlineSkipTarget = min(24, deadlineSkipTarget * 2)
                            }
                        }
                    }
                    switch result {
                    case .success(let output):
                        a.neural = output
                        a.neuralOwner = neural
                        stats.recordNeural(seconds: duration)
                    case .failure:
                        stats.recordNeuralFailure()
                    }
                }
            } else {
                stats.recordNeuralSkip()
                if skippedNeuralDeadline {
                    stateLock.withLock {
                        if self.generation == generation, neuralBudgetSeconds != nil {
                            consecutiveDeadlineSkips += 1
                        }
                    }
                    stats.recordNeuralDeadlineSkip()
                }
            }
        }
        // Keep publication in order without blocking inference on classic GPU flow.
        publicationQueue.async { [self, lightweightFlowTiming] in
            inference.wait()
            pendingFlow?.wait()
            if let timing = lightweightFlowTiming {
                let shouldRecover = stateLock.withLock {
                    Self.shouldRecoverClassicFlow(hasNeuralOutput: a.neural != nil,
                                                  isCurrent: self.generation == generation,
                                                  reliefActive: gpuContentionRelief)
                }
                let fallbackSeconds = shouldRecover ? classicFallback?() ?? 0 : 0
                stats.recordFlow(gpuSeconds: timing.withLock { $0 } + fallbackSeconds)
            }
            finish()
        }
    }

    private func wrap(_ buffer: CVPixelBuffer, as format: MTLPixelFormat, plane: Int? = nil)
        -> (MTLTexture, CVMetalTexture)? {
        let width = plane.map { CVPixelBufferGetWidthOfPlane(buffer, $0) } ?? CVPixelBufferGetWidth(buffer)
        let height = plane.map { CVPixelBufferGetHeightOfPlane(buffer, $0) } ?? CVPixelBufferGetHeight(buffer)
        var wrapper: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, buffer, nil, format, width, height, plane ?? 0, &wrapper)
        guard rc == kCVReturnSuccess, let wrapper, let texture = CVMetalTextureGetTexture(wrapper) else { return nil }
        return (texture, wrapper)
    }

    private func compare(_ input: FlowInput, to prev: CapturedFrame) -> (Int, MTLTexture?)? {
        switch input {
        case .bgra(let texture):
            guard prev.aux?.nv12Color == nil else { return nil }
            return detector.compare(prev.aux?.copy ?? prev.texture, texture)
        case .nv12(let y, let cbcr, let matrix, let location):
            guard let prevColor = prev.aux?.nv12Color, prevColor == (matrix, location),
                  let planes = prev.aux?.retainNV12() else { return nil }
            return withExtendedLifetime(planes.token) {
                detector.compareNV12(yA: planes.y, cbcrA: planes.cbcr, yB: y, cbcrB: cbcr)
            }
        }
    }

    private func publish(_ frame: CapturedFrame, generation: UInt64, gated: Bool? = nil) {
        let (published, handler) = stateLock.withLock { () -> (Bool, (() -> Void)?) in
            guard self.generation == generation else { return (false, nil) }
            store.push(frame, readyTime: CACurrentMediaTime())
            return (true, newFrameHandler)
        }
        guard published else { return }
        if let gated { stats.recordGate(gated: gated) }
        stats.recordCapture(latency: frame.arrivalTime - frame.displayTime)
        handler?()
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stateLock.withLock({
            guard streamStarted, stream === self.stream else { return false }
            streamStarted = false
            updateWarmTimer()
            return true
        }) else { return }
        onError?(error)
    }
}
