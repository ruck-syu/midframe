import Accelerate
import Foundation
import simd

/// Dominant-motion estimation by phase correlation on a few large tiles (CPU, vDSP FFTs).
///
/// Block matching at 1/8 resolution can't resolve scrolling text: lines blur into periodic
/// stripes, so a 37 px scroll looks like −3 px. Phase correlation over a large tile uses all the
/// fine detail at once (each line's words differ) and returns the true shift with sub-pixel
/// precision. The resulting vectors are offered to the block matcher and the warp as candidates;
/// they cover scrolling, camera pans and any motion that dominates a tile.
final class GlobalMotion {
    static let tileSize = 256          // in half-resolution pixels (covers 512×512 screen px)
    static let maxTiles = 5
    static let maxVectors = 4

    private typealias Peak = (v: SIMD2<Float>, strength: Float)
    private typealias RankedPeak = (v: SIMD2<Float>, bestStrength: Float, totalStrength: Float)
    private enum SpectrumState { case missing, flat, ready }

    private static let stationary = [SIMD2<Float>.zero]
    private let n = GlobalMotion.tileSize
    private let log2n: vDSP_Length
    private let setup: FFTSetup?
    private let window: [Float]
    private let lock = NSLock()
    private let spatial: UnsafeMutablePointer<Float>
    private let magnitudes: UnsafeMutablePointer<Float>
    private let crossPower: DSPSplitComplex
    private let fftScratch: DSPSplitComplex
    private var incoming: DSPSplitComplex
    private var cached: [DSPSplitComplex]
    private var states = [SpectrumState](repeating: .missing, count: maxTiles)
    private var cachedID: UInt64?
    private var peaks = [RankedPeak](repeating: (.zero, 0, 0), count: maxTiles)

    private static func makeSpectrum(count: Int) -> DSPSplitComplex {
        DSPSplitComplex(realp: .allocate(capacity: count), imagp: .allocate(capacity: count))
    }

    init() {
        log2n = vDSP_Length(log2(Double(GlobalMotion.tileSize)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        let packedCount = n * n / 2
        spatial = .allocate(capacity: n * n)
        magnitudes = .allocate(capacity: packedCount)
        crossPower = Self.makeSpectrum(count: packedCount)
        fftScratch = Self.makeSpectrum(count: n)
        incoming = Self.makeSpectrum(count: packedCount)
        cached = (0..<Self.maxTiles).map { _ in Self.makeSpectrum(count: packedCount) }
        // Separable Hann window, to suppress the tile-edge discontinuity in the FFT.
        var w1 = [Float](repeating: 0, count: n)
        vDSP_hann_window(&w1, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var w = [Float](repeating: 0, count: n * n)
        for y in 0..<n { for x in 0..<n { w[y * n + x] = w1[y] * w1[x] } }
        window = w
    }

    deinit {
        if let setup { vDSP_destroy_fftsetup(setup) }
        spatial.deallocate()
        magnitudes.deallocate()
        for spectrum in cached + [incoming, crossPower, fftScratch] {
            spectrum.realp.deallocate()
            spectrum.imagp.deallocate()
        }
    }

    /// Tile origins (half-res px) for a frame of the given full-res size.
    static func tileOrigins(width: Int, height: Int) -> [SIMD2<Int32>] {
        let w2 = width / 2, h2 = height / 2
        guard w2 >= tileSize, h2 >= tileSize else { return [] }
        let fx: [Double] = [0.5, 0.25, 0.75, 0.25, 0.75], fy: [Double] = [0.5, 0.25, 0.25, 0.75, 0.75]
        var out: [SIMD2<Int32>] = []
        for i in 0..<maxTiles {
            let cx = Int(Double(w2) * fx[i]) - tileSize / 2, cy = Int(Double(h2) * fy[i]) - tileSize / 2
            let origin = SIMD2(Int32(min(max(cx, 0), w2 - tileSize)), Int32(min(max(cy, 0), h2 - tileSize)))
            if !out.contains(origin) { out.append(origin) }
        }
        return out
    }

    /// Motion A→B (full-res px) for each tile whose correlation peak is confident, deduplicated.
    func estimate(tilesA: UnsafePointer<Float>, tilesB: UnsafePointer<Float>, count: Int,
                  tileSetIDA: UInt64? = nil, tileSetIDB: UInt64? = nil) -> [SIMD2<Float>] {
        precondition(count >= 0 && count <= Self.maxTiles)
        guard setup != nil else { return [] }
        lock.lock(); defer { lock.unlock() }
        let reuse = tileSetIDA != nil && tileSetIDA == cachedID
        var found = 0
        for k in 0..<count {
            guard let r = estimateTile(tilesA + k * n * n, tilesB + k * n * n, index: k, reuse: reuse) else { continue }
            if let i = (0..<found).first(where: { simd_length(peaks[$0].v - r.v) < 1.0 }) {
                peaks[i].totalStrength += r.strength
                if r.strength > peaks[i].bestStrength {
                    peaks[i].v = r.v
                    peaks[i].bestStrength = r.strength
                }
            } else {
                peaks[found] = (r.v, r.strength, r.strength)
                found += 1
            }
        }
        for k in count..<Self.maxTiles { states[k] = .missing }
        cachedID = tileSetIDB
        if found == 0 { return [] }
        if found == 1 && peaks[0].v == .zero { return Self.stationary }

        // Stable insertion sort by accumulated multi-tile support so the area-dominant background
        // stays at index 0 even if a single static foreground/HUD tile has a sharper individual peak.
        for i in 1..<found {
            let peak = peaks[i]
            var j = i
            while j > 0 && peak.totalStrength > peaks[j - 1].totalStrength {
                peaks[j] = peaks[j - 1]
                j -= 1
            }
            peaks[j] = peak
        }
        return (0..<min(found, Self.maxVectors)).map { peaks[$0].v }
    }

    private func estimateTile(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, index: Int, reuse: Bool) -> Peak? {
        let count = vDSP_Length(n * n)
        var previous = cached[index]
        var previousState = reuse ? states[index] : .missing
        vDSP_vsub(a, 1, b, 1, spatial, 1, count)
        var maxDiff: Float = 0
        vDSP_maxmgv(spatial, 1, &maxDiff, count)
        if maxDiff < 2.0 / 255.0 {
            // On smooth tiles, pans below ~0.15 px can snap to (0, 0), well below the
            // 0.5 px dominant-motion threshold.
            // A cached spectrum can carry forward if B's samples are identical. Otherwise
            // compute B lazily if this tile moves next time.
            states[index] = maxDiff == 0 ? previousState : .missing
            if previousState == .missing {
                previousState = statistics(a).sd > 0.01 ? .ready : .flat
            }
            // A textured static tile used to produce a confident zero-motion peak.
            return previousState == .ready && (maxDiff == 0 || statistics(b).sd > 0.01) ? (.zero, 1) : nil
        }

        if previousState == .missing { previousState = forward(a, into: previous) }
        guard previousState == .ready else {
            states[index] = .missing
            return nil
        }
        var current = incoming
        states[index] = forward(b, into: current)
        guard states[index] == .ready else { return nil }
        cached[index] = current
        incoming = previous

        // The regular bins are contiguous except for column zero. Process the full buffer first,
        // then overwrite that column using its two vertically packed spectra.
        let stride = n / 2
        var power = crossPower
        normalizePower(&previous, &current, into: &power, stride: 1, count: vDSP_Length(n * stride))
        normalizeColumn(previous.realp, current.realp, into: power.realp, stride: stride)
        normalizeColumn(previous.imagp, current.imagp, into: power.imagp, stride: stride)
        transform(power, direction: FFTDirection(kFFTDirection_Inverse))

        return peak(in: power)
    }

    private func normalizeColumn(_ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>,
                                 into c: UnsafeMutablePointer<Float>, stride: Int) {
        // Rows zero and one hold independent real DC and vertical Nyquist values.
        for row in 0..<2 {
            let i = row * stride
            let product = a[i] * b[i]
            c[i] = product / max(abs(product), 4e-9)
        }
        // Subsequent row pairs hold the real and imaginary parts of each vertical frequency.
        var aColumn = DSPSplitComplex(realp: a + 2 * stride, imagp: a + 3 * stride)
        var bColumn = DSPSplitComplex(realp: b + 2 * stride, imagp: b + 3 * stride)
        var cColumn = DSPSplitComplex(realp: c + 2 * stride, imagp: c + 3 * stride)
        normalizePower(&aColumn, &bColumn, into: &cColumn, stride: 2 * stride, count: vDSP_Length(n / 2 - 1))
    }

    private func normalizePower(_ a: inout DSPSplitComplex, _ b: inout DSPSplitComplex,
                                into c: inout DSPSplitComplex, stride: Int, count: vDSP_Length) {
        // B · conj(A). Each real forward transform is scaled by two, so scale the floor by four.
        vDSP_zvmul(&a, stride, &b, stride, &c, stride, count, -1)
        vDSP_zvabs(&c, stride, magnitudes, 1, count)
        var floor: Float = 4e-9
        vDSP_vthr(magnitudes, 1, &floor, magnitudes, 1, count)
        vDSP_vdiv(magnitudes, 1, c.realp, stride, c.realp, stride, count)
        vDSP_vdiv(magnitudes, 1, c.imagp, stride, c.imagp, stride, count)
    }

    static func validatePeak(dx: Float, dy: Float, strength: Float) -> (v: SIMD2<Float>, strength: Float)? {
        guard strength.isFinite, dx.isFinite, dy.isFinite, strength > 0.06 else { return nil }
        return (SIMD2(dx * 2, dy * 2), strength)
    }

    private func peak(in power: DSPSplitComplex) -> Peak? {
        var packed = power
        // The inverse packs even/odd spatial samples into real/imag and has the same scale as zip.
        spatial.withMemoryRebound(to: DSPComplex.self, capacity: n * n / 2) {
            vDSP_ztoc(&packed, 1, $0, 2, vDSP_Length(n * n / 2))
        }

        // Peak and its sub-pixel position (parabolic fit along each axis, with wrap-around).
        var maxV: Float = 0
        var maxI: vDSP_Length = 0
        vDSP_maxvi(spatial, 1, &maxV, &maxI, vDSP_Length(n * n))
        let strength = maxV / Float(n * n)
        guard strength.isFinite, strength > 0.06, Int(maxI) < n * n else { return nil }
        let px = Int(maxI) % n, py = Int(maxI) / n
        func at(_ x: Int, _ y: Int) -> Float { spatial[((y + n) % n) * n + (x + n) % n] }
        func sub(_ l: Float, _ c: Float, _ r: Float) -> Float {
            let d = l - 2 * c + r
            guard d.isFinite, abs(d) >= 1e-9 else { return 0 }
            let offset = 0.5 * (l - r) / d
            return offset.isFinite ? max(-0.5, min(0.5, offset)) : 0
        }
        var dx = Float(px) + sub(at(px - 1, py), maxV, at(px + 1, py))
        var dy = Float(py) + sub(at(px, py - 1), maxV, at(px, py + 1))
        if dx > Float(n / 2) { dx -= Float(n) }
        if dy > Float(n / 2) { dy -= Float(n) }
        return Self.validatePeak(dx: dx, dy: dy, strength: strength)          // half-res → full-res px
    }

    private func statistics(_ src: UnsafePointer<Float>) -> (mean: Float, sd: Float) {
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(src, 1, nil, 1, &mean, &sd, vDSP_Length(n * n))
        return (mean, sd)
    }

    private func forward(_ src: UnsafePointer<Float>, into spectrum: DSPSplitComplex) -> SpectrumState {
        let (mean, sd) = statistics(src)
        guard sd > 0.01 else { return .flat }
        let count = vDSP_Length(n * n)
        var negMean = -mean
        vDSP_vsadd(src, 1, &negMean, spatial, 1, count)
        vDSP_vmul(spatial, 1, window, 1, spatial, 1, count)
        var packed = spectrum
        spatial.withMemoryRebound(to: DSPComplex.self, capacity: n * n / 2) {
            vDSP_ctoz($0, 2, &packed, 1, count / 2)
        }
        transform(packed, direction: FFTDirection(kFFTDirection_Forward))
        return .ready
    }

    private func transform(_ spectrum: DSPSplitComplex, direction: FFTDirection) {
        guard let setup else { return }
        var spectrum = spectrum, scratch = fftScratch
        vDSP_fft2d_zript(setup, &spectrum, 1, 0, &scratch, log2n, log2n, direction)
    }
}
