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
/// The renderer does the warp at full resolution (`fg_neural`), so output sharpness doesn't depend
/// on the model's input size.
final class NeuralFlow {
    /// The model's input size (from the model; 960x544 by default). Outputs are 1/4 of it.
    let inputWidth: Int
    let inputHeight: Int
    var outputWidth: Int { inputWidth / 4 }
    var outputHeight: Int { inputHeight / 4 }

    let modelURL: URL
    private let model: MLModel
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let shrinkPipe: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache
    private let bufferPool: CVPixelBufferPool
    private let tInput: MLMultiArray
    private let lock = NSLock()
    private var freeOutputs: [(flow: MTLTexture, mask: MTLTexture)] = []

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler lin(coord::normalized, filter::linear, address::clamp_to_edge);

    // Area-style downscale: 4x4 bilinear taps spread over each output pixel's footprint.
    kernel void fg_shrink(texture2d<float> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 dsz = float2(dst.get_width(), dst.get_height());
        float2 cell = 1.0 / dsz;
        float3 acc = 0.0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++)
                acc += src.sample(lin, (float2(gid) + (float2(x, y) + 0.5) / 4.0) * cell).rgb;
        dst.write(float4(acc / 16.0, 1.0), gid);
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
        let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Midframe")
        let stamp = ((try? fm.attributesOfItem(atPath: url.appendingPathComponent("Data").path)[.modificationDate]) as? Date)?
            .timeIntervalSince1970 ?? 0
        let dest = cacheDir.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(Int(stamp)).mlmodelc")
        if fm.fileExists(atPath: dest.path) { return dest }
        let tmp = try MLModel.compileModel(at: url)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: tmp, to: dest)
        return dest
    }

    init(device: MTLDevice, content: ContentType? = nil, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        guard let url = Self.locateModel(content: content) else { throw FGError("MidNet model not found (Models/MidNet.mlpackage)") }
        modelURL = url
        let config = MLModelConfiguration()
        switch ProcessInfo.processInfo.environment["MIDFRAME_UNITS"] {
        case "gpu": config.computeUnits = .cpuAndGPU
        case "all": config.computeUnits = .all
        case "cpu": config.computeUnits = .cpuOnly
        default: config.computeUnits = computeUnits
        }
        model = try MLModel(contentsOf: try Self.compiled(url), configuration: config)
        guard let img = model.modelDescription.inputDescriptionsByName["img0"]?.imageConstraint else {
            throw FGError("model has no image input img0")
        }
        inputWidth = img.pixelsWide
        inputHeight = img.pixelsHigh
        self.device = device
        guard let q = device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        queue = q
        let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
        shrinkPipe = try device.makeComputePipelineState(function: lib.makeFunction(name: "fg_shrink")!)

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
        tInput = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float32)
        tInput[0] = 0.5
    }

    /// Downscales a frame to the model's input (blocks until the GPU is done, ~0.1 ms).
    func shrink(_ frame: MTLTexture) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, bufferPool, &pb) == kCVReturnSuccess, let pb else { return nil }
        var cvTex: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, .bgra8Unorm,
                                                        inputWidth, inputHeight, 0, &cvTex) == kCVReturnSuccess,
              let cvTex, let dst = CVMetalTextureGetTexture(cvTex),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(shrinkPipe)
        enc.setTexture(frame, index: 0)
        enc.setTexture(dst, index: 1)
        let w = shrinkPipe.threadExecutionWidth
        enc.dispatchThreads(MTLSize(width: inputWidth, height: inputHeight, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: w, height: max(1, min(8, shrinkPipe.maxTotalThreadsPerThreadgroup / w)), depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        _ = cvTex
        return pb
    }

    /// Runs the model on two shrunk frames (prev, next). Returns the flow (rgba16Float) and blend
    /// mask (r16Float) textures at 1/4 input resolution; give them back with `recycle`.
    func infer(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> (flow: MTLTexture, mask: MTLTexture) {
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "img0": MLFeatureValue(pixelBuffer: a),
            "img1": MLFeatureValue(pixelBuffer: b),
            "t": MLFeatureValue(multiArray: tInput),
        ])
        let out = try model.prediction(from: input)
        guard let arr = out.featureValue(for: "flow_mask")?.multiArrayValue else { throw FGError("model gave no output") }
        let (w, h) = (outputWidth, outputHeight)
        guard arr.shape.map(\.intValue) == [1, 5, h, w] else { throw FGError("unexpected model output shape \(arr.shape)") }
        let tex = makeOutputs()
        let cs = arr.strides[1].intValue, ys = arr.strides[2].intValue, xs = arr.strides[3].intValue
        var flow = [Float16](repeating: 0, count: w * h * 4)
        var mask = [Float16](repeating: 0, count: w * h)
        func fill<T>(_ p: UnsafeBufferPointer<T>, _ conv: (T) -> Float16) {
            for y in 0..<h {
                for x in 0..<w {
                    let o = y * ys + x * xs, i = y * w + x
                    flow[i * 4] = conv(p[o]); flow[i * 4 + 1] = conv(p[o + cs])
                    flow[i * 4 + 2] = conv(p[o + 2 * cs]); flow[i * 4 + 3] = conv(p[o + 3 * cs])
                    mask[i] = conv(p[o + 4 * cs])
                }
            }
        }
        switch arr.dataType {
        case .float16: arr.withUnsafeBytes { fill($0.bindMemory(to: Float16.self)) { $0 } }
        case .float32: arr.withUnsafeBytes { fill($0.bindMemory(to: Float.self)) { Float16($0) } }
        default: throw FGError("unexpected model output type")
        }
        let region = MTLRegionMake2D(0, 0, w, h)
        flow.withUnsafeBytes { tex.flow.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8) }
        mask.withUnsafeBytes { tex.mask.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 2) }
        return tex
    }

    private func makeOutputs() -> (flow: MTLTexture, mask: MTLTexture) {
        lock.lock()
        if let t = freeOutputs.popLast() { lock.unlock(); return t }
        lock.unlock()
        func make(_ fmt: MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: outputWidth,
                                                             height: outputHeight, mipmapped: false)
            d.usage = [.shaderRead]
            d.storageMode = .shared
            return device.makeTexture(descriptor: d)!
        }
        return (make(.rgba16Float), make(.r16Float))
    }

    func recycle(_ t: (flow: MTLTexture, mask: MTLTexture)) {
        lock.lock(); defer { lock.unlock() }
        if freeOutputs.count < 8 { freeOutputs.append(t) }
    }
}
