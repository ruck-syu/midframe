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

    private let n = GlobalMotion.tileSize
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let window: [Float]

    init() {
        log2n = vDSP_Length(log2(Double(GlobalMotion.tileSize)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        // Separable Hann window, to suppress the tile-edge discontinuity in the FFT.
        var w1 = [Float](repeating: 0, count: n)
        vDSP_hann_window(&w1, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var w = [Float](repeating: 0, count: n * n)
        for y in 0..<n { for x in 0..<n { w[y * n + x] = w1[y] * w1[x] } }
        window = w
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Tile origins (half-res px) for a frame of the given full-res size.
    static func tileOrigins(width: Int, height: Int) -> [SIMD2<Int32>] {
        let w2 = width / 2, h2 = height / 2
        guard w2 >= tileSize, h2 >= tileSize else { return [] }
        let fx: [Double] = [0.5, 0.25, 0.75, 0.25, 0.75], fy: [Double] = [0.5, 0.25, 0.25, 0.75, 0.75]
        var out: [SIMD2<Int32>] = []
        for i in 0..<maxTiles {
            let cx = Int(Double(w2) * fx[i]) - tileSize / 2, cy = Int(Double(h2) * fy[i]) - tileSize / 2
            out.append(SIMD2(Int32(min(max(cx, 0), w2 - tileSize)), Int32(min(max(cy, 0), h2 - tileSize))))
        }
        return out
    }

    /// Motion A→B (full-res px) for each tile whose correlation peak is confident, deduplicated.
    func estimate(tilesA: UnsafePointer<Float>, tilesB: UnsafePointer<Float>, count: Int) -> [SIMD2<Float>] {
        var found: [(v: SIMD2<Float>, strength: Float)] = []
        for k in 0..<count {
            guard let r = correlate(tilesA + k * n * n, tilesB + k * n * n) else { continue }
            if let i = found.firstIndex(where: { simd_length($0.v - r.v) < 1.0 }) {
                if r.strength > found[i].strength { found[i] = r }
            } else {
                found.append(r)
            }
        }
        return found.sorted { $0.strength > $1.strength }.prefix(Self.maxVectors).map(\.v)
    }

    private func correlate(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>) -> (v: SIMD2<Float>, strength: Float)? {
        let count = n * n
        guard var ar = prepare(a), var br = prepare(b) else { return nil }   // flat tile
        var ai = [Float](repeating: 0, count: count), bi = [Float](repeating: 0, count: count)
        ar.withUnsafeMutableBufferPointer { arp in ai.withUnsafeMutableBufferPointer { aip in
        br.withUnsafeMutableBufferPointer { brp in bi.withUnsafeMutableBufferPointer { bip in
            var sa = DSPSplitComplex(realp: arp.baseAddress!, imagp: aip.baseAddress!)
            var sb = DSPSplitComplex(realp: brp.baseAddress!, imagp: bip.baseAddress!)
            vDSP_fft2d_zip(setup, &sa, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))
            vDSP_fft2d_zip(setup, &sb, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))
            // Normalised cross-power spectrum  FB · conj(FA) / |…|  → its inverse peaks at the motion.
            for i in 0..<count {
                let re = brp[i] * arp[i] + bip[i] * aip[i]
                let im = bip[i] * arp[i] - brp[i] * aip[i]
                let mag = max(sqrtf(re * re + im * im), 1e-9)
                arp[i] = re / mag; aip[i] = im / mag
            }
            vDSP_fft2d_zip(setup, &sa, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Inverse))
        } } } }

        // Peak and its sub-pixel position (parabolic fit along each axis, with wrap-around).
        var maxV: Float = 0
        var maxI: vDSP_Length = 0
        vDSP_maxvi(ar, 1, &maxV, &maxI, vDSP_Length(count))
        let strength = maxV / Float(count)
        guard strength > 0.06 else { return nil }
        let px = Int(maxI) % n, py = Int(maxI) / n
        func at(_ x: Int, _ y: Int) -> Float { ar[((y + n) % n) * n + (x + n) % n] }
        func sub(_ l: Float, _ c: Float, _ r: Float) -> Float {
            let d = l - 2 * c + r
            return abs(d) < 1e-9 ? 0 : max(-0.5, min(0.5, 0.5 * (l - r) / d))
        }
        var dx = Float(px) + sub(at(px - 1, py), maxV, at(px + 1, py))
        var dy = Float(py) + sub(at(px, py - 1), maxV, at(px, py + 1))
        if dx > Float(n / 2) { dx -= Float(n) }
        if dy > Float(n / 2) { dy -= Float(n) }
        return (SIMD2(dx * 2, dy * 2), strength)          // half-res → full-res px
    }

    /// Mean-removed, windowed copy; nil if the tile is essentially flat.
    private func prepare(_ src: UnsafePointer<Float>) -> [Float]? {
        let count = n * n
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(src, 1, nil, 1, &mean, &sd, vDSP_Length(count))
        guard sd > 0.01 else { return nil }
        var out = [Float](repeating: 0, count: count)
        var negMean = -mean
        vDSP_vsadd(src, 1, &negMean, &out, 1, vDSP_Length(count))
        vDSP_vmul(out, 1, window, 1, &out, 1, vDSP_Length(count))
        return out
    }
}
