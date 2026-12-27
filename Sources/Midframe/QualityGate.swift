import Foundation
import Metal

/// Measures frame-level motion confidence and luma shifts on the level-0 flow grid.
final class QualityGate {
    struct Assessment {
        let shouldGate: Bool
        let isFadeOrFlash: Bool
        let meanLumaDelta: Float
        let lowConfidenceFraction: Float
    }

    struct Hysteresis {
        private(set) var isGated = false
        private var cleanPairs = 0

        mutating func update(rawGate: Bool, releaseAfter: Int = 2) -> Bool {
            if rawGate {
                isGated = true
                cleanPairs = 0
            } else if isGated {
                cleanPairs += 1
                if cleanPairs >= releaseAfter { reset() }
            }
            return isGated
        }

        mutating func reset() {
            self = Hysteresis()
        }
    }

    private struct Params {
        var lumaTolerance: Float
        var hasNeuralFlow: UInt32
        var hasChangeMask: UInt32
    }

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let counters: MTLBuffer
    private let lock = NSLock()
    private var hysteresis = Hysteresis()
    private var recoveringFromHardFlash = false

    init(device: MTLDevice, queue: MTLCommandQueue? = nil) throws {
        guard let queue = queue ?? device.makeCommandQueue() else {
            throw FGError("no Metal command queue for quality gate")
        }
        self.queue = queue
        pipeline = try makeQualityPipeline(device, "fg_quality_gate")
        guard let counters = device.makeBuffer(length: MemoryLayout<SIMD4<UInt32>>.size,
                                               options: .storageModeShared) else {
            throw FGError("no Metal buffer for quality gate")
        }
        self.counters = counters
    }

    func reset() {
        lock.withLock {
            hysteresis.reset()
            recoveringFromHardFlash = false
        }
    }

    func evaluate(prevLuma: MTLTexture, curLuma: MTLTexture, flowA: MTLTexture, flowB: MTLTexture,
                  neuralFlow: MTLTexture?, changeMask: MTLTexture?, changedFraction: Double,
                  hasDominantMotion: Bool, content: ContentType) -> Assessment {
        // Every requested gate evaluation produces an assessment, including on GPU failure.
        evaluateAndTrackHUD(hudTracker: nil, prevLuma: prevLuma, curLuma: curLuma, flowA: flowA, flowB: flowB,
                            neuralFlow: neuralFlow, changeMask: changeMask, changedFraction: changedFraction,
                            hasDominantMotion: hasDominantMotion, content: content, evaluateGate: true).assessment!
    }

    /// Runs both passes on the gate's queue. On cuts, omit the classic flow and set `evaluateGate` to false.
    /// The caller owns any returned HUD mask and returns it to the tracker's pool.
    func evaluateAndTrackHUD(hudTracker: HUDMaskTracker?, prevLuma: MTLTexture, curLuma: MTLTexture,
                             flowA: MTLTexture?, flowB: MTLTexture?, neuralFlow: MTLTexture?,
                             changeMask: MTLTexture?, changedFraction: Double, hasDominantMotion: Bool,
                             content: ContentType, evaluateGate: Bool) -> (assessment: Assessment?, hudMask: MTLTexture?) {
        lock.withLock {
            // Fused calls always acquire the gate lock before the tracker lock.
            hudTracker?.lock.lock()
            defer { hudTracker?.lock.unlock() }

            var commandBuffer: MTLCommandBuffer?
            func getCommandBuffer() -> MTLCommandBuffer? {
                if commandBuffer == nil { commandBuffer = queue.makeCommandBuffer() }
                return commandBuffer
            }

            var measured = false
            if evaluateGate, let flowA, let flowB {
                measured = encodeMeasurement(prevLuma: prevLuma, curLuma: curLuma, flowA: flowA, flowB: flowB,
                                             neuralFlow: neuralFlow, changeMask: changeMask,
                                             lumaTolerance: content == .video ? 0.10 : 0.08 * content.matchTolerance,
                                             on: getCommandBuffer)
            }
            let hudUpdate = hudTracker?.encodeUpdate(prevLuma: prevLuma, curLuma: curLuma, changeMask: changeMask,
                                                     changedFraction: changedFraction,
                                                     hasDominantMotion: hasDominantMotion, on: getCommandBuffer)
            var completed = false
            if let commandBuffer, measured || hudUpdate != nil {
                completed = completeQualityCommands(commandBuffer)
            }
            let sums = measured && completed ? counters.contents().load(as: SIMD4<UInt32>.self) : nil
            let assessment = evaluateGate ? assess(sums, on: prevLuma, changedFraction: changedFraction,
                                                   hasDominantMotion: hasDominantMotion, content: content) : nil
            let hudMask = hudUpdate.flatMap { hudTracker?.finishUpdate($0, completed: completed) }
            return (assessment, hudMask)
        }
    }

    private func assess(_ sums: SIMD4<UInt32>?, on grid: MTLTexture, changedFraction: Double,
                        hasDominantMotion: Bool, content: ContentType) -> Assessment {
        guard let sums else {
            // A failed measurement interrupts a clean streak and preserves the current gate.
            let shouldGate = hysteresis.update(rawGate: hysteresis.isGated)
            return Assessment(shouldGate: shouldGate, isFadeOrFlash: false, meanLumaDelta: 0,
                              lowConfidenceFraction: 0)
        }
        let blockCount = grid.width * grid.height
        let lumaDelta = blockCount > 0 ? Float(abs(Int64(sums.y) - Int64(sums.x))) / (1024 * Float(blockCount)) : 0
        let fraction = sums.z > 0 ? Float(sums.w) / Float(sums.z) : 0
        let isGame = content == .games
        let hardFlash = lumaDelta > (isGame ? 0.28 : 0.25)
        let fadeOrFlash = hardFlash
            || (lumaDelta > (isGame ? 0.18 : 0.14) && (!hasDominantMotion || fraction > 0.20))
        let confidenceThreshold: Float = isGame ? (changedFraction > 0.70 && !hasDominantMotion ? 0.40 : 0.55) : 0.45
        let lowConfidence = sums.z >= 32 && fraction > confidenceThreshold
        // A hard flash retains the two-pair recovery even when the next pair is clean.
        if hardFlash { recoveringFromHardFlash = true }
        let releaseAfter = isGame && !recoveringFromHardFlash ? 1 : 2
        let shouldGate = hysteresis.update(rawGate: lowConfidence || fadeOrFlash, releaseAfter: releaseAfter)
        if !shouldGate { recoveringFromHardFlash = false }
        return Assessment(shouldGate: shouldGate, isFadeOrFlash: fadeOrFlash, meanLumaDelta: lumaDelta,
                          lowConfidenceFraction: fraction)
    }

    private func encodeMeasurement(prevLuma: MTLTexture, curLuma: MTLTexture, flowA: MTLTexture, flowB: MTLTexture,
                                   neuralFlow: MTLTexture?, changeMask: MTLTexture?, lumaTolerance: Float,
                                   on commandBuffer: () -> MTLCommandBuffer?) -> Bool {
        guard sameGrid(prevLuma, curLuma), sameGrid(prevLuma, flowA), sameGrid(prevLuma, flowB),
              changeMask.map({ sameGrid(prevLuma, $0) }) ?? true,
              let enc = commandBuffer()?.makeComputeCommandEncoder() else { return false }
        var params = Params(lumaTolerance: lumaTolerance, hasNeuralFlow: neuralFlow == nil ? 0 : 1,
                            hasChangeMask: changeMask == nil ? 0 : 1)
        counters.contents().storeBytes(of: SIMD4<UInt32>.zero, as: SIMD4<UInt32>.self)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(prevLuma, index: 0)
        enc.setTexture(curLuma, index: 1)
        enc.setTexture(flowA, index: 2)
        enc.setTexture(flowB, index: 3)
        enc.setTexture(neuralFlow ?? flowA, index: 4)
        enc.setTexture(changeMask ?? prevLuma, index: 5)
        enc.setBuffer(counters, offset: 0, index: 0)
        enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
        // Each SIMD group contributes one partial, reduced by the first SIMD group.
        dispatchQualityGrid(enc, pipeline, prevLuma, rows: min(gateReductionRows, pipeline.threadExecutionWidth))
        enc.endEncoding()
        return true
    }
}

/// Tracks screen-space overlays through consecutive pairs with dominant scene motion.
final class HUDMaskTracker {
    fileprivate struct PendingUpdate {
        let previous: MTLTexture
        let next: MTLTexture
        let mask: MTLTexture
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pool: TexturePool
    private let pipeline: MTLComputePipelineState
    fileprivate let lock = NSLock()
    private var streak: (previous: MTLTexture, next: MTLTexture)?
    private var hasPreviousStreak = false
    private var skippedFrames = 0

    init(device: MTLDevice, pool: TexturePool, queue: MTLCommandQueue? = nil) throws {
        guard let queue = queue ?? device.makeCommandQueue() else {
            throw FGError("no Metal command queue for HUD tracker")
        }
        self.device = device
        self.queue = queue
        self.pool = pool
        pipeline = try makeQualityPipeline(device, "fg_hud_track")
    }

    func reset() {
        lock.withLock {
            hasPreviousStreak = false
            skippedFrames = 0
        }
    }

    /// Returns a completed mask owned by the caller, which returns it to the pool.
    func update(prevLuma: MTLTexture, curLuma: MTLTexture, changeMask: MTLTexture?,
                changedFraction: Double, hasDominantMotion: Bool) -> MTLTexture? {
        lock.withLock {
            var commandBuffer: MTLCommandBuffer?
            let pending = encodeUpdate(prevLuma: prevLuma, curLuma: curLuma, changeMask: changeMask,
                                       changedFraction: changedFraction, hasDominantMotion: hasDominantMotion) {
                commandBuffer = queue.makeCommandBuffer()
                return commandBuffer
            }
            guard let pending, let commandBuffer else { return nil }
            return finishUpdate(pending, completed: completeQualityCommands(commandBuffer))
        }
    }

    // The caller holds the tracker lock through encoding, GPU completion, and finishUpdate.
    fileprivate func encodeUpdate(prevLuma: MTLTexture, curLuma: MTLTexture, changeMask: MTLTexture?,
                                  changedFraction: Double, hasDominantMotion: Bool,
                                  on commandBuffer: () -> MTLCommandBuffer?) -> PendingUpdate? {
        if let streak, !sameGrid(streak.previous, curLuma) {
            self.streak = nil
            hasPreviousStreak = false
            skippedFrames = 0
        }
        guard sameGrid(prevLuma, curLuma), changeMask.map({ sameGrid(curLuma, $0) }) ?? true else {
            hasPreviousStreak = false
            skippedFrames = 0
            return nil
        }
        guard hasDominantMotion, changedFraction > 0.20 else {
            skippedFrames = min(skippedFrames + 1, 16)
            if skippedFrames == 16 { hasPreviousStreak = false }
            return nil
        }
        let w = curLuma.width, h = curLuma.height
        if streak == nil {
            // Separate read and write textures keep the streak valid until a dispatch succeeds.
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
                                                               width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            if let previous = device.makeTexture(descriptor: desc), let next = device.makeTexture(descriptor: desc) {
                streak = (previous, next)
            }
        }
        guard let streak, let mask = pool.make(w, h, .r8Unorm),
              let enc = commandBuffer()?.makeComputeCommandEncoder() else { return nil }
        var flags = SIMD2<UInt32>(changeMask == nil ? 0 : 1, hasPreviousStreak ? 1 : 0)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(prevLuma, index: 0)
        enc.setTexture(curLuma, index: 1)
        enc.setTexture(changeMask ?? prevLuma, index: 2)
        enc.setTexture(streak.previous, index: 3)
        enc.setTexture(streak.next, index: 4)
        enc.setTexture(mask, index: 5)
        enc.setBytes(&flags, length: MemoryLayout<SIMD2<UInt32>>.size, index: 0)
        dispatchQualityGrid(enc, pipeline, curLuma)
        enc.endEncoding()
        return PendingUpdate(previous: streak.previous, next: streak.next, mask: mask)
    }

    fileprivate func finishUpdate(_ pending: PendingUpdate, completed: Bool) -> MTLTexture? {
        guard completed else {
            pool.recycle(pending.mask)
            return nil
        }
        streak = (pending.next, pending.previous)
        hasPreviousStreak = true
        skippedFrames = 0
        return pending.mask
    }
}

private func sameGrid(_ a: MTLTexture, _ b: MTLTexture) -> Bool {
    a.width == b.width && a.height == b.height
}

private let qualityLibraryLock = NSLock()
private var qualityLibraries: [ObjectIdentifier: MTLLibrary] = [:]

private func makeQualityPipeline(_ device: MTLDevice, _ name: String) throws -> MTLComputePipelineState {
    let library = try qualityLibraryLock.withLock {
        let id = ObjectIdentifier(device)
        if let library = qualityLibraries[id] { return library }
        let library = try device.makeLibrary(source: qualityShaderSource, options: nil)
        qualityLibraries[id] = library
        return library
    }
    guard let kernel = library.makeFunction(name: name) else { throw FGError("\(name) missing") }
    return try device.makeComputePipelineState(function: kernel)
}

private func completeQualityCommands(_ commandBuffer: MTLCommandBuffer) -> Bool {
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    return commandBuffer.status == .completed
}

private func dispatchQualityGrid(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState,
                                 _ grid: MTLTexture, rows: Int = 8) {
    let width = pipeline.threadExecutionWidth
    let height = min(rows, pipeline.maxTotalThreadsPerThreadgroup / width)
    encoder.dispatchThreads(MTLSize(width: grid.width, height: grid.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
}

private let gateReductionRows = 16
private let qualityShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct GateParams { float lumaTolerance; uint hasNeuralFlow; uint hasChangeMask; };

kernel void fg_quality_gate(texture2d<float, access::read> prev [[texture(0)]],
                            texture2d<float> cur [[texture(1)]],
                            texture2d<half, access::read> flowA [[texture(2)]],
                            texture2d<half> flowB [[texture(3)]],
                            texture2d<half> neural [[texture(4)]],
                            texture2d<half, access::read> change [[texture(5)]],
                            device atomic_uint* counters [[buffer(0)]],
                            constant GateParams& P [[buffer(1)]],
                            uint lane [[thread_index_in_simdgroup]],
                            uint group [[simdgroup_index_in_threadgroup]],
                            uint groupCount [[simdgroups_per_threadgroup]],
                            uint2 gid [[thread_position_in_grid]]) {
    // dispatchThreads covers exactly the grid. All threads must reach the barrier below.
    constexpr sampler linear(coord::normalized, filter::linear, address::clamp_to_edge);
    float a = prev.read(gid).r;
    float b = cur.read(gid).r;
    bool moving = P.hasChangeMask == 0 || change.read(gid).r > 0.0h;
    bool bad = false;
    if (moving) {
        float2 size = float2(prev.get_width(), prev.get_height());
        float2 p = float2(gid) + 0.5;
        // Both classic fields encode prev-to-cur motion in level-0 pixels.
        float2 fa = float2(flowA.read(gid).xy);
        float2 warped = (p + fa) / size;
        float2 fb = float2(flowB.sample(linear, warped).xy);
        if (length(fa - fb) > 6.0 + 0.15 * length(fa)
            && abs(a - cur.sample(linear, warped).r) > P.lumaTolerance) {
            bad = true;
            if (P.hasNeuralFlow != 0) {
                float4 n = float4(neural.sample(linear, p / size));
                float2 neuralScale = size / float2(neural.get_width() * 4, neural.get_height() * 4);
                bad = length((n.xy + n.zw) * neuralScale) > 1.5;
            }
        }
    }
    // Combine integer counts locally so only one lane per threadgroup updates device memory.
    threadgroup uint4 partials[\(gateReductionRows)];
    uint4 counts = uint4(uint(max(a, 0.0f) * 1024.0f), uint(max(b, 0.0f) * 1024.0f), uint(moving), uint(bad));
    uint4 partial = simd_sum(counts);
    if (simd_is_first()) partials[group] = partial;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (group != 0) return;
    uint4 total = simd_sum(lane < groupCount ? partials[lane] : uint4(0));
    if (simd_is_first()) {
        atomic_fetch_add_explicit(&counters[0], total.x, memory_order_relaxed);
        atomic_fetch_add_explicit(&counters[1], total.y, memory_order_relaxed);
        if (total.z != 0) atomic_fetch_add_explicit(&counters[2], total.z, memory_order_relaxed);
        if (total.w != 0) atomic_fetch_add_explicit(&counters[3], total.w, memory_order_relaxed);
    }
}

inline float laplacian(texture2d<float, access::read> luma, uint2 gid, uint2 limit, float center) {
    uint2 lo = max(gid, uint2(1)) - 1;
    uint2 hi = min(gid + 1, limit);
    return 4.0 * center - (luma.read(uint2(lo.x, gid.y)).r + luma.read(uint2(hi.x, gid.y)).r
                         + luma.read(uint2(gid.x, lo.y)).r + luma.read(uint2(gid.x, hi.y)).r);
}

kernel void fg_hud_track(texture2d<float, access::read> prev [[texture(0)]],
                          texture2d<float, access::read> cur [[texture(1)]],
                          texture2d<half, access::read> change [[texture(2)]],
                          texture2d<float, access::read> prevStreak [[texture(3)]],
                          texture2d<float, access::write> nextStreak [[texture(4)]],
                          texture2d<half, access::write> hud [[texture(5)]],
                          constant uint2& flags [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint outWidth = prev.get_width(), outHeight = prev.get_height();
    if (gid.x >= outWidth || gid.y >= outHeight) return;
    float a = prev.read(gid).r;
    float b = cur.read(gid).r;
    bool consistent = flags.x != 0 ? change.read(gid).r == 0.0h : abs(a - b) < 0.01;
    if (!consistent) {
        uint2 limit = uint2(prev.get_width() - 1, prev.get_height() - 1);
        float edgeA = laplacian(prev, gid, limit, a);
        float edgeB = laplacian(cur, gid, limit, b);
        float magA = abs(edgeA), magB = abs(edgeB);
        consistent = magA > 0.025 && magB > 0.025 && sign(edgeA) == sign(edgeB)
            && abs(edgeA - edgeB) < 0.35 * max(magA, magB);
    }
    float streak = 0.0;
    if (consistent) {
        // Recover the sixteenth from the quantized r8Unorm value before incrementing.
        float steps = flags.y != 0 ? round(prevStreak.read(gid).r * 16.0) : 0.0;
        streak = min(steps + 1.0, 16.0) / 16.0;
    }
    nextStreak.write(float4(streak), gid);
    hud.write(half4(streak >= 8.0 / 16.0 ? 1.0h : 0.0h), gid);
}
"""
