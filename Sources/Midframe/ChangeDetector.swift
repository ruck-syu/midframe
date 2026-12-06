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
    private let pipeline: MTLComputePipelineState
    private let counter: MTLBuffer
    private let pool: TexturePool

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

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
            for (uint y = 0; y < 8 && c == 0; y += 2)
                for (uint x = 0; x < 8; x += 2) {
                    uint2 p = min(base + uint2(x, y), uint2(w - 1, h - 1));
                    float3 d = abs(a.read(p).rgb - b.read(p).rgb);
                    if (max3(d.x, d.y, d.z) > (2.0 / 255.0)) { c = 1; break; }
                }
            mask.write(half4(half(c)), gid);
        }
        uint s = simd_sum(c);
        if (simd_is_first() && s > 0) {
            atomic_fetch_add_explicit(changed, s, memory_order_relaxed);
        }
    }
    """

    init(device: MTLDevice, pool: TexturePool, queue: MTLCommandQueue? = nil) throws {
        self.pool = pool
        guard let q = queue ?? device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        self.queue = q
        let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
        guard let fn = lib.makeFunction(name: "fg_diff") else { throw FGError("fg_diff missing") }
        pipeline = try device.makeComputePipelineState(function: fn)
        guard let buf = device.makeBuffer(length: 4, options: .storageModeShared) else { throw FGError("no buffer") }
        counter = buf
    }

    /// Number of changed 8×8 blocks and the per-block mask (r8Unorm, 1 = changed), or nil
    /// if the sizes differ (treat as entirely changed). Blocks until the GPU finishes.
    func compare(_ a: MTLTexture, _ b: MTLTexture) -> (changedBlocks: Int, mask: MTLTexture?) {
        guard a.width == b.width, a.height == b.height else { return (Int.max, nil) }
        let mw = (a.width + Self.block - 1) / Self.block, mh = (a.height + Self.block - 1) / Self.block
        let mask = pool.make(mw, mh, .r8Unorm)
        counter.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else {
            pool.recycle(mask); return (Int.max, nil)
        }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(a, index: 0)
        enc.setTexture(b, index: 1)
        enc.setTexture(mask, index: 2)
        enc.setBuffer(counter, offset: 0, index: 0)
        let w = pipeline.threadExecutionWidth
        let tg = MTLSize(width: w, height: max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / w)), depth: 1)
        enc.dispatchThreads(MTLSize(width: mw, height: mh, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return (Int(counter.contents().load(as: UInt32.self)), mask)
    }

    func recycle(_ mask: MTLTexture) { pool.recycle(mask) }
}
