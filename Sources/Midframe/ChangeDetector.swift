import Metal

/// GPU check for "is this captured frame actually different from the last new one?", which also
/// records *where* it changed.
///
/// ScreenCaptureKit's per-window streams report `.complete` with a full-window dirty rect on
/// every vsync even when the content is static, so frame status alone cannot recover the app's
/// real frame cadence, which interpolation depends on. This compares every 2nd pixel in each
/// dimension and writes one flag per 8×8 block (the flow field's grid). The warp uses that mask to
/// copy unchanged regions directly instead of interpolating them.
final class ChangeDetector {
    static let block = 8

    private let queue: MTLCommandQueue
    private let anyPipeline: MTLComputePipelineState
    private let pipeline: MTLComputePipelineState
    private let hdrPipeline: MTLComputePipelineState
    private let nv12Pipeline: MTLComputePipelineState
    private let bgraThreadsPerBlock: Int
    private let hdrThreadsPerBlock: Int
    private let nv12ThreadsPerBlock: Int
    private let counter: MTLBuffer
    private let pool: TexturePool?
    private var spareMask: MTLTexture?

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    inline uint quad_or_flag(uint c) {
        c |= simd_shuffle_xor(c, 1);
        return c | simd_shuffle_xor(c, 2);
    }

    // One thread per 8x8 block: 16 samples (every 2nd pixel), flag if any differs.
    kernel void fg_diff(texture2d<float, access::read> a [[texture(0)]],
                        texture2d<float, access::read> b [[texture(1)]],
                        texture2d<half, access::write> mask [[texture(2)]],
                        device atomic_uint* changed [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        uint c = 0;
        if (gid.x < mask.get_width() && gid.y < mask.get_height()) {
            uint2 base = gid * 8;
            uint w = a.get_width(), h = a.get_height();
            if (w > 0 && h > 0) {
                for (uint y = 0; y < 8 && c == 0; y += 2)
                    for (uint x = 0; x < 8; x += 2) {
                        uint2 p = min(base + uint2(x, y), uint2(w - 1, h - 1));
                        float3 d = abs(a.read(p).rgb - b.read(p).rgb);
                        if (max3(d.x, d.y, d.z) > (2.0 / 255.0)) { c = 1; break; }
                    }
            }
            mask.write(half4(half(c)), gid);
        }
        uint s = simd_sum(c);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }

    // A quad covers the four sampled columns of one block. Across the SIMD group,
    // consecutive lanes read every other pixel of the same row of the IOSurface.
    kernel void fg_diff_coalesced(texture2d<float, access::read> a [[texture(0)]],
                                  texture2d<float, access::read> b [[texture(1)]],
                                  texture2d<half, access::write> mask [[texture(2)]],
                                  device atomic_uint* changed [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        uint outWidth = mask.get_width() * 4, outHeight = mask.get_height();
        if (gid.x >= outWidth || gid.y >= outHeight) return;
        uint w = a.get_width(), h = a.get_height();
        if (w == 0 || h == 0) return;
        uint column = gid.x % 4;
        uint2 block = uint2(gid.x / 4, gid.y);
        uint2 base = block * 8 + uint2(column * 2, 0);
        uint2 limit = uint2(w - 1, h - 1);
        uint c = 0;
        for (uint y = 0; y < 8 && c == 0; y += 2) {
            uint2 p = min(base + uint2(0, y), limit);
            float3 d = abs(a.read(p).rgb - b.read(p).rgb);
            c = max3(d.x, d.y, d.z) > (2.0 / 255.0);
        }
        c = quad_or_flag(c);
        if (column == 0) mask.write(half4(half(c)), block);
        uint s = simd_sum(column == 0 ? c : 0u);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }

    inline float3 hdr_perceptual(float3 c) {
        float3 p = max(c, 0.0);
        return sqrt(p / (1.0 + p));
    }

    inline bool hdr_pixel_changed(float3 a, float3 b) {
        float3 d = abs(hdr_perceptual(a) - hdr_perceptual(b));
        return max3(d.x, d.y, d.z) > (2.0 / 255.0);
    }

    // Passthrough and recording only need a yes/no answer. Once a SIMD group
    // finds a change, later groups can skip their reads. A stale zero is safe:
    // it just means doing more comparisons. Only the CPU resets the flag.
    kernel void fg_any_changed(texture2d<float, access::read> a [[texture(0)]],
                               texture2d<float, access::read> b [[texture(1)]],
                               device atomic_uint* changed [[buffer(0)]],
                               constant bool& hdr [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        uint2 limit = uint2(a.get_width() - 1, a.get_height() - 1);
        uint2 base = uint2(gid.x * 2, gid.y * 8);
        for (uint y = 0; y < 8; y += 2) {
            if (atomic_load_explicit(changed, memory_order_relaxed) != 0) return;
            uint2 p = min(base + uint2(0, y), limit);
            float3 lhs = a.read(p).rgb, rhs = b.read(p).rgb;
            float3 d = abs(lhs - rhs);
            bool diff = hdr ? hdr_pixel_changed(lhs, rhs) : max3(d.x, d.y, d.z) > (2.0 / 255.0);
            if (simd_any(diff)) {
                if (simd_is_first()) atomic_store_explicit(changed, 1, memory_order_relaxed);
                return;
            }
        }
    }

    kernel void fg_diff_hdr(texture2d<float, access::read> a [[texture(0)]],
                            texture2d<float, access::read> b [[texture(1)]],
                            texture2d<half, access::write> mask [[texture(2)]],
                            device atomic_uint* changed [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint c = 0;
        if (gid.x < mask.get_width() && gid.y < mask.get_height()) {
            uint2 base = gid * 8;
            uint w = a.get_width(), h = a.get_height();
            if (w > 0 && h > 0) {
                uint2 limit = uint2(w - 1, h - 1);
                for (uint y = 0; y < 8 && c == 0; y += 2)
                    for (uint x = 0; x < 8; x += 2) {
                        uint2 p = min(base + uint2(x, y), limit);
                        if (hdr_pixel_changed(a.read(p).rgb, b.read(p).rgb)) { c = 1; break; }
                    }
            }
            mask.write(half4(half(c)), gid);
        }
        uint s = simd_sum(c);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }

    kernel void fg_diff_coalesced_hdr(texture2d<float, access::read> a [[texture(0)]],
                                      texture2d<float, access::read> b [[texture(1)]],
                                      texture2d<half, access::write> mask [[texture(2)]],
                                      device atomic_uint* changed [[buffer(0)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        uint outWidth = mask.get_width() * 4, outHeight = mask.get_height();
        if (gid.x >= outWidth || gid.y >= outHeight) return;
        uint w = a.get_width(), h = a.get_height();
        if (w == 0 || h == 0) return;
        uint column = gid.x % 4;
        uint2 block = uint2(gid.x / 4, gid.y);
        uint2 base = block * 8 + uint2(column * 2, 0);
        uint2 limit = uint2(w - 1, h - 1);
        uint c = 0;
        for (uint y = 0; y < 8 && c == 0; y += 2) {
            uint2 p = min(base + uint2(0, y), limit);
            c = hdr_pixel_changed(a.read(p).rgb, b.read(p).rgb);
        }
        c = quad_or_flag(c);
        if (column == 0) mask.write(half4(half(c)), block);
        uint s = simd_sum(column == 0 ? c : 0u);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }

    inline bool nv12_luma_changed(texture2d<float, access::read> a, texture2d<float, access::read> b,
                                  uint2 block, uint column) {
        uint w = a.get_width(), h = a.get_height();
        if (w == 0 || h == 0) return false;
        uint2 base = block * 8 + uint2(column * 2, 0);
        uint2 limit = uint2(w - 1, h - 1);
        for (uint y = 0; y < 8; y += 2) {
            uint2 p = min(base + uint2(0, y), limit);
            if (abs(a.read(p).r - b.read(p).r) > (2.0 / 255.0)) return true;
        }
        return false;
    }

    inline bool nv12_chroma_changed(texture2d<float, access::read> a, texture2d<float, access::read> b,
                                    uint2 block, uint column) {
        uint w = a.get_width(), h = a.get_height();
        if (w == 0 || h == 0) return false;
        uint2 limit = uint2(w - 1, h - 1);
        uint2 p = min(block * 4 + uint2(column % 2, column / 2) * 2, limit);
        float2 d = abs(a.read(p).rg - b.read(p).rg);
        return max(d.x, d.y) > (1.0 / 255.0);
    }

    kernel void fg_diff_nv12(texture2d<float, access::read> yA [[texture(0)]],
                             texture2d<float, access::read> yB [[texture(1)]],
                             texture2d<half, access::write> mask [[texture(2)]],
                             texture2d<float, access::read> cbcrA [[texture(3)]],
                             texture2d<float, access::read> cbcrB [[texture(4)]],
                             device atomic_uint* changed [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        uint outWidth = mask.get_width() * 4, outHeight = mask.get_height();
        if (gid.x >= outWidth || gid.y >= outHeight) return;
        uint column = gid.x % 4;
        uint2 block = uint2(gid.x / 4, gid.y);
        uint c = quad_or_flag(nv12_luma_changed(yA, yB, block, column));
        if (c == 0) c = nv12_chroma_changed(cbcrA, cbcrB, block, column);
        c = quad_or_flag(c);
        if (column == 0) mask.write(half4(half(c)), block);
        uint s = simd_sum(column == 0 ? c : 0u);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }

    kernel void fg_diff_nv12_scalar(texture2d<float, access::read> yA [[texture(0)]],
                                    texture2d<float, access::read> yB [[texture(1)]],
                                    texture2d<half, access::write> mask [[texture(2)]],
                                    texture2d<float, access::read> cbcrA [[texture(3)]],
                                    texture2d<float, access::read> cbcrB [[texture(4)]],
                                    device atomic_uint* changed [[buffer(0)]],
                                    uint2 block [[thread_position_in_grid]]) {
        uint outWidth = mask.get_width(), outHeight = mask.get_height();
        if (block.x >= outWidth || block.y >= outHeight) return;
        uint c = 0;
        for (uint column = 0; column < 4 && c == 0; ++column) {
            c = nv12_luma_changed(yA, yB, block, column) || nv12_chroma_changed(cbcrA, cbcrB, block, column);
        }
        mask.write(half4(half(c)), block);
        uint s = simd_sum(c);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }
    """

    init(device: MTLDevice, pool: TexturePool?, queue: MTLCommandQueue? = nil, coalesced: Bool = true) throws {
        self.pool = pool
        guard let q = queue ?? device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        self.queue = q
        let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func makePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = lib.makeFunction(name: name) else { throw FGError("\(name) missing") }
            return try device.makeComputePipelineState(function: fn)
        }
        func selectPipeline(quad: String, scalar: String) throws -> (MTLComputePipelineState, Int) {
            if coalesced {
                let candidate = try makePipeline(quad)
                if candidate.threadExecutionWidth.isMultiple(of: 4) { return (candidate, 4) }
            }
            return (try makePipeline(scalar), 1)
        }
        anyPipeline = try makePipeline("fg_any_changed")
        (pipeline, bgraThreadsPerBlock) = try selectPipeline(quad: "fg_diff_coalesced", scalar: "fg_diff")
        (hdrPipeline, hdrThreadsPerBlock) = try selectPipeline(quad: "fg_diff_coalesced_hdr", scalar: "fg_diff_hdr")
        (nv12Pipeline, nv12ThreadsPerBlock) = try selectPipeline(quad: "fg_diff_nv12", scalar: "fg_diff_nv12_scalar")
        guard let buf = device.makeBuffer(length: 4, options: .storageModeShared) else { throw FGError("no buffer") }
        counter = buf
    }

    private func compatible(_ a: MTLTexture, _ b: MTLTexture) -> Bool {
        a.width > 0 && a.height > 0 && a.width == b.width && a.height == b.height
            && (a.pixelFormat == .rgba16Float) == (b.pixelFormat == .rgba16Float)
    }

    /// Same samples and edge clamping as compare(), without a mask or block count.
    /// Treat incompatible frames and GPU errors as changes so capture can proceed.
    func differs(_ a: MTLTexture, _ b: MTLTexture) -> Bool {
        guard compatible(a, b) else { return true }
        return compare(a, b, chroma: nil, pipeline: anyPipeline, threadsPerBlock: 4, writeMask: false).changedBlocks != 0
    }

    /// Number of changed 8×8 blocks and the per-block mask (r8Unorm, 1 = changed).
    /// Size and HDR mode transitions count as entirely changed and return no mask.
    /// Blocks until the GPU finishes.
    func compare(_ a: MTLTexture, _ b: MTLTexture) -> (changedBlocks: Int, mask: MTLTexture?) {
        guard compatible(a, b) else { return (Int.max, nil) }
        if a.pixelFormat == .rgba16Float {
            return compare(a, b, chroma: nil, pipeline: hdrPipeline, threadsPerBlock: hdrThreadsPerBlock)
        }
        return compare(a, b, chroma: nil, pipeline: pipeline, threadsPerBlock: bgraThreadsPerBlock)
    }

    func compareNV12(yA: MTLTexture, cbcrA: MTLTexture, yB: MTLTexture, cbcrB: MTLTexture)
        -> (changedBlocks: Int, mask: MTLTexture?) {
        guard yA.width > 0, yA.height > 0, yA.width == yB.width, yA.height == yB.height,
              cbcrA.width > 0, cbcrA.height > 0, cbcrA.width == cbcrB.width, cbcrA.height == cbcrB.height else {
            return (Int.max, nil)
        }
        return compare(yA, yB, chroma: (cbcrA, cbcrB), pipeline: nv12Pipeline, threadsPerBlock: nv12ThreadsPerBlock)
    }

    private func compare(_ a: MTLTexture, _ b: MTLTexture, chroma: (MTLTexture, MTLTexture)?,
                         pipeline: MTLComputePipelineState, threadsPerBlock: Int, writeMask: Bool = true)
        -> (changedBlocks: Int, mask: MTLTexture?) {
        let mw = (a.width + Self.block - 1) / Self.block, mh = (a.height + Self.block - 1) / Self.block
        let mask = writeMask ? makeMask(mw, mh) : nil
        guard !writeMask || mask != nil else { return (Int.max, nil) }
        counter.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else {
            if let mask { recycle(mask) }
            return (Int.max, nil)
        }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(a, index: 0)
        enc.setTexture(b, index: 1)
        if let mask {
            enc.setTexture(mask, index: 2)
        } else {
            var isHDR = a.pixelFormat == .rgba16Float
            enc.setBytes(&isHDR, length: MemoryLayout<Bool>.size, index: 1)
        }
        if let (cbcrA, cbcrB) = chroma {
            enc.setTexture(cbcrA, index: 3)
            enc.setTexture(cbcrB, index: 4)
        }
        enc.setBuffer(counter, offset: 0, index: 0)
        let w = pipeline.threadExecutionWidth
        let tg = MTLSize(width: w, height: max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / w)), depth: 1)
        enc.dispatchThreads(MTLSize(width: mw * threadsPerBlock, height: mh, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else {
            if let mask { recycle(mask) }
            return (Int.max, nil)
        }
        return (Int(counter.contents().load(as: UInt32.self)), mask)
    }

    private func makeMask(_ width: Int, _ height: Int) -> MTLTexture? {
        if let pool { return pool.make(width, height, .r8Unorm) }
        // Without flow there are no frame copies to evict old pool sizes on resize.
        // The serial capture queue only needs one recycled mask, like the counter.
        if let mask = spareMask {
            spareMask = nil
            if mask.width == width && mask.height == height { return mask }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width,
                                                           height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return queue.device.makeTexture(descriptor: desc)
    }

    func recycle(_ mask: MTLTexture) {
        if let pool { pool.recycle(mask) }
        else { spareMask = mask }
    }
}
