import CoreVideo
import Foundation
import Metal
import simd

/// Recycles intermediate textures so per-frame work doesn't allocate.
final class TexturePool {
    private struct Key: Hashable { let w: Int, h: Int, fmt: UInt }
    private let device: MTLDevice
    private let lock = NSLock()
    private var free: [Key: [MTLTexture]] = [:]

    init(device: MTLDevice) { self.device = device }

    func make(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat) -> MTLTexture {
        let key = Key(w: w, h: h, fmt: fmt.rawValue)
        lock.lock()
        if let t = free[key]?.popLast() { lock.unlock(); return t }
        lock.unlock()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
        // Frame copies (BGRA) are only ever read by shaders; read-only keeps lossless GPU
        // compression available. Everything else is written by compute kernels.
        d.usage = fmt == .bgra8Unorm ? [.shaderRead] : [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)!
    }

    private var freeBuffers: [Int: [MTLBuffer]] = [:]

    func makeBuffer(length: Int) -> MTLBuffer {
        lock.lock()
        if let b = freeBuffers[length]?.popLast() { lock.unlock(); return b }
        lock.unlock()
        return device.makeBuffer(length: length, options: .storageModeShared)!
    }

    func recycle(_ b: MTLBuffer) {
        lock.lock(); defer { lock.unlock() }
        freeBuffers[b.length, default: []].append(b)
    }

    func recycle(_ t: MTLTexture) {
        let key = Key(w: t.width, h: t.height, fmt: t.pixelFormat.rawValue)
        lock.lock(); defer { lock.unlock() }
        free[key, default: []].append(t)
    }
}

/// Per-frame GPU data: luma pyramid and the motion field from the previous frame to this one.
final class FrameAux {
    let pyramid: [MTLTexture]          // level i is 1/(8·2^i) of full resolution
    /// Motion prev→this in level-0 px (rgba16Float, xy = motion, z = match cost), on two grids:
    /// `.a` is defined at prev's pixels (forward), `.b` at this frame's pixels (backward).
    let flowFromPrev: (a: MTLTexture, b: MTLTexture)?
    /// Half-res luma tiles for phase correlation (shared memory), and their count.
    let tiles: MTLBuffer?
    let tileCount: Int
    /// Dominant motions prev→this (full-res px) from phase correlation; may be empty.
    let globalMotion: [SIMD2<Float>]
    /// Private (GPU-tiled) copy of the frame. IOSurface textures are linear in memory, which makes
    /// the warp's many shifted 2D reads several times slower; it samples this copy instead.
    let copy: MTLTexture?
    /// prev→this looks like a scene cut (most of the frame changed with no dominant motion):
    /// interpolating would only cross-fade two unrelated images, so the renderer doesn't.
    var isCut = false
    /// 8×8-block mask of where prev→this changed, grown by how far content can travel by mid-time
    /// (r8Unorm, 1 = may be affected by motion); nil = unknown.
    let changeMask: MTLTexture?
    /// This frame shrunk to the neural model's input size (kept for the next frame's inference).
    var small: CVPixelBuffer?
    /// Neural motion prev→this for the midpoint (see NeuralFlow); nil = use the classic fields.
    var neural: (flow: MTLTexture, mask: MTLTexture)?
    var neuralOwner: NeuralFlow?
    private let pool: TexturePool

    init(pyramid: [MTLTexture], flowFromPrev: (a: MTLTexture, b: MTLTexture)?, tiles: MTLBuffer?, tileCount: Int,
         globalMotion: [SIMD2<Float>], changeMask: MTLTexture? = nil, copy: MTLTexture? = nil, pool: TexturePool) {
        self.changeMask = changeMask
        self.copy = copy
        self.pyramid = pyramid
        self.flowFromPrev = flowFromPrev
        self.tiles = tiles
        self.tileCount = tileCount
        self.globalMotion = globalMotion
        self.pool = pool
    }

    deinit {
        pyramid.forEach(pool.recycle)
        if let f = flowFromPrev { pool.recycle(f.a); pool.recycle(f.b) }
        if let tiles { pool.recycle(tiles) }
        if let changeMask { pool.recycle(changeMask) }
        if let copy { pool.recycle(copy) }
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
    private let queue: MTLCommandQueue
    private let down8: MTLComputePipelineState
    private let down2: MTLComputePipelineState
    private let search: MTLComputePipelineState
    private let median: MTLComputePipelineState
    private let tilesPipe: MTLComputePipelineState
    private let dilatePipe: MTLComputePipelineState
    private let zeroFlow: MTLTexture
    private let global = GlobalMotion()

    struct SearchParams {
        var radius: Int32
        var lambdaZero: Float
        var lambdaSmooth: Float
        var hasCoarse: Int32
        var subpixel: Int32
        var alpha: Float
        var globalCount: Int32
        var levelScale: Float      // full-res px per pixel at this level
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant float3 kLuma = float3(0.299, 0.587, 0.114);
    constexpr sampler pxs(coord::pixel, filter::linear, address::clamp_to_edge);

    // Full-res BGRA -> 1/8 luma, exact 8x8 box average via 16 bilinear taps.
    kernel void fg_luma_down8(texture2d<float> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 base = float2(gid) * 8.0;
        float acc = 0.0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++)
                acc += dot(src.sample(pxs, base + float2(x * 2 + 1, y * 2 + 1)).rgb, kLuma);
        dst.write(float4(acc / 16.0), gid);
    }

    kernel void fg_luma_down2(texture2d<float> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        dst.write(src.sample(pxs, float2(gid) * 2.0 + 1.0), gid);
    }

    // Half-res luma tiles for phase correlation: tile k occupies rows [k·N, (k+1)·N) of `out`.
    kernel void fg_tiles(texture2d<float> src [[texture(0)]],
                         device float* out [[buffer(0)]],
                         constant int2* origins [[buffer(1)]],
                         constant int& n [[buffer(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int k = int(gid.y) / n;
        int2 o = origins[k];
        float2 p = (float2(o) + float2(gid.x, gid.y - k * n)) * 2.0 + 1.0;   // centre of a 2x2 block
        out[gid.y * n + gid.x] = dot(src.sample(pxs, p).rgb, kLuma);
    }

    // Separable max filter on the change mask (dilation by `r` blocks along one axis).
    kernel void fg_dilate(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          constant int& r [[buffer(0)]],
                          constant int& vertical [[buffer(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int w = dst.get_width(), h = dst.get_height();
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float m = 0.0;
        for (int i = -r; i <= r && m == 0.0; i++) {
            int2 q = vertical != 0 ? int2(gid.x, clamp(int(gid.y) + i, 0, h - 1))
                                   : int2(clamp(int(gid.x) + i, 0, w - 1), gid.y);
            m = max(m, src.read(uint2(q)).r);
        }
        dst.write(float4(m), gid);
    }

    struct SearchParams { int radius; float lambdaZero; float lambdaSmooth; int hasCoarse; int subpixel; float alpha;
                          int globalCount; float levelScale; };

    // Patch difference over a 3x3 grid of bilinear taps at ±1.5 px (each tap averages 2x2), i.e. a
    // ~4x4 footprint for 9 taps instead of 25.
    inline float sad9(texture2d<float> a, texture2d<float> b, float2 p, float2 v, float alpha) {
        float2 pa = p - alpha * v;
        float2 pb = p + (1.0 - alpha) * v;
        float acc = 0.0;
        for (int y = -1; y <= 1; y++)
            for (int x = -1; x <= 1; x++) {
                float2 o = float2(x, y) * 1.5;
                acc += abs(a.sample(pxs, pa + o).r - b.sample(pxs, pb + o).r);
            }
        return acc * (1.0 / 9.0);
    }

    kernel void fg_flow_search(texture2d<float> la [[texture(0)]],
                               texture2d<float> lb [[texture(1)]],
                               texture2d<float> coarse [[texture(2)]],
                               texture2d<float, access::write> outFlow [[texture(3)]],
                               constant SearchParams& P [[buffer(0)]],
                               constant float2* globals [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outFlow.get_width() || gid.y >= outFlow.get_height()) return;
        float2 p = float2(gid) + 0.5;

        float2 pred = 0.0;
        if (P.hasCoarse != 0) pred = coarse.sample(pxs, p * 0.5).xy * 2.0;

        #define COST(v) (sad9(la, lb, p, (v), P.alpha) + P.lambdaZero * length(v) + P.lambdaSmooth * length((v) - pred))

        float2 best = 0.0;
        float bestCost = COST(float2(0.0));

        if (P.hasCoarse != 0) {
            const float2 offs[5] = { float2(0, 0), float2(-1.5, 0), float2(1.5, 0), float2(0, -1.5), float2(0, 1.5) };
            for (int i = 0; i < 5; i++) {
                float2 c = coarse.sample(pxs, p * 0.5 + offs[i]).xy * 2.0;
                float cc = COST(c);
                if (cc < bestCost) { bestCost = cc; best = c; }
            }
        }

        // Dominant motions are measured precisely over large areas; offer them without penalties.
        bool bestIsGlobal = false;
        for (int i = 0; i < P.globalCount; i++) {
            float2 g = globals[i] / P.levelScale;
            if (length(globals[i]) < 0.5) continue;   // zero motion is already a regular candidate
            float cc = sad9(la, lb, p, g, P.alpha);
            if (cc <= bestCost) { bestCost = cc; best = g; bestIsGlobal = true; }
        }

        float2 center = best;
        for (int dy = -P.radius; dy <= P.radius; dy++)
            for (int dx = -P.radius; dx <= P.radius; dx++) {
                if (dx == 0 && dy == 0) continue;
                float2 v = center + float2(dx, dy);
                float cc = COST(v);
                // A local vector must beat a global one clearly, or the coarse grid's aliasing wins.
                if (cc < bestCost - (bestIsGlobal ? 0.004 : 0.0)) { bestCost = cc; best = v; bestIsGlobal = false; }
            }

        if (P.subpixel != 0 && !bestIsGlobal) {
            center = best;
            for (int dy = -1; dy <= 1; dy++)
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 v = center + float2(dx, dy) * 0.5;
                    float cc = COST(v);
                    if (cc < bestCost) { bestCost = cc; best = v; }
                }
        }
        #undef COST
        outFlow.write(float4(best, bestCost, 1.0), gid);
    }

    inline float median9(thread float* v) {
        for (int i = 1; i < 9; i++) {
            float k = v[i]; int j = i - 1;
            while (j >= 0 && v[j] > k) { v[j + 1] = v[j]; j--; }
            v[j + 1] = k;
        }
        return v[4];
    }

    kernel void fg_flow_median(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> dst [[texture(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float xs[9], ys[9];
        int n = 0;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++) {
                uint2 q = uint2(clamp(int(gid.x) + dx, 0, int(w) - 1), clamp(int(gid.y) + dy, 0, int(h) - 1));
                float4 f = src.read(q);
                xs[n] = f.x; ys[n] = f.y; n++;
            }
        float cost = src.read(gid).z;
        dst.write(float4(median9(xs), median9(ys), cost, 1.0), gid);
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
        down2 = try pipe("fg_luma_down2")
        search = try pipe("fg_flow_search")
        median = try pipe("fg_flow_median")
        tilesPipe = try pipe("fg_tiles")
        dilatePipe = try pipe("fg_dilate")

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        d.usage = [.shaderRead]
        zeroFlow = device.makeTexture(descriptor: d)!
        let zero = [UInt16](repeating: 0, count: 4)
        zero.withUnsafeBytes { zeroFlow.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 8) }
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
    func process(frame: MTLTexture, prev: FrameAux?, changeMask: MTLTexture? = nil) -> (FrameAux, Double) {
        let sizes = Self.levelSizes(width: frame.width, height: frame.height)
        let pyramid = sizes.map { pool.make($0.0, $0.1, .r16Float) }
        let n = GlobalMotion.tileSize
        let origins = GlobalMotion.tileOrigins(width: frame.width, height: frame.height)
        let tiles = origins.isEmpty ? nil : pool.makeBuffer(length: origins.count * n * n * 4)

        // 1. Tiled copy, pyramid + tiles.
        let cmd1 = queue.makeCommandBuffer()!
        let copy = pool.make(frame.width, frame.height, frame.pixelFormat)
        let blit = cmd1.makeBlitCommandEncoder()!
        blit.copy(from: frame, to: copy)
        blit.endEncoding()
        let enc1 = cmd1.makeComputeCommandEncoder()!
        dispatch(enc1, down8, textures: [frame, pyramid[0]], size: sizes[0])
        for l in 1..<Self.levels {
            dispatch(enc1, down2, textures: [pyramid[l - 1], pyramid[l]], size: sizes[l])
        }
        if let tiles {
            var nn = Int32(n)
            enc1.setComputePipelineState(tilesPipe)
            enc1.setTexture(frame, index: 0)
            enc1.setBuffer(tiles, offset: 0, index: 0)
            origins.withUnsafeBytes { enc1.setBytes($0.baseAddress!, length: $0.count, index: 1) }
            enc1.setBytes(&nn, length: 4, index: 2)
            enc1.dispatchThreads(MTLSize(width: n, height: n * origins.count, depth: 1),
                                 threadsPerThreadgroup: threadgroup(tilesPipe))
        }
        enc1.endEncoding()
        cmd1.commit()
        cmd1.waitUntilCompleted()
        var gpu = max(0, cmd1.gpuEndTime - cmd1.gpuStartTime)

        guard let prev, prev.pyramid.count == Self.levels,
              prev.pyramid[0].width == pyramid[0].width, prev.pyramid[0].height == pyramid[0].height else {
            if let changeMask { pool.recycle(changeMask) }
            return (FrameAux(pyramid: pyramid, flowFromPrev: nil, tiles: tiles, tileCount: origins.count,
                             globalMotion: [], copy: copy, pool: pool), gpu)
        }

        // 2. Dominant motions (CPU).
        var globals: [SIMD2<Float>] = []
        if let tiles, let pt = prev.tiles, prev.tileCount == origins.count {
            globals = global.estimate(tilesA: pt.contents().assumingMemoryBound(to: Float.self),
                                      tilesB: tiles.contents().assumingMemoryBound(to: Float.self),
                                      count: origins.count)
        }

        // 3. Flow, coarsest → finest, once per grid (α = 0: on prev's grid, α = 1: on this frame's grid).
        let cmd2 = queue.makeCommandBuffer()!
        let enc = cmd2.makeComputeCommandEncoder()!
        var fields: [MTLTexture] = []
        var scratch: [MTLTexture] = []
        var globalsBuf = globals.isEmpty ? [SIMD2<Float>(0, 0)] : globals
        for alpha: Float in [0, 1] {
            var coarse: MTLTexture = zeroFlow
            for l in stride(from: Self.levels - 1, through: 0, by: -1) {
                let (w, h) = sizes[l]
                let raw = pool.make(w, h, .rgba16Float)
                let filtered = pool.make(w, h, .rgba16Float)
                let coarsest = l == Self.levels - 1
                var params = SearchParams(
                    radius: coarsest ? 6 : (l == 0 ? 1 : 2),
                    lambdaZero: 0.0008,
                    lambdaSmooth: coarsest ? 0 : 0.0015,
                    hasCoarse: coarsest ? 0 : 1,
                    subpixel: l == 0 ? 1 : 0,
                    alpha: alpha,
                    globalCount: Int32(globals.count),
                    levelScale: Float(frame.width) / Float(w))
                enc.setComputePipelineState(search)
                enc.setTexture(prev.pyramid[l], index: 0)
                enc.setTexture(pyramid[l], index: 1)
                enc.setTexture(coarse, index: 2)
                enc.setTexture(raw, index: 3)
                enc.setBytes(&params, length: MemoryLayout<SearchParams>.stride, index: 0)
                enc.setBytes(&globalsBuf, length: MemoryLayout<SIMD2<Float>>.stride * globalsBuf.count, index: 1)
                enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                                    threadsPerThreadgroup: threadgroup(search))
                dispatch(enc, median, textures: [raw, filtered], size: (w, h))
                scratch.append(raw)
                if l > 0 { scratch.append(filtered) } else { fields.append(filtered) }
                coarse = filtered
            }
        }
        // Grow the change mask by how far content can travel to reach a pixel at mid-time (half the
        // largest dominant motion) plus a margin for local motion. Outside it the warp copies A.
        var dilated: MTLTexture?
        if let changeMask {
            let maxG = globals.map { simd_length($0) }.max() ?? 0
            var r = Int32(ceil((maxG / 2 + 16) / Float(ChangeDetector.block)))
            let tmp = pool.make(changeMask.width, changeMask.height, .r8Unorm)
            let out = pool.make(changeMask.width, changeMask.height, .r8Unorm)
            for (vert, src, dst) in [(Int32(0), changeMask, tmp), (Int32(1), tmp, out)] {
                var v = vert
                enc.setComputePipelineState(dilatePipe)
                enc.setTexture(src, index: 0)
                enc.setTexture(dst, index: 1)
                enc.setBytes(&r, length: 4, index: 0)
                enc.setBytes(&v, length: 4, index: 1)
                enc.dispatchThreads(MTLSize(width: out.width, height: out.height, depth: 1),
                                    threadsPerThreadgroup: threadgroup(dilatePipe))
            }
            scratch.append(tmp)
            scratch.append(changeMask)
            dilated = out
        }
        enc.endEncoding()
        cmd2.commit()
        cmd2.waitUntilCompleted()
        scratch.forEach(pool.recycle)
        gpu += max(0, cmd2.gpuEndTime - cmd2.gpuStartTime)
        return (FrameAux(pyramid: pyramid, flowFromPrev: (a: fields[0], b: fields[1]), tiles: tiles,
                         tileCount: origins.count, globalMotion: globals, changeMask: dilated, copy: copy, pool: pool), gpu)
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
