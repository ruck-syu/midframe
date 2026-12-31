import CoreML
import CoreVideo
import Foundation
import Metal

/// Midframe's learned motion estimator (MidNet, distilled from RIFE; see ml/).
///
/// Each captured frame is shrunk on the GPU to the model's fixed input size (a BGRA IOSurface the
/// Neural Engine reads directly). For each pair of consecutive frames the model predicts, for the
/// midpoint in time and at 1/4 of its input resolution:
///   flow.xy  where each midpoint pixel's content is in the previous frame (input px)
///   flow.zw  where it is in the next frame
///   mask     how much of the blend comes from the previous frame
///   conf     optional learned confidence in the interpolation
/// The renderer does the warp at full resolution (`fg_neural`), so output sharpness doesn't depend
/// on the model's input size.
final class NeuralFlow {
    /// The model's input size (from the model; 960x544 by default). Outputs are 1/4 of it.
    let inputWidth: Int
    let inputHeight: Int
    let outputChannels: Int
    var hasConfidenceChannel: Bool { outputChannels == 6 }
    var outputWidth: Int { inputWidth / 4 }
    var outputHeight: Int { inputHeight / 4 }

    let modelURL: URL
    let hasTimeInput: Bool
    // Protected by inferenceLock after initialization. Only a stopped session can
    // relinquish its model. Queued work from that session must never use it again.
    private var model: MLModel?
    private var modelHealthy = true
    private let restartKey: RestartKey?
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let shrinkPipelines: (sdr: MTLComputePipelineState, hdr: MTLComputePipelineState)
    private let fastShrinkPipelines: (sdr: MTLComputePipelineState, hdr: MTLComputePipelineState)
    private let textureCache: CVMetalTextureCache
    private let bufferPool: CVPixelBufferPool
    private let tInput: MLMultiArray?
    private let outputShape: [NSNumber]
    private let outputBacking: (array: MLMultiArray, strides: [NSNumber])?
    private var predictionOptions: MLPredictionOptions?
    // Preserve serialization between real predictions while letting frames skip a busy warm-up.
    private let frameInferenceLock = NSLock()
    private let inferenceLock = NSLock()
    private var warmUpInput: MLDictionaryFeatureProvider?
    private let flowStaging: UnsafeMutablePointer<SIMD4<Float16>>
    private var maskStaging: UnsafeMutablePointer<Float16>?
    private let maskConfStaging: UnsafeMutablePointer<SIMD2<Float16>>?
    private let lock = NSLock()
    private var freeOutputs: [(flow: MTLTexture, mask: MTLTexture)] = []

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler lin(coord::normalized, filter::linear, address::clamp_to_edge);
    constant ushort shrinkTaps [[function_constant(0)]];
    constant bool shrinkHDR [[function_constant(1)]];

    inline float3 tonemapHDR(float3 x) {
        float3 p = max(x, 0.0f);
        const float k = 0.75f;
        float3 over = max(p - k, 0.0f);
        float3 shoulder = k + (1.0f - k) * over / ((1.0f - k) + over);
        return select(shoulder, p, p <= k);
    }

    // Spread 2x2 or 4x4 bilinear taps over each output pixel's footprint.
    kernel void fg_shrink(texture2d<half> src [[texture(0)]],
                          texture2d<half, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 dsz = float2(dst.get_width(), dst.get_height());
        float2 cell = 1.0 / dsz;
        float tapStep = 1.0 / float(shrinkTaps);
        float3 acc = 0.0;
        for (int y = 0; y < shrinkTaps; y++)
            for (int x = 0; x < shrinkTaps; x++)
                acc += float3(src.sample(lin, (float2(gid) + (float2(x, y) + 0.5) * tapStep) * cell).rgb);
        float3 rgb = acc * (tapStep * tapStep);
        if (shrinkHDR) {
            // MidNet expects display-encoded input. Compress linear highlights before sRGB encoding.
            rgb = tonemapHDR(rgb);
            rgb = select(12.92f * rgb, 1.055f * pow(rgb, float3(1.0f / 2.4f)) - 0.055f,
                         rgb > 0.0031308f);
        }
        dst.write(half4(half3(rgb), 1.0h), gid);
    }
    """

    /// Model file stem for a content type's fine-tuned model (Models/MidNet-<key>).
    static func key(_ c: ContentType) -> String { c == .games ? "game" : c.rawValue }

    /// The model: $MIDFRAME_MODEL, else the content's fine-tuned model if there is one, else the
    /// general one; inside the app bundle (compiled) or Models/ in a source checkout.
    static func locateModel(content: ContentType?) -> URL? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["MIDFRAME_MODEL"], fm.fileExists(atPath: env) {
            return URL(fileURLWithPath: env)
        }
        var names = ["MidNet"]
        if let content { names.insert("MidNet-\(key(content))", at: 0) }
        var dirs = [URL(fileURLWithPath: fm.currentDirectoryPath)]
        dirs.append(URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent())
        for name in names {
            if let u = Bundle.main.url(forResource: name, withExtension: "mlmodelc") { return u }
            for start in dirs {
                var d = start
                for _ in 0..<6 {
                    let u = d.appendingPathComponent("Models/\(name).mlpackage")
                    if fm.fileExists(atPath: u.path) { return u }
                    d.deleteLastPathComponent()
                }
            }
        }
        return nil
    }

    /// The content type this model was fine-tuned for (from its name), nil for the general model.
    var specialization: String? {
        let stem = modelURL.deletingPathExtension().lastPathComponent
        return stem.hasPrefix("MidNet-") ? String(stem.dropFirst("MidNet-".count)) : nil
    }

    /// Compiles an .mlpackage once and caches the result next to other caches.
    private static func compiled(_ url: URL) throws -> URL {
        guard url.pathExtension == "mlpackage" else { return url }
        let fm = FileManager.default
        let baseCache = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let cacheDir = baseCache.appendingPathComponent("Midframe")
        let stamp = ((try? fm.attributesOfItem(atPath: url.appendingPathComponent("Data").path)[.modificationDate]) as? Date)?
            .timeIntervalSince1970 ?? 0
        let dest = cacheDir.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(Int(stamp)).mlmodelc")
        if fm.fileExists(atPath: dest.path) { return dest }
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let tmp = try MLModel.compileModel(at: url)
        let staging = cacheDir.appendingPathComponent("\(dest.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try fm.moveItem(at: tmp, to: staging)
        } catch {
            try? fm.removeItem(at: tmp)
            if fm.fileExists(atPath: dest.path) { return dest }
            throw error
        }
        do {
            try fm.moveItem(at: staging, to: dest)
            return dest
        } catch {
            try? fm.removeItem(at: staging)
            if fm.fileExists(atPath: dest.path) { return dest }
            throw error
        }
    }

    // Only consider the app's compiled resources. Source packages and custom
    // models may be edited independently of the running app.
    struct RestartKey: Equatable {
        let url: URL
        let units: MLComputeUnits
        private struct Stamp: Equatable {
            let inode: ino_t
            let seconds: Int
            let nanoseconds: Int
        }
        private let files: [String: Stamp]

        init?(_ url: URL, units: MLComputeUnits) {
            guard url.pathExtension == "mlmodelc", ProcessInfo.processInfo.environment["MIDFRAME_MODEL"] == nil,
                  let entries = try? FileManager.default.subpathsOfDirectory(atPath: url.path), !entries.isEmpty else { return nil }
            var files: [String: Stamp] = [:]
            for path in entries + [""] {
                var info = stat()
                guard lstat(url.appendingPathComponent(path).path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else {
                    return nil
                }
                files[path] = Stamp(inode: info.st_ino, seconds: info.st_ctimespec.tv_sec,
                                    nanoseconds: info.st_ctimespec.tv_nsec)
            }
            self.url = url
            self.units = units
            self.files = files
        }
    }

    /// A single-use transfer between adjacent GUI sessions, never a process cache.
    final class RestartModel {
        private let lock = NSLock()
        private let key: RestartKey
        private var model: MLModel?

        fileprivate init(_ model: MLModel, key: RestartKey) {
            self.model = model
            self.key = key
        }

        fileprivate func take(matching key: RestartKey?) -> MLModel? {
            lock.withLock {
                defer { model = nil }
                return self.key == key ? model : nil
            }
        }
    }

    func takeRestartModel() -> RestartModel? {
        guard let restartKey, inferenceLock.try() else { return nil }
        defer { inferenceLock.unlock() }
        guard modelHealthy, let model else { return nil }
        self.model = nil
        return RestartModel(model, key: restartKey)
    }

    convenience init(device: MTLDevice, content: ContentType? = nil, computeUnits: MLComputeUnits = .cpuAndNeuralEngine,
                     restartingWith previous: RestartModel? = nil) throws {
        guard let url = Self.locateModel(content: content) else { throw FGError("MidNet model not found (Models/MidNet.mlpackage)") }
        try self.init(device: device, modelURL: url, computeUnits: computeUnits, restartingWith: previous)
    }

    init(device: MTLDevice, modelURL url: URL, computeUnits: MLComputeUnits, restartingWith previous: RestartModel? = nil) throws {
        modelURL = url
        let config = MLModelConfiguration()
        switch ProcessInfo.processInfo.environment["MIDFRAME_UNITS"] {
        case "gpu": config.computeUnits = .cpuAndGPU
        case "all": config.computeUnits = .all
        case "cpu": config.computeUnits = .cpuOnly
        default: config.computeUnits = computeUnits
        }
        restartKey = RestartKey(url, units: config.computeUnits)
        let model = try previous?.take(matching: restartKey) ?? MLModel(contentsOf: Self.compiled(url), configuration: config)
        self.model = model
        guard let img = model.modelDescription.inputDescriptionsByName["img0"]?.imageConstraint else {
            throw FGError("model has no image input img0")
        }
        guard let feature = model.modelDescription.outputDescriptionsByName["flow_mask"],
              let constraint = feature.multiArrayConstraint, constraint.shape.count == 4,
              [5, 6].contains(constraint.shape[1].intValue) else {
            throw FGError("model must have a five- or six-channel flow_mask output")
        }
        outputChannels = constraint.shape[1].intValue
        inputWidth = img.pixelsWide
        inputHeight = img.pixelsHigh
        self.device = device
        guard let q = device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        queue = q
        let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func makeShrinkPipeline(taps: UInt16, hdr: Bool) throws -> MTLComputePipelineState {
            let constants = MTLFunctionConstantValues()
            var taps = taps, hdr = hdr
            constants.setConstantValue(&taps, type: .ushort, index: 0)
            constants.setConstantValue(&hdr, type: .bool, index: 1)
            let kernel = try lib.makeFunction(name: "fg_shrink", constantValues: constants)
            return try device.makeComputePipelineState(function: kernel)
        }
        shrinkPipelines = try (makeShrinkPipeline(taps: 4, hdr: false), makeShrinkPipeline(taps: 4, hdr: true))
        fastShrinkPipelines = try (makeShrinkPipeline(taps: 2, hdr: false), makeShrinkPipeline(taps: 2, hdr: true))

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw FGError("failed to create CVMetalTextureCache")
        }
        textureCache = cache
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: inputWidth,
            kCVPixelBufferHeightKey: inputHeight,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            throw FGError("failed to create pixel buffer pool")
        }
        bufferPool = pool
        hasTimeInput = model.modelDescription.inputDescriptionsByName["t"] != nil
        if hasTimeInput {
            let t = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float32)
            t[0] = 0.5
            tInput = t
        } else {
            tInput = nil
        }
        let w = img.pixelsWide / 4, h = img.pixelsHigh / 4
        let pixels = w * h
        let shape: [NSNumber] = [1, NSNumber(value: outputChannels), NSNumber(value: h), NSNumber(value: w)]
        outputShape = shape
        if constraint.dataType == .float16,
           let backing = try? MLMultiArray(shape: shape, dataType: .float16),
           feature.isAllowedValue(MLFeatureValue(multiArray: backing)) {
            let options = MLPredictionOptions()
            options.outputBackings = ["flow_mask": backing]
            predictionOptions = options
            outputBacking = (backing, backing.strides)
        } else {
            outputBacking = nil
        }
        flowStaging = .allocate(capacity: pixels)
        maskConfStaging = outputChannels == 6 ? .allocate(capacity: pixels) : nil
    }

    deinit {
        flowStaging.deallocate()
        maskStaging?.deallocate()
        maskConfStaging?.deallocate()
    }

    /// Uses the 2x2 bilinear shrink up to 2x downscale; larger ratios (e.g. Retina -> 960x544)
    /// use the 4x4 box filter to match training area-filter anti-aliasing.
    static func shouldUseFastShrink(srcWidth: Int, srcHeight: Int, inputWidth: Int, inputHeight: Int) -> Bool {
        srcWidth <= inputWidth * 2 && srcHeight <= inputHeight * 2
    }

    static func makeFeatureDictionary(img0: MLFeatureValue, img1: MLFeatureValue,
                                      tInput: MLMultiArray?) -> [String: MLFeatureValue] {
        var features: [String: MLFeatureValue] = [
            "img0": img0,
            "img1": img1,
        ]
        if let tInput {
            features["t"] = MLFeatureValue(multiArray: tInput)
        }
        return features
    }

    /// Encodes the model input downscale. Keep the returned retention object until GPU completion.
    func encodeShrink(from src: MTLTexture, on encoder: MTLComputeCommandEncoder)
        -> (buffer: CVPixelBuffer, retention: AnyObject)? {
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, bufferPool, &pb) == kCVReturnSuccess, let pb else { return nil }
        var cvTex: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, .bgra8Unorm,
                                                        inputWidth, inputHeight, 0, &cvTex) == kCVReturnSuccess,
              let cvTex, let dst = CVMetalTextureGetTexture(cvTex) else { return nil }
        let useFastShrink = Self.shouldUseFastShrink(srcWidth: src.width, srcHeight: src.height,
                                                     inputWidth: inputWidth, inputHeight: inputHeight)
        let pipelines = useFastShrink ? fastShrinkPipelines : shrinkPipelines
        let shrinkPipe = src.pixelFormat == .rgba16Float ? pipelines.hdr : pipelines.sdr
        encoder.setComputePipelineState(shrinkPipe)
        encoder.setTexture(src, index: 0)
        encoder.setTexture(dst, index: 1)
        let w = shrinkPipe.threadExecutionWidth
        encoder.dispatchThreads(MTLSize(width: inputWidth, height: inputHeight, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: max(1, min(8, shrinkPipe.maxTotalThreadsPerThreadgroup / w)), depth: 1))
        return (pb, cvTex)
    }

    /// Downscales a frame to the model's input and waits for the GPU.
    func shrink(_ frame: MTLTexture) -> CVPixelBuffer? {
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
        let shrink = encodeShrink(from: frame, on: enc)
        enc.endEncoding()
        guard let shrink else { return nil }
        cmd.commit()
        withExtendedLifetime(shrink.retention) { cmd.waitUntilCompleted() }
        return cmd.status == .completed ? shrink.buffer : nil
    }

    /// Keeps the model warm when inference is idle, using one reusable blank input.
    func warmUp() -> Bool {
        guard inferenceLock.try() else { return false }
        defer { inferenceLock.unlock() }
        guard let model else { return false }
        if warmUpInput == nil {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, bufferPool, &buffer) == kCVReturnSuccess,
                  let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, 0, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
                CVPixelBufferUnlockBaseAddress(buffer, [])
            } else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                return false
            }
            let blank = MLFeatureValue(pixelBuffer: buffer)
            warmUpInput = try? MLDictionaryFeatureProvider(
                dictionary: Self.makeFeatureDictionary(img0: blank, img1: blank, tInput: tInput)
            )
        }
        guard let warmUpInput else { return false }
        let succeeded = (try? model.prediction(from: warmUpInput)) != nil
        if !succeeded { modelHealthy = false }
        return succeeded
    }

    static func validateOutputLayout(strides: [Int], channels: Int, height: Int, width: Int,
                                     elementSize: Int, byteCount: Int) -> Bool {
        guard strides.count == 4, channels >= 5, height > 0, width > 0, elementSize > 0 else { return false }
        let cs = strides[1], ys = strides[2], xs = strides[3]
        guard cs >= 0, ys >= 0, xs >= 0 else { return false }
        let (cSpan, cOverflow) = (channels - 1).multipliedReportingOverflow(by: cs)
        let (ySpan, yOverflow) = (height - 1).multipliedReportingOverflow(by: ys)
        let (xSpan, xOverflow) = (width - 1).multipliedReportingOverflow(by: xs)
        guard !cOverflow, !yOverflow, !xOverflow else { return false }
        let (cy, cyOverflow) = cSpan.addingReportingOverflow(ySpan)
        let (maxIndex, mOverflow) = cy.addingReportingOverflow(xSpan)
        guard !cyOverflow, !mOverflow else { return false }
        let (elementCount, eOverflow) = maxIndex.addingReportingOverflow(1)
        guard !eOverflow else { return false }
        let (requiredBytes, bOverflow) = elementCount.multipliedReportingOverflow(by: elementSize)
        guard !bOverflow else { return false }
        return requiredBytes <= byteCount
    }

    /// Runs the model on two shrunk frames (prev, next). Returns the flow (rgba16Float) and blend
    /// mask (r16Float, or rg16Float with confidence in G) textures at 1/4 input resolution.
    /// Give them back with `recycle`.
    func infer(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> (flow: MTLTexture, mask: MTLTexture) {
        frameInferenceLock.lock()
        defer { frameInferenceLock.unlock() }
        guard inferenceLock.try() else { throw FGError("neural model warm-up in progress") }
        defer { inferenceLock.unlock() }
        guard let model else { throw FGError("neural model transferred to a new session") }
        var succeeded = false
        defer { if !succeeded { modelHealthy = false } }
        let input = try MLDictionaryFeatureProvider(
            dictionary: Self.makeFeatureDictionary(img0: MLFeatureValue(pixelBuffer: a),
                                                   img1: MLFeatureValue(pixelBuffer: b),
                                                   tInput: tInput)
        )
        let out: MLFeatureProvider
        if let predictionOptions {
            do {
                out = try model.prediction(from: input, options: predictionOptions)
            } catch {
                self.predictionOptions = nil
                out = try model.prediction(from: input)
            }
        } else {
            out = try model.prediction(from: input)
        }
        guard let arr = out.featureValue(for: "flow_mask")?.multiArrayValue else { throw FGError("model gave no output") }
        let (w, h) = (outputWidth, outputHeight)
        let dataType = arr.dataType
        guard dataType == .float16 || dataType == .float32 else { throw FGError("unexpected model output type") }
        let strides: [NSNumber]
        if let outputBacking, arr === outputBacking.array {
            strides = outputBacking.strides
        } else {
            guard arr.shape == outputShape else { throw FGError("unexpected model output shape \(arr.shape)") }
            strides = arr.strides
        }
        guard strides.count == 4 else { throw FGError("unexpected model output strides \(strides)") }
        let cs = strides[1].intValue, ys = strides[2].intValue, xs = strides[3].intValue
        let elementSize = dataType == .float32 ? MemoryLayout<Float>.stride : MemoryLayout<Float16>.stride
        guard let tex = makeOutputs() else {
            throw FGError("failed to allocate neural output textures")
        }
        let region = MTLRegionMake2D(0, 0, w, h)
        let flow = flowStaging

        func packStrided<T, MaskPixel>(_ p: UnsafePointer<T>, mask: UnsafeMutablePointer<MaskPixel>,
                                       convert: (T) -> Float16, maskPixel: (Int) -> MaskPixel) {
            let c1 = p + cs, c2 = c1 + cs, c3 = c2 + cs
            for y in 0..<h {
                let row = y * ys, dst = y * w
                for x in 0..<w {
                    let i = row + x * xs
                    flow[dst + x] = SIMD4(convert(p[i]), convert(c1[i]), convert(c2[i]), convert(c3[i]))
                    mask[dst + x] = maskPixel(i)
                }
            }
        }

        func uploadStrided<T>(_ p: UnsafePointer<T>, convert: (T) -> Float16) {
            let c4 = p + 4 * cs
            if let maskConf = maskConfStaging {
                let c5 = c4 + cs
                packStrided(p, mask: maskConf, convert: convert) { i in
                    SIMD2(convert(c4[i]), convert(c5[i]))
                }
                tex.mask.replace(region: region, mipmapLevel: 0, withBytes: maskConf, bytesPerRow: w * 4)
                return
            }
            let mask: UnsafeMutablePointer<Float16>
            if let maskStaging {
                mask = maskStaging
            } else {
                mask = .allocate(capacity: w * h)
                maskStaging = mask
            }
            packStrided(p, mask: mask, convert: convert) { convert(c4[$0]) }
            tex.mask.replace(region: region, mipmapLevel: 0, withBytes: mask, bytesPerRow: w * 2)
        }

        do {
            try arr.withUnsafeBytes { bytes in
                guard Self.validateOutputLayout(strides: strides.map(\.intValue), channels: outputChannels,
                                                height: h, width: w, elementSize: elementSize,
                                                byteCount: bytes.count) else {
                    throw FGError("model output buffer is smaller than expected")
                }
                if dataType == .float32 {
                    guard let p = bytes.bindMemory(to: Float.self).baseAddress else {
                        throw FGError("model output buffer has no base address")
                    }
                    uploadStrided(p, convert: Float16.init)
                } else {
                    guard let p = bytes.bindMemory(to: Float16.self).baseAddress else {
                        throw FGError("model output buffer has no base address")
                    }
                    if xs == 1, ys == w {
                        let c1 = p + cs, c2 = c1 + cs, c3 = c2 + cs
                        let pixels = w * h
                        let vectorEnd = pixels - pixels % 4
                        for i in stride(from: 0, to: vectorEnd, by: 4) {
                            let x0 = UnsafeRawPointer(p + i).loadUnaligned(as: SIMD4<Float16>.self)
                            let y0 = UnsafeRawPointer(c1 + i).loadUnaligned(as: SIMD4<Float16>.self)
                            let x1 = UnsafeRawPointer(c2 + i).loadUnaligned(as: SIMD4<Float16>.self)
                            let y1 = UnsafeRawPointer(c3 + i).loadUnaligned(as: SIMD4<Float16>.self)
                            flow[i] = SIMD4(x0[0], y0[0], x1[0], y1[0])
                            flow[i + 1] = SIMD4(x0[1], y0[1], x1[1], y1[1])
                            flow[i + 2] = SIMD4(x0[2], y0[2], x1[2], y1[2])
                            flow[i + 3] = SIMD4(x0[3], y0[3], x1[3], y1[3])
                        }
                        for i in vectorEnd..<pixels {
                            flow[i] = SIMD4(p[i], c1[i], c2[i], c3[i])
                        }
                        let c4 = c3 + cs
                        if let maskConf = maskConfStaging {
                            let c5 = c4 + cs
                            for i in stride(from: 0, to: vectorEnd, by: 4) {
                                let m = UnsafeRawPointer(c4 + i).loadUnaligned(as: SIMD4<Float16>.self)
                                let conf = UnsafeRawPointer(c5 + i).loadUnaligned(as: SIMD4<Float16>.self)
                                maskConf[i] = SIMD2(m[0], conf[0])
                                maskConf[i + 1] = SIMD2(m[1], conf[1])
                                maskConf[i + 2] = SIMD2(m[2], conf[2])
                                maskConf[i + 3] = SIMD2(m[3], conf[3])
                            }
                            for i in vectorEnd..<pixels {
                                maskConf[i] = SIMD2(c4[i], c5[i])
                            }
                            tex.mask.replace(region: region, mipmapLevel: 0, withBytes: maskConf, bytesPerRow: w * 4)
                        } else {
                            tex.mask.replace(region: region, mipmapLevel: 0, withBytes: c4, bytesPerRow: w * 2)
                        }
                    } else {
                        uploadStrided(p, convert: { $0 })
                    }
                }
            }
        } catch {
            recycle(tex)
            throw error
        }
        tex.flow.replace(region: region, mipmapLevel: 0, withBytes: flow, bytesPerRow: w * 8)
        succeeded = true
        return tex
    }

    private func makeOutputs() -> (flow: MTLTexture, mask: MTLTexture)? {
        lock.lock()
        if let t = freeOutputs.popLast() { lock.unlock(); return t }
        lock.unlock()
        func make(_ fmt: MTLPixelFormat) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: outputWidth,
                                                             height: outputHeight, mipmapped: false)
            d.usage = [.shaderRead]
            d.storageMode = .shared
            return device.makeTexture(descriptor: d)
        }
        guard let flow = make(.rgba16Float),
              let mask = make(hasConfidenceChannel ? .rg16Float : .r16Float) else {
            return nil
        }
        return (flow, mask)
    }

    func recycle(_ t: (flow: MTLTexture, mask: MTLTexture)) {
        lock.lock(); defer { lock.unlock() }
        if freeOutputs.count < 8 { freeOutputs.append(t) }
    }
}
