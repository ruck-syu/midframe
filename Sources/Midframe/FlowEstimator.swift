import CoreVideo
import Foundation
import Metal
import simd

enum YCbCrMatrix: Int32 {
    case bt709Full = 0
    case bt601Full = 1
}

enum ChromaLocation: Int32 {
    case center = 0
    case left = 1
}

enum FlowInput {
    case bgra(MTLTexture)
    case nv12(y: MTLTexture, cbcr: MTLTexture, matrix: YCbCrMatrix, chromaLocation: ChromaLocation = .center)
}

/// Recycles intermediate textures so per-frame work doesn't allocate.
final class TexturePool {
    private struct Shape: Hashable { let w: Int, h: Int, format: MTLPixelFormat }
    private struct Key: Hashable { let shape: Shape, usage: UInt, frameCopy: Bool }
    private let device: MTLDevice
    private let lock = NSLock()
    private var free: [Key: [MTLTexture]] = [:]
    private var frameKey: Key?
    private var pauseRevision: UInt64 = 0

    init(device: MTLDevice) { self.device = device }

    /// Called on each pause transition. A resume or a newer pause invalidates the delayed work.
    func updateCapturePause(_ paused: Bool) -> DispatchWorkItem? {
        lock.withLock {
            pauseRevision &+= 1
            guard paused else { return nil }
            return DispatchWorkItem { [weak self, pauseRevision] in
                self?.trimIfPaused(revision: pauseRevision)
            }
        }
    }

    private func trimIfPaused(revision: UInt64) {
        lock.lock()
        guard pauseRevision == revision else { lock.unlock(); return }
        let cached = (textures: free, buffers: freeBuffers)
        free = [:]
        freeBuffers = [:]
        // Retain the first pair for HDR. Reallocating the second half-float copy
        // delays the first motion estimate on resume at high resolutions.
        if let frameKey, let copies = cached.textures[frameKey], !copies.isEmpty {
            let keep = frameKey.shape.format == .rgba16Float ? 2 : 1
            free[frameKey] = Array(copies.suffix(keep))
        }
        lock.unlock()
        // Release the detached Metal resources outside the pool lock.
        withExtendedLifetime(cached) {}
    }

    func make(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat, renderTarget: Bool = false,
              frameCopy: Bool = false) -> MTLTexture? {
        // Frame copies can use lossless compression when shader writes are disabled.
        let usage: MTLTextureUsage = renderTarget ? [.shaderRead, .renderTarget]
            : frameCopy ? [.shaderRead] : [.shaderRead, .shaderWrite]
        return make(w, h, fmt, usage: usage, frameCopy: frameCopy)
    }

    func makePlaneCopyOptional(of plane: MTLTexture) -> MTLTexture? {
        make(plane.width, plane.height, plane.pixelFormat, usage: [.shaderRead])
    }

    func makePlaneCopy(of plane: MTLTexture) -> MTLTexture {
        guard let texture = makePlaneCopyOptional(of: plane) else {
            preconditionFailure("failed to allocate plane copy texture (\(plane.width)x\(plane.height))")
        }
        return texture
    }

    private func make(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat, usage: MTLTextureUsage,
                      frameCopy: Bool = false) -> MTLTexture? {
        guard w > 0, h > 0 else { return nil }
        let shape = Shape(w: w, h: h, format: fmt)
        let key = Key(shape: shape, usage: usage.rawValue, frameCopy: frameCopy)
        lock.lock()
        if frameCopy {
            if frameKey?.shape != shape { free.removeAll() }
            frameKey = key
        }
        if let t = free[key, default: []].popLast() { lock.unlock(); return t }
        lock.unlock()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    private var freeBuffers: [Int: [MTLBuffer]] = [:]

    func makeBuffer(length: Int) -> MTLBuffer? {
        guard length > 0 else { return nil }
        lock.lock()
        if let b = freeBuffers[length]?.popLast() { lock.unlock(); return b }
        lock.unlock()
        return device.makeBuffer(length: length, options: .storageModeShared)
    }

    func recycle(_ b: MTLBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard freeBuffers[b.length, default: []].count < 6 else { return }
        freeBuffers[b.length, default: []].append(b)
    }

    func recycle(_ t: MTLTexture) {
        recycle(t, frameCopy: false)
    }

    func recycle(_ t: MTLTexture, frameCopy: Bool) {
        let shape = Shape(w: t.width, h: t.height, format: t.pixelFormat)
        let key = Key(shape: shape, usage: t.usage.rawValue, frameCopy: frameCopy)
        let isPlaneCopy = t.usage == [.shaderRead] && (t.pixelFormat == .r8Unorm || t.pixelFormat == .rg8Unorm)
        let limit = frameCopy ? 4 : isPlaneCopy ? 3 : 8
        lock.lock(); defer { lock.unlock() }
        // A frame from before a resize can return textures after the purge.
        // Cache only sizes and formats requested since then.
        guard let count = free[key]?.count, count < limit else { return }
        free[key]?.append(t)
    }
}

/// Per-frame GPU data: luma pyramid and the motion field from the previous frame to this one.
final class FrameAux {
    fileprivate final class NV12Copy {
        let y: MTLTexture
        let cbcr: MTLTexture
        private let pool: TexturePool

        init(y: MTLTexture, cbcr: MTLTexture, pool: TexturePool) {
            self.y = y
            self.cbcr = cbcr
            self.pool = pool
        }

        deinit {
            pool.recycle(y)
            pool.recycle(cbcr)
        }
    }

    fileprivate final class AnalysisInputs {
        let pyramid: [MTLTexture]  // level i is 1/(8·2^i) of full resolution
        let tiles: MTLBuffer?     // half-res luma for phase correlation
        var nv12: NV12Copy?  // accessed under FrameAux.analysisLock
        private let pool: TexturePool

        init(pyramid: [MTLTexture], tiles: MTLBuffer?, nv12: NV12Copy?, pool: TexturePool) {
            self.pyramid = pyramid
            self.tiles = tiles
            self.nv12 = nv12
            self.pool = pool
        }

        deinit {
            pyramid.forEach(pool.recycle)
            if let tiles { pool.recycle(tiles) }
        }
    }

    private let analysisLock = NSLock()
    private var analysis: AnalysisInputs?
    private var flowFields: (a: MTLTexture, b: MTLTexture)?
    private var flowFailed = false
    /// Motion prev→this in level-0 px (rgba16Float, xy = motion, z = match cost), on two grids:
    /// `.a` is defined at prev's pixels (forward), `.b` at this frame's pixels (backward).
    var flowFromPrev: (a: MTLTexture, b: MTLTexture)? {
        analysisLock.withLock { flowFailed ? nil : flowFields }
    }
    let tileCount: Int
    /// Identifies the tile contents across calls, including when the pool reuses the buffer.
    let tileSetID: UInt64
    /// Dominant motions prev→this (full-res px) from phase correlation; may be empty.
    let globalMotion: [SIMD2<Float>]
    /// Private (GPU-tiled) copy of the frame. IOSurface textures are linear in memory, which makes
    /// the warp's many shifted 2D reads several times slower; it samples this copy instead.
    let copy: MTLTexture?
    let nv12Color: (matrix: YCbCrMatrix, location: ChromaLocation)?
    /// prev→this looks like a scene cut (most of the frame changed with no dominant motion):
    /// interpolating would only cross-fade two unrelated images, so the renderer doesn't.
    var isCut = false
    /// 8×8-block mask of where prev→this changed, grown by how far content can travel by mid-time
    /// (r8Unorm, 1 = may be affected by motion); nil = unknown.
    let changeMask: MTLTexture?
    /// Pooled r8Unorm mask of HUD regions at flow-grid resolution.
    var hudMask: MTLTexture?
    var qualityGated = false
    /// This frame shrunk to the neural model's input size (kept for the next frame's inference).
    private var analysisSmall: CVPixelBuffer?
    var small: CVPixelBuffer? {
        get {
            analysisLock.lock(); defer { analysisLock.unlock() }
            return analysisSmall
        }
        set {
            analysisLock.lock(); defer { analysisLock.unlock() }
            if analysis != nil { analysisSmall = newValue }
        }
    }
    /// Neural motion prev→this for the midpoint (see NeuralFlow); nil = use the classic fields.
    var neural: (flow: MTLTexture, mask: MTLTexture)?
    var neuralOwner: NeuralFlow?
    private let pool: TexturePool

    init(pyramid: [MTLTexture], flowFromPrev: (a: MTLTexture, b: MTLTexture)?,
         tiles: MTLBuffer?, tileCount: Int, tileSetID: UInt64,
         globalMotion: [SIMD2<Float>], changeMask: MTLTexture? = nil, copy: MTLTexture? = nil,
         nv12: (y: MTLTexture, cbcr: MTLTexture, matrix: YCbCrMatrix, location: ChromaLocation)? = nil,
         pool: TexturePool) {
        self.changeMask = changeMask
        self.copy = copy
        nv12Color = nv12.map { ($0.matrix, $0.location) }
        let planes = nv12.map { NV12Copy(y: $0.y, cbcr: $0.cbcr, pool: pool) }
        analysis = AnalysisInputs(pyramid: pyramid, tiles: tiles, nv12: planes, pool: pool)
        flowFields = flowFromPrev
        self.tileCount = tileCount
        self.tileSetID = tileSetID
        self.globalMotion = globalMotion
        self.pool = pool
    }

    /// Holding a reference keeps the pyramid and tiles out of the pool during GPU and CPU reads.
    fileprivate func retainAnalysisInputs() -> AnalysisInputs? {
        analysisLock.lock(); defer { analysisLock.unlock() }
        return analysis
    }

    /// Keep the token alive through the GPU read so the pyramid stays out of the pool.
    func retainLumaLevel0() -> (texture: MTLTexture, token: AnyObject)? {
        analysisLock.withLock {
            guard let analysis, let texture = analysis.pyramid.first else { return nil }
            return (texture, analysis)
        }
    }

    /// Keep the token alive through the GPU read so the pool cannot hand out either plane.
    func retainNV12() -> (y: MTLTexture, cbcr: MTLTexture, token: AnyObject)? {
        analysisLock.withLock {
            guard let nv12 = analysis?.nv12 else { return nil }
            return (nv12.y, nv12.cbcr, nv12)
        }
    }

    fileprivate func markFlowFailed() {
        analysisLock.withLock { flowFailed = true }
    }

    /// Called after the lightweight GPU work completes and before publishing the frame.
    fileprivate func replaceFlow(with fields: (a: MTLTexture, b: MTLTexture)) {
        let previous = analysisLock.withLock {
            let previous = flowFields
            flowFields = fields
            flowFailed = false
            return previous
        }
        if let previous { pool.recycle(previous.a); pool.recycle(previous.b) }
    }

    /// Call once the next frame has consumed these inputs and retained any neural input it needs.
    func releaseAnalysisInputs() {
        analysisLock.lock(); defer { analysisLock.unlock() }
        analysis?.nv12 = nil   // Classic flow retains the pyramid and tiles, so detach the planes here.
        analysis = nil
        analysisSmall = nil
    }

    deinit {
        releaseAnalysisInputs()
        if let f = flowFields { pool.recycle(f.a); pool.recycle(f.b) }
        if let changeMask { pool.recycle(changeMask) }
        if let hudMask { pool.recycle(hudMask) }
        if let copy { pool.recycle(copy, frameCopy: true) }
        if let neural, let neuralOwner { neuralOwner.recycle(neural) }
    }
}

/// Coarse-to-fine block-matching optical flow on the GPU.
///
/// For each pixel p it finds v minimising |A(p − α·v) − B(p + (1−α)·v)| over a patch, plus
/// penalties favouring zero motion (keeps static UI rock-solid) and agreement with the coarser
/// level. Two fields are computed per frame pair: α = 0 (defined on A's grid) and α = 1 (on B's
/// grid). The warp uses their forward/backward consistency to reason about occlusion.
/// Dominant motions from phase correlation (GlobalMotion) are offered as extra, penalty-free
/// candidates at every level, which resolves periodic content such as scrolling text.
final class FlowEstimator {
    static let levels = 4
    static let baseDownscale = 8

    let pool: TexturePool
    private let device: MTLDevice
    let queue: MTLCommandQueue
    private let down8: MTLComputePipelineState
    private let down8HDR: MTLComputePipelineState
    private let down8Y: MTLComputePipelineState
    private let down2: MTLComputePipelineState
    private let search: MTLComputePipelineState
    private let median: MTLComputePipelineState
    private let tilesPipe: MTLComputePipelineState
    private let tilesHDRPipe: MTLComputePipelineState
    private let tilesYPipe: MTLComputePipelineState
    private let nv12ToBGRA: MTLRenderPipelineState
    private let dilatePipe: MTLComputePipelineState
    private let maskDown2: MTLComputePipelineState
    private let zeroFlow: MTLTexture
    private let global = GlobalMotion()
    private static let tileSetLock = NSLock()
    private static var lastTileSetID: UInt64 = 0

    private static func nextTileSetID() -> UInt64 {
        tileSetLock.lock(); defer { tileSetLock.unlock() }
        lastTileSetID += 1
        return lastTileSetID
    }

    struct SearchParams {
        var radius: Int32
        var lambdaZero: Float
        var lambdaSmooth: Float
        var hasCoarse: Int32
        var subpixel: Int32
        var alpha: Float
        var globalCount: Int32
        var levelScale: Float      // full-res px per pixel at this level
        var hasMask: Int32
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant half3 kLuma = half3(0.299h, 0.587h, 0.114h);
    constexpr sampler pxs(coord::pixel, filter::linear, address::clamp_to_edge);

    vertex float4 fg_nv12_triangle(uint id [[vertex_id]]) {
        return float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
    }

    fragment float4 fg_nv12_to_bgra(float4 pos [[position]],
                                    texture2d<float, access::read> luma [[texture(0)]],
                                    texture2d<float> chroma [[texture(1)]],
                                    constant int2& color [[buffer(0)]]) {
        constexpr sampler linear(coord::normalized, filter::linear, address::clamp_to_edge);
        // A left chroma sample is centered on the first luma column of its 2x2 cell.
        float2 p = pos.xy * 0.5 + float2(color.y == 1 ? 0.25 : 0.0, 0.0);
        float2 uv = p / float2(chroma.get_width(), chroma.get_height());
        float y = luma.read(uint2(pos.xy)).r;
        float2 cbcr = chroma.sample(linear, uv).rg - (128.0 / 255.0);
        float3 rgb = color.x == 1
            ? float3(y + 1.402 * cbcr.y, y - 0.344136 * cbcr.x - 0.714136 * cbcr.y, y + 1.772 * cbcr.x)
            : float3(y + 1.5748 * cbcr.y, y - 0.18732427 * cbcr.x - 0.46812427 * cbcr.y, y + 1.8556 * cbcr.x);
        return float4(saturate(rgb), 1.0);
    }

    // Full-res BGRA -> 1/8 luma, exact 8x8 box average via 16 bilinear taps.
    // Let the r16Float texture round the full-precision result. An explicit half conversion
    // changes rounding on the GPU and can reorder nearly tied flow candidates.
    kernel void fg_luma_down8(texture2d<float> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 base = float2(gid) * 8.0;
        float acc = 0.0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++)
                acc += dot(src.sample(pxs, base + float2(x * 2 + 1, y * 2 + 1)).rgb, float3(0.299, 0.587, 0.114));
        dst.write(float4(acc / 16.0), gid);
    }

    inline float hdr_luma(float3 rgb) {
        float3 c = max(rgb, float3(0.0));
        float y = dot(c, float3(0.2126, 0.7152, 0.0722));
        return sqrt(y / (1.0 + y));
    }

    kernel void fg_luma_down8_hdr(texture2d<float> src [[texture(0)]],
                                  texture2d<float, access::write> dst [[texture(1)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 base = float2(gid) * 8.0;
        float acc = 0.0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++)
                acc += hdr_luma(src.sample(pxs, base + float2(x * 2 + 1, y * 2 + 1)).rgb);
        dst.write(float4(acc / 16.0), gid);
    }

    kernel void fg_luma_down8_y(texture2d<float> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 base = float2(gid) * 8.0;
        float acc = 0.0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++)
                acc += src.sample(pxs, base + float2(x * 2 + 1, y * 2 + 1)).r;
        dst.write(float4(acc / 16.0), gid);
    }

    kernel void fg_luma_down2(texture2d<half> src [[texture(0)]],
                              texture2d<half, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        dst.write(src.sample(pxs, float2(gid) * 2.0 + 1.0), gid);
    }

    // Half-res luma tiles for phase correlation: tile k occupies rows [k·N, (k+1)·N) of `out`.
    kernel void fg_tiles(texture2d<half> src [[texture(0)]],
                         device float* out [[buffer(0)]],
                         constant int2* origins [[buffer(1)]],
                         constant int& n [[buffer(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int k = int(gid.y) / n;
        int2 o = origins[k];
        float2 p = (float2(o) + float2(gid.x, gid.y - k * n)) * 2.0 + 1.0;   // centre of a 2x2 block
        out[gid.y * n + gid.x] = float(dot(src.sample(pxs, p).rgb, kLuma));
    }

    kernel void fg_tiles_hdr(texture2d<float> src [[texture(0)]],
                             device float* out [[buffer(0)]],
                             constant int2* origins [[buffer(1)]],
                             constant int& n [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]]) {
        int k = int(gid.y) / n;
        int2 o = origins[k];
        float2 p = (float2(o) + float2(gid.x, gid.y - k * n)) * 2.0 + 1.0;
        out[gid.y * n + gid.x] = hdr_luma(src.sample(pxs, p).rgb);
    }

    kernel void fg_tiles_y(texture2d<float> src [[texture(0)]],
                           device float* out [[buffer(0)]],
                           constant int2* origins [[buffer(1)]],
                           constant int& n [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int k = int(gid.y) / n;
        int2 o = origins[k];
        float2 p = (float2(o) + float2(gid.x, gid.y - k * n)) * 2.0 + 1.0;
        out[gid.y * n + gid.x] = src.sample(pxs, p).r;
    }

    // Separable max filter on the change mask (dilation by `r` blocks along one axis).
    kernel void fg_dilate(texture2d<half> src [[texture(0)]],
                          texture2d<half, access::write> dst [[texture(1)]],
                          constant int& r [[buffer(0)]],
                          constant int& vertical [[buffer(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int w = dst.get_width(), h = dst.get_height();
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float2 axis = vertical != 0 ? float2(0, 1) : float2(1, 0);
        // Test the first texel alone for a fast exit on dense masks. The remaining
        // 2r texels form r pairs. Sampling each midpoint with pxs averages just
        // that pair, so a positive result is exactly OR for the binary mask.
        float2 p = float2(gid) + 0.5f - float(r) * axis;
        half m = src.sample(pxs, p).r;
        float2 firstPair = p + 1.5f * axis;
        // Batch independent samples to amortize the early-exit check on sparse masks.
        int i = 0;
        for (; i + 4 <= r && m == 0.0h; i += 4) {
            #pragma unroll
            for (int k = 0; k < 4; k++)
                m = max(m, src.sample(pxs, firstPair + float(2 * (i + k)) * axis).r);
        }
        for (; i < r && m == 0.0h; i++)
            m = src.sample(pxs, firstPair + float(2 * i) * axis).r;
        dst.write(half4(m > 0.0h ? 1.0h : 0.0h), gid);
    }

    kernel void fg_mask_down2(texture2d<half, access::read> src [[texture(0)]],
                              texture2d<half, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        uint2 p = gid * 2;
        uint2 q = min(p + 1, uint2(src.get_width() - 1, src.get_height() - 1));
        half m = max(max(src.read(p).r, src.read(uint2(q.x, p.y)).r),
                     max(src.read(uint2(p.x, q.y)).r, src.read(q).r));
        dst.write(half4(m), gid);
    }

    struct SearchParams { int radius; float lambdaZero; float lambdaSmooth; int hasCoarse; int subpixel; float alpha;
                          int globalCount; float levelScale; int hasMask; };

    // Patch difference over a 3x3 grid of bilinear taps at ±1.5 px (each tap averages 2x2), i.e. a
    // ~4x4 footprint for 9 taps instead of 25.
    // Return the running sum so pruned and complete patches use the same cost arithmetic.
    inline float sad9Sum(texture2d<half> moving, thread const half* ref, float2 p,
                         float2 v, float weight, float maxAccum) {
        float acc = 0.0;
        int k = 0;
        #pragma unroll
        for (int y = -1; y <= 1; y++) {
            #pragma unroll
            for (int x = -1; x <= 1; x++) {
                float2 o = float2(x, y) * 1.5;
                // Match Metal's original fused tap address for fractional vectors.
                float2 q = fma(v, float2(weight), p + o);
                acc += float(abs(ref[k++] - moving.sample(pxs, q).r));
            }
            if (y < 1 && acc > maxAccum) break;
        }
        return acc;
    }

    inline float penalizedCost9(texture2d<half> moving, thread const half* ref, float2 p,
                                float2 v, float2 pred, float weight,
                                constant SearchParams& P, float threshold) {
        float zero = P.lambdaZero * length(v);
        float smooth = P.lambdaSmooth * length(v - pred);
        float penalty = zero + smooth;
        if (penalty >= threshold) return INFINITY;
        // Round the cutoff outward to keep pruning away from the comparison boundary.
        float acc = sad9Sum(moving, ref, p, v, weight, (threshold - penalty) * 9.0 * (1.0 + 1e-6) + 1e-5);
        return (acc * (1.0 / 9.0) + zero) + smooth;
    }

    kernel void fg_flow_search(texture2d<half> la [[texture(0)]],
                               texture2d<half> lb [[texture(1)]],
                               texture2d<float> coarse [[texture(2)]],
                               texture2d<float, access::write> outFlow [[texture(3)]],
                               texture2d<half, access::read> mask [[texture(4)]],
                               constant SearchParams& P [[buffer(0)]],
                               constant float2* globals [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outFlow.get_width() || gid.y >= outFlow.get_height()) return;
        if (P.hasMask != 0 && mask.read(gid).r == 0.0h) {
            outFlow.write(float4(0.0, 0.0, 0.0, 1.0), gid);
            return;
        }
        float2 p = float2(gid) + 0.5;
        // encodeFlow dispatches only alpha 0 (previous grid) and 1 (current grid).
        bool forward = P.alpha == 0.0;
        float weight = forward ? 1.0 - P.alpha : -P.alpha;
        texture2d<half> reference = forward ? la : lb;
        texture2d<half> moving = forward ? lb : la;
        half ref[9];
        int k = 0;
        #pragma unroll
        for (int y = -1; y <= 1; y++) {
            #pragma unroll
            for (int x = -1; x <= 1; x++) {
                float2 o = float2(x, y) * 1.5;
                ref[k++] = reference.sample(pxs, p + o).r;
            }
        }

        float2 pred = 0.0;
        if (P.hasCoarse != 0) pred = coarse.sample(pxs, p * 0.5).xy * 2.0;

        #define COST(v, threshold) penalizedCost9(moving, ref, p, (v), pred, weight, P, (threshold))

        float2 best = 0.0;
        float bestCost = COST(float2(0.0), INFINITY);

        // Dominant motions are measured precisely over large areas; offer them without penalties.
        bool bestIsGlobal = false;
        for (int i = 0; i < P.globalCount; i++) {
            float2 g = globals[i] / P.levelScale;
            if (length(globals[i]) < 0.5) continue;   // zero motion is already a regular candidate
            float cc = sad9Sum(moving, ref, p, g, weight, bestCost * 9.0 * (1.0 + 1e-6) + 1e-5) * (1.0 / 9.0);
            if (cc <= bestCost) { bestCost = cc; best = g; bestIsGlobal = true; }
        }

        // Globals win ties, and the nonnegative coarse costs cannot beat zero.
        if (P.hasCoarse != 0 && bestCost > 0.0) {
            // Reuse the center sample. Exact duplicates have the same penalized cost,
            // so only the first occurrence can win the strict comparison.
            if (any(pred != 0.0)) {
                float cc = COST(pred, bestCost);
                if (cc < bestCost) { bestCost = cc; best = pred; bestIsGlobal = false; }
            }
            const float2 offs[4] = { float2(-1.5, 0), float2(1.5, 0), float2(0, -1.5), float2(0, 1.5) };
            float2 seen[4];
            #pragma unroll
            for (int i = 0; i < 4; i++) {
                float2 c = coarse.sample(pxs, p * 0.5 + offs[i]).xy * 2.0;
                bool duplicate = all(c == 0.0) || all(c == pred);
                #pragma unroll
                for (int j = 0; j < i; j++) duplicate |= all(c == seen[j]);
                seen[i] = c;
                if (duplicate) continue;
                float cc = COST(c, bestCost);
                if (cc < bestCost) { bestCost = cc; best = c; bestIsGlobal = false; }
            }
        }

        // A local vector must beat a global one clearly, or the coarse grid's aliasing wins.
        // Skip the grid when even zero cost cannot win.
        const float globalLead = 0.004;
        if (bestCost > (bestIsGlobal ? globalLead : 0.0)) {
            float2 center = best;
            for (int dy = -P.radius; dy <= P.radius; dy++)
                for (int dx = -P.radius; dx <= P.radius; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 v = center + float2(dx, dy);
                    float threshold = bestCost - (bestIsGlobal ? globalLead : 0.0);
                    float cc = COST(v, threshold);
                    if (cc < threshold) {
                        bestCost = cc;
                        best = v;
                        bestIsGlobal = false;
                    }
                }
        }

        if (P.subpixel != 0 && !bestIsGlobal && bestCost > 0.0) {
            float2 center = best;
            for (int dy = -1; dy <= 1; dy++)
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 v = center + float2(dx, dy) * 0.5;
                    float cc = COST(v, bestCost);
                    if (cc < bestCost) { bestCost = cc; best = v; }
                }
        }
        #undef COST
        outFlow.write(float4(best, bestCost, 1.0), gid);
    }

    inline void compareExchange(thread uint& a, thread uint& b) {
        uint lo = min(a, b);
        b = max(a, b);
        a = lo;
    }

    inline half median9(thread const half* v) {
        uint keys[9];
        #pragma unroll
        for (uint i = 0; i < 9; i++) {
            uint bits = as_type<ushort>(v[i]);
            bool negative = bits >= 0x8000u;
            uint rank = select(bits + 0x8000u, 0x10000u - bits, negative);
            // Both zeros share a rank. Index and sign preserve the stable sort's exact half bits.
            keys[i] = (rank << 5) | (i << 1) | uint(negative);
        }

        // Median-of-nine network. Only slot 4 needs to end up in sorted position.
        compareExchange(keys[1], keys[2]);
        compareExchange(keys[4], keys[5]);
        compareExchange(keys[7], keys[8]);
        compareExchange(keys[0], keys[1]);
        compareExchange(keys[3], keys[4]);
        compareExchange(keys[6], keys[7]);
        compareExchange(keys[1], keys[2]);
        compareExchange(keys[4], keys[5]);
        compareExchange(keys[7], keys[8]);
        compareExchange(keys[0], keys[3]);
        compareExchange(keys[5], keys[8]);
        compareExchange(keys[4], keys[7]);
        compareExchange(keys[3], keys[6]);
        compareExchange(keys[1], keys[4]);
        compareExchange(keys[2], keys[5]);
        compareExchange(keys[4], keys[7]);
        compareExchange(keys[4], keys[2]);
        compareExchange(keys[6], keys[4]);
        compareExchange(keys[4], keys[2]);

        uint rank = keys[4] >> 5;
        uint bits = select(rank - 0x8000u, 0x10000u - rank, (keys[4] & 1u) != 0);
        return as_type<half>(ushort(bits));
    }

    kernel void fg_flow_median(texture2d<half, access::read> src [[texture(0)]],
                               texture2d<half, access::write> dst [[texture(1)]],
                               texture2d<half, access::read> mask [[texture(2)]],
                               constant SearchParams& P [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;
        if (P.hasMask != 0 && mask.read(gid).r == 0.0h) {
            dst.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
            return;
        }
        half xs[9], ys[9];
        half cost = 0.0h;
        int n = 0;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++) {
                uint2 q = uint2(clamp(int(gid.x) + dx, 0, int(w) - 1), clamp(int(gid.y) + dy, 0, int(h) - 1));
                half4 f = src.read(q);
                xs[n] = f.x; ys[n] = f.y;
                if (n == 4) cost = f.z;
                n++;
            }
        dst.write(half4(median9(xs), median9(ys), cost, 1.0h), gid);
    }
    """

    init(device: MTLDevice) throws {
        self.device = device
        pool = TexturePool(device: device)
        guard let q = device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        queue = q
        let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func pipe(_ name: String) throws -> MTLComputePipelineState {
            guard let f = lib.makeFunction(name: name) else { throw FGError("missing \(name)") }
            return try device.makeComputePipelineState(function: f)
        }
        down8 = try pipe("fg_luma_down8")
        down8HDR = try pipe("fg_luma_down8_hdr")
        down8Y = try pipe("fg_luma_down8_y")
        down2 = try pipe("fg_luma_down2")
        search = try pipe("fg_flow_search")
        median = try pipe("fg_flow_median")
        tilesPipe = try pipe("fg_tiles")
        tilesHDRPipe = try pipe("fg_tiles_hdr")
        tilesYPipe = try pipe("fg_tiles_y")
        dilatePipe = try pipe("fg_dilate")
        maskDown2 = try pipe("fg_mask_down2")

        let conversion = MTLRenderPipelineDescriptor()
        conversion.vertexFunction = lib.makeFunction(name: "fg_nv12_triangle")
        conversion.fragmentFunction = lib.makeFunction(name: "fg_nv12_to_bgra")
        conversion.colorAttachments[0].pixelFormat = .bgra8Unorm
        nv12ToBGRA = try device.makeRenderPipelineState(descriptor: conversion)

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        d.usage = [.shaderRead]
        guard let zeroTexture = device.makeTexture(descriptor: d) else {
            throw FGError("failed to allocate zero-flow texture")
        }
        zeroFlow = zeroTexture
        let zero = [UInt16](repeating: 0, count: 4)
        zero.withUnsafeBytes {
            guard let base = $0.baseAddress else { return }
            zeroFlow.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: 8)
        }
    }

    static func levelSizes(width: Int, height: Int) -> [(Int, Int)] {
        var sizes: [(Int, Int)] = []
        var w = max(1, (width + baseDownscale - 1) / baseDownscale)
        var h = max(1, (height + baseDownscale - 1) / baseDownscale)
        for _ in 0..<levels {
            sizes.append((w, h))
            w = max(1, (w + 1) / 2)
            h = max(1, (h + 1) / 2)
        }
        return sizes
    }

    /// Builds this frame's pyramid, correlation tiles and (if `prev` matches in size) the flow
    /// prev→frame. Blocks until done; returns the aux data and the GPU time in seconds.
    /// `subpixel` controls half-pixel refinement at the finest pyramid level.
    /// `skipGlobalMotion` skips correlation tile extraction and dominant motion estimation.
    func process(frame: MTLTexture, prev: FrameAux?, changeMask: MTLTexture? = nil,
                 content: ContentType = .games, subpixel: Bool = true, skipGlobalMotion: Bool = false) -> (FrameAux, Double) {
        process(frame: .bgra(frame), prev: prev, changeMask: changeMask, content: content,
                subpixel: subpixel, skipGlobalMotion: skipGlobalMotion)
    }

    func process(frame: FlowInput, prev: FrameAux?, changeMask: MTLTexture? = nil,
                 content: ContentType = .games, subpixel: Bool = true, skipGlobalMotion: Bool = false) -> (FrameAux, Double) {
        let (aux, gpu, flow) = prepare(frame: frame, prev: prev, changeMask: changeMask, neural: nil,
                                       content: content, subpixel: subpixel,
                                       skipGlobalMotion: skipGlobalMotion, lightweightFlow: false)
        guard let flow else { return (aux, gpu) }
        flow.command.commit()
        withExtendedLifetime(flow.previousInputs) { flow.command.waitUntilCompleted() }
        if flow.command.status == .error { aux.markFlowFailed() }
        flow.scratch.forEach(pool.recycle)
        return (aux, gpu + gpuTime(flow.command))
    }

    /// Waits for the luma and model input, then submits the classic flow without waiting for it.
    /// Read the flow textures after the returned group completes. The command retains both
    /// frames' analysis inputs through completion.
    /// Lightweight flow scores zero, global and coarse vectors at level 0 without local refinement.
    func processPipelined(frame: MTLTexture, prev: FrameAux?, changeMask: MTLTexture?, neural: NeuralFlow,
                          content: ContentType = .games,
                          subpixel: Bool = true, skipGlobalMotion: Bool = false, lightweightFlow: Bool = false,
                          onFlowComplete: @escaping (Double) -> Void) -> (FrameAux, DispatchGroup?) {
        processPipelined(frame: .bgra(frame), prev: prev, changeMask: changeMask, neural: neural,
                         content: content,
                         subpixel: subpixel, skipGlobalMotion: skipGlobalMotion, lightweightFlow: lightweightFlow,
                         onFlowComplete: onFlowComplete)
    }

    func processPipelined(frame: FlowInput, prev: FrameAux?, changeMask: MTLTexture?, neural: NeuralFlow?,
                          content: ContentType = .games,
                          subpixel: Bool = true, skipGlobalMotion: Bool = false, lightweightFlow: Bool = false,
                          onFlowComplete: @escaping (Double) -> Void) -> (FrameAux, DispatchGroup?) {
        let (aux, gpu, flow) = prepare(frame: frame, prev: prev, changeMask: changeMask, neural: neural,
                                       content: content, subpixel: subpixel, skipGlobalMotion: skipGlobalMotion,
                                       lightweightFlow: lightweightFlow)
        guard let flow else {
            onFlowComplete(gpu)
            return (aux, nil)
        }
        let group = DispatchGroup()
        group.enter()
        // A reset may drop Capture's references to either frame during cmd2.
        flow.command.addCompletedHandler { [self, scratch = flow.scratch, previousInputs = flow.previousInputs,
                                            currentInputs = aux.retainAnalysisInputs()] cmd in
            withExtendedLifetime((previousInputs, currentInputs, aux)) {
                if cmd.status == .error { aux.markFlowFailed() }
                scratch.forEach(pool.recycle)
                onFlowComplete(gpu + gpuTime(cmd))
            }
            group.leave()
        }
        flow.command.commit()
        return (aux, group)
    }

    /// Retains the two pyramids through publication in case a reserved inference fails or is cancelled.
    /// Invoke only after the lightweight flow completes and before publishing `aux`.
    func makeClassicFlowFallback(for aux: FrameAux, prev: FrameAux) -> (() -> Double)? {
        guard let previousInputs = prev.retainAnalysisInputs(), let currentInputs = aux.retainAnalysisInputs(),
              previousInputs.pyramid.count == Self.levels, currentInputs.pyramid.count == Self.levels,
              previousInputs.pyramid[0].width == currentInputs.pyramid[0].width,
              previousInputs.pyramid[0].height == currentInputs.pyramid[0].height,
              let copy = aux.copy else { return nil }
        return { [self] in
            guard let fallback = encodeFields(frameWidth: copy.width,
                                              sizes: Self.levelSizes(width: copy.width, height: copy.height),
                                              pyramid: currentInputs.pyramid, previousInputs: previousInputs,
                                              globals: aux.globalMotion, changeMask: aux.changeMask.map(FlowMask.dilated),
                                              subpixel: true, lightweightFlow: false) else {
                aux.markFlowFailed()
                return 0
            }
            fallback.command.commit()
            withExtendedLifetime((previousInputs, currentInputs)) { fallback.command.waitUntilCompleted() }
            fallback.scratch.forEach(pool.recycle)
            if fallback.command.status == .completed {
                aux.replaceFlow(with: fallback.fields)
            } else {
                aux.markFlowFailed()
                pool.recycle(fallback.fields.a)
                pool.recycle(fallback.fields.b)
            }
            return gpuTime(fallback.command)
        }
    }

    private struct EncodedFlow {
        let command: MTLCommandBuffer
        let fields: (a: MTLTexture, b: MTLTexture)
        let globals: [SIMD2<Float>]
        let mask: MTLTexture?
        let scratch: [MTLTexture]
        let previousInputs: FrameAux.AnalysisInputs
    }

    private func prepare(frame: FlowInput, prev: FrameAux?, changeMask: MTLTexture?, neural: NeuralFlow?,
                         content: ContentType, subpixel: Bool, skipGlobalMotion: Bool, lightweightFlow: Bool)
        -> (FrameAux, Double, EncodedFlow?) {
        let tileSetID = Self.nextTileSetID()
        let source: MTLTexture
        let copy: MTLTexture
        let lumaPipeline: MTLComputePipelineState
        let tilePipeline: MTLComputePipelineState
        let conversion: (sourceCbCr: MTLTexture, matrix: YCbCrMatrix, location: ChromaLocation, y: MTLTexture, cbcr: MTLTexture)?
        var allocatedCopy: MTLTexture?
        var allocatedConversionY: MTLTexture?
        var allocatedConversionCbCr: MTLTexture?
        var pyramid: [MTLTexture] = []
        var tiles: MTLBuffer?

        func failed(_ gpuSeconds: Double = 0) -> (FrameAux, Double, EncodedFlow?) {
            if let allocatedCopy { pool.recycle(allocatedCopy, frameCopy: true) }
            if let allocatedConversionY { pool.recycle(allocatedConversionY) }
            if let allocatedConversionCbCr { pool.recycle(allocatedConversionCbCr) }
            pyramid.forEach(pool.recycle)
            if let tiles { pool.recycle(tiles) }
            if let changeMask { pool.recycle(changeMask) }
            let aux = FrameAux(pyramid: [], flowFromPrev: nil, tiles: nil, tileCount: 0,
                               tileSetID: tileSetID, globalMotion: [], pool: pool)
            aux.isCut = true
            return (aux, gpuSeconds, nil)
        }

        switch frame {
        case .bgra(let texture):
            let isHDR = texture.pixelFormat == .rgba16Float
            source = texture
            guard let frameCopy = pool.make(texture.width, texture.height, texture.pixelFormat, frameCopy: true) else {
                return failed()
            }
            allocatedCopy = frameCopy
            copy = frameCopy
            lumaPipeline = isHDR ? down8HDR : down8
            tilePipeline = isHDR ? tilesHDRPipe : tilesPipe
            conversion = nil
        case .nv12(let y, let cbcr, let matrix, let location):
            source = y
            guard let frameCopy = pool.make(y.width, y.height, .bgra8Unorm, renderTarget: true, frameCopy: true) else {
                return failed()
            }
            allocatedCopy = frameCopy
            guard let yCopy = pool.makePlaneCopyOptional(of: y) else { return failed() }
            allocatedConversionY = yCopy
            guard let cbcrCopy = pool.makePlaneCopyOptional(of: cbcr) else { return failed() }
            allocatedConversionCbCr = cbcrCopy
            copy = frameCopy
            lumaPipeline = down8Y
            tilePipeline = tilesYPipe
            conversion = (cbcr, matrix, location, yCopy, cbcrCopy)
        }
        let sizes = Self.levelSizes(width: copy.width, height: copy.height)
        for size in sizes {
            guard let level = pool.make(size.0, size.1, .r16Float) else { return failed() }
            pyramid.append(level)
        }
        let n = GlobalMotion.tileSize
        let origins = skipGlobalMotion ? [] : GlobalMotion.tileOrigins(width: copy.width, height: copy.height)
        tiles = origins.isEmpty ? nil : pool.makeBuffer(length: origins.count * n * n * 4)
        let activeTileCount = tiles == nil ? 0 : origins.count

        // 1. Tiled copy, pyramid, tiles and optional model input.
        guard let cmd1 = queue.makeCommandBuffer(), let blit = cmd1.makeBlitCommandEncoder() else { return failed() }
        blit.copy(from: source, to: conversion?.y ?? copy)
        if let conversion { blit.copy(from: conversion.sourceCbCr, to: conversion.cbcr) }
        blit.endEncoding()
        if let conversion {
            guard encodeNV12Conversion(y: conversion.y, cbcr: conversion.cbcr, matrix: conversion.matrix,
                                       location: conversion.location, into: copy, on: cmd1) else { return failed() }
        }
        guard let enc1 = cmd1.makeComputeCommandEncoder() else { return failed() }
        let lumaSource = conversion?.y ?? copy
        dispatch(enc1, lumaPipeline, textures: [lumaSource, pyramid[0]], size: sizes[0])
        for l in 1..<Self.levels {
            dispatch(enc1, down2, textures: [pyramid[l - 1], pyramid[l]], size: sizes[l])
        }
        if let tiles, activeTileCount > 0 {
            var nn = Int32(n)
            enc1.setComputePipelineState(tilePipeline)
            enc1.setTexture(lumaSource, index: 0)
            enc1.setBuffer(tiles, offset: 0, index: 0)
            origins.withUnsafeBytes {
                guard let base = $0.baseAddress else { return }
                enc1.setBytes(base, length: $0.count, index: 1)
            }
            enc1.setBytes(&nn, length: 4, index: 2)
            enc1.dispatchThreads(MTLSize(width: n, height: n * activeTileCount, depth: 1),
                                 threadsPerThreadgroup: threadgroup(tilePipeline))
        }
        let shrink = neural?.encodeShrink(from: copy, on: enc1)
        enc1.endEncoding()
        cmd1.commit()
        withExtendedLifetime(shrink?.retention) { cmd1.waitUntilCompleted() }

        guard cmd1.status == .completed else { return failed(gpuTime(cmd1)) }

        let motion = prev.flatMap { prev in
            encodeFlow(frameWidth: copy.width, sizes: sizes, pyramid: pyramid,
                       tiles: tiles, tileCount: activeTileCount, tileSetID: tileSetID,
                       prev: prev, changeMask: changeMask, content: content,
                       subpixel: subpixel, lightweightFlow: lightweightFlow)
        }
        if motion == nil, let changeMask { pool.recycle(changeMask) }
        let aux = FrameAux(pyramid: pyramid, flowFromPrev: motion?.fields, tiles: tiles,
                           tileCount: activeTileCount, tileSetID: tileSetID, globalMotion: motion?.globals ?? [],
                           changeMask: motion?.mask, copy: copy,
                           nv12: conversion.map { ($0.y, $0.cbcr, $0.matrix, $0.location) }, pool: pool)
        if let shrink { aux.small = shrink.buffer }
        return (aux, gpuTime(cmd1), motion)
    }

    private func encodeNV12Conversion(y: MTLTexture, cbcr: MTLTexture, matrix: YCbCrMatrix,
                                      location: ChromaLocation, into copy: MTLTexture, on command: MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = copy
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var color = SIMD2(matrix.rawValue, location.rawValue)
        encoder.setRenderPipelineState(nv12ToBGRA)
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(cbcr, index: 1)
        encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD2<Int32>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private func encodeFlow(frameWidth: Int, sizes: [(Int, Int)], pyramid: [MTLTexture],
                            tiles: MTLBuffer?, tileCount: Int, tileSetID: UInt64,
                            prev: FrameAux, changeMask: MTLTexture?, content: ContentType, subpixel: Bool,
                            lightweightFlow: Bool) -> EncodedFlow? {
        guard let previousInputs = prev.retainAnalysisInputs() else { return nil }
        let prevPyramid = previousInputs.pyramid
        guard prevPyramid.count == Self.levels,
              prevPyramid[0].width == pyramid[0].width, prevPyramid[0].height == pyramid[0].height else { return nil }

        // 2. Dominant motions (CPU).
        var globals: [SIMD2<Float>] = []
        if let tiles, let prevTiles = previousInputs.tiles, prev.tileCount == tileCount {
            globals = global.estimate(tilesA: prevTiles.contents().assumingMemoryBound(to: Float.self),
                                      tilesB: tiles.contents().assumingMemoryBound(to: Float.self),
                                      count: tileCount, tileSetIDA: prev.tileSetID, tileSetIDB: tileSetID)
        }
        return encodeFields(frameWidth: frameWidth, sizes: sizes, pyramid: pyramid, previousInputs: previousInputs,
                            globals: globals, changeMask: changeMask.map { .raw($0, content) },
                            subpixel: subpixel, lightweightFlow: lightweightFlow)
    }

    private enum FlowMask {
        case raw(MTLTexture, ContentType)
        case dilated(MTLTexture)
    }

    static func clampMotionRadius(_ value: Float, maxRadius: Float = 4096) -> Int32 {
        guard value.isFinite, value > 0 else { return 0 }
        return Int32(ceil(min(value, maxRadius)))
    }

    private func encodeFields(frameWidth: Int, sizes: [(Int, Int)], pyramid: [MTLTexture],
                              previousInputs: FrameAux.AnalysisInputs, globals: [SIMD2<Float>],
                              changeMask: FlowMask?, subpixel: Bool, lightweightFlow: Bool) -> EncodedFlow? {
        // 3. Grow the mask by half the largest dominant motion plus a margin for local motion.
        // Flow uses a wider mask because the warp checks neighbouring vectors and samples
        // both fields at reprojected positions.
        guard let cmd2 = queue.makeCommandBuffer(), let enc = cmd2.makeComputeCommandEncoder() else {
            return nil
        }
        var scratch: [MTLTexture] = []
        var rawToRecycle: MTLTexture?
        var masks: [MTLTexture] = []
        var fields: [MTLTexture] = []
        var renderMask: MTLTexture?

        func abort() -> EncodedFlow? {
            enc.endEncoding()
            scratch.forEach(pool.recycle)
            fields.forEach(pool.recycle)
            return nil
        }

        if let changeMask {
            let rawMaxG = globals.map { simd_length($0) }.max() ?? 0
            let maxG = (rawMaxG.isFinite && rawMaxG >= 0) ? min(rawMaxG, Float(max(frameWidth, 0))) : 0
            let block = Float(ChangeDetector.block)
            let flowMargin = max(24, 10 + Self.clampMotionRadius(maxG / block))
            let (w, h) = sizes[0]
            guard let tmp = pool.make(w, h, .r8Unorm) else { return abort() }
            scratch.append(tmp)
            let dilated: MTLTexture
            switch changeMask {
            case .raw(let raw, let content):
                let localMargin: Float = content == .video ? 32 : 16
                let renderRadius = Self.clampMotionRadius((maxG / 2 + localMargin) / block)
                guard let allocatedDilated = pool.make(w, h, .r8Unorm) else { return abort() }
                dilated = allocatedDilated
                dilate(enc, from: raw, via: tmp, to: dilated, radius: renderRadius)
                rawToRecycle = raw
            case .dilated(let mask):
                dilated = mask
            }
            guard let flowMask = pool.make(w, h, .r8Unorm) else {
                if case .raw = changeMask { pool.recycle(dilated) }
                return abort()
            }
            dilate(enc, from: dilated, via: tmp, to: flowMask, radius: flowMargin)
            renderMask = dilated
            scratch.append(flowMask)
            masks.append(flowMask)
            for l in 1..<Self.levels {
                let (w, h) = sizes[l]
                guard let downsampled = pool.make(w, h, .r8Unorm) else {
                    if case .raw = changeMask { pool.recycle(dilated) }
                    return abort()
                }
                dispatch(enc, maskDown2, textures: [masks[l - 1], downsampled], size: sizes[l])
                masks.append(downsampled)
                scratch.append(downsampled)
            }
        }

        // 4. Flow, coarsest → finest, once per grid (α = 0: on prev's grid, α = 1: on this frame's grid).
        let globalsBuf = globals.isEmpty ? [SIMD2<Float>(0, 0)] : globals
        let hasMask: Int32 = masks.isEmpty ? 0 : 1
        for alpha: Float in [0, 1] {
            precondition(alpha == 0 || alpha == 1)
            var coarse: MTLTexture = zeroFlow
            for l in stride(from: Self.levels - 1, through: 0, by: -1) {
                let (w, h) = sizes[l]
                guard let raw = pool.make(w, h, .rgba16Float) else {
                    if case .raw = changeMask, let renderMask { pool.recycle(renderMask) }
                    return abort()
                }
                let lightweightLevel = lightweightFlow && l == 0
                let filtered: MTLTexture
                if lightweightLevel {
                    filtered = raw
                } else {
                    guard let allocatedFiltered = pool.make(w, h, .rgba16Float) else {
                        pool.recycle(raw)
                        if case .raw = changeMask, let renderMask { pool.recycle(renderMask) }
                        return abort()
                    }
                    filtered = allocatedFiltered
                }
                let coarsest = l == Self.levels - 1
                let mask = masks.isEmpty ? zeroFlow : masks[l]
                var params = SearchParams(
                    radius: lightweightLevel ? 0 : (coarsest ? 6 : (l == 0 ? 1 : 2)),
                    lambdaZero: 0.0008,
                    lambdaSmooth: coarsest ? 0 : 0.0015,
                    hasCoarse: coarsest ? 0 : 1,
                    subpixel: l == 0 && subpixel && !lightweightLevel ? 1 : 0,
                    alpha: alpha,
                    globalCount: Int32(globals.count),
                    levelScale: Float(frameWidth) / Float(w),
                    hasMask: hasMask)
                enc.setComputePipelineState(search)
                enc.setTexture(previousInputs.pyramid[l], index: 0)
                enc.setTexture(pyramid[l], index: 1)
                enc.setTexture(coarse, index: 2)
                enc.setTexture(raw, index: 3)
                enc.setTexture(mask, index: 4)
                enc.setBytes(&params, length: MemoryLayout<SearchParams>.stride, index: 0)
                globalsBuf.withUnsafeBytes {
                    guard let base = $0.baseAddress else { return }
                    enc.setBytes(base, length: $0.count, index: 1)
                }
                enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                                    threadsPerThreadgroup: threadgroup(search))
                if !lightweightLevel {
                    dispatch(enc, median, textures: [raw, filtered, mask], size: (w, h))
                    scratch.append(raw)
                }
                if l > 0 { scratch.append(filtered) } else { fields.append(filtered) }
                coarse = filtered
            }
        }
        enc.endEncoding()
        guard fields.count == 2 else {
            if case .raw = changeMask, let renderMask { pool.recycle(renderMask) }
            return abort()
        }
        if let rawToRecycle { scratch.append(rawToRecycle) }
        return EncodedFlow(command: cmd2, fields: (a: fields[0], b: fields[1]), globals: globals,
                           mask: renderMask, scratch: scratch, previousInputs: previousInputs)
    }

    private func dilate(_ enc: MTLComputeCommandEncoder, from input: MTLTexture, via scratch: MTLTexture,
                        to output: MTLTexture, radius: Int32) {
        var r = radius
        enc.setComputePipelineState(dilatePipe)
        enc.setBytes(&r, length: MemoryLayout<Int32>.stride, index: 0)
        for (axis, src, dst) in [(Int32(0), input, scratch), (Int32(1), scratch, output)] {
            var vertical = axis
            enc.setTexture(src, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&vertical, length: MemoryLayout<Int32>.stride, index: 1)
            enc.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1),
                                threadsPerThreadgroup: threadgroup(dilatePipe))
        }
    }

    private func gpuTime(_ cmd: MTLCommandBuffer) -> Double {
        max(0, cmd.gpuEndTime - cmd.gpuStartTime)
    }

    private func threadgroup(_ p: MTLComputePipelineState) -> MTLSize {
        let w = p.threadExecutionWidth
        return MTLSize(width: w, height: max(1, min(8, p.maxTotalThreadsPerThreadgroup / w)), depth: 1)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ p: MTLComputePipelineState,
                          textures: [MTLTexture], size: (Int, Int)) {
        enc.setComputePipelineState(p)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        enc.dispatchThreads(MTLSize(width: size.0, height: size.1, depth: 1), threadsPerThreadgroup: threadgroup(p))
    }
}
