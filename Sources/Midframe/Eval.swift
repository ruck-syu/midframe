import CoreText
import CoreVideo
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// `midframe eval`: both engines on real footage, through the same code path as a live session.
///
/// Input is a triplet folder made by `ml/midframe_ml/prepare.py` (frames a, b, c; b is the real
/// middle frame). For each triplet the engines generate the midpoint from a and c, and are scored
/// against b. Optionally writes side-by-side sheets: A | real middle | classic | neural.
enum Eval {
    struct Options {
        var dir = URL(fileURLWithPath: ".")
        var split = "val"
        var limit = 200
        var content: ContentType? = nil
        var out: URL? = nil
        var sheets = 12
    }

    static let usage = """
    midframe eval <triplet-dir> [--split val|train|all] [--limit N] [--content anime|games|video]
                                [--out <dir>] [--sheets N]
      Scores the classic and neural engines on real frame triplets (see ml/scripts/compare_clip.sh).
    """

    static func parse(_ args: [String]) -> Options? {
        var o = Options()
        var it = args.makeIterator()
        var dir: String?
        while let a = it.next() {
            switch a {
            case "--split": o.split = it.next() ?? "val"
            case "--limit": o.limit = Int(it.next() ?? "") ?? o.limit
            case "--content": o.content = ContentType(rawValue: it.next() ?? "")
            case "--out": o.out = it.next().map { URL(fileURLWithPath: $0) }
            case "--sheets": o.sheets = Int(it.next() ?? "") ?? o.sheets
            default: if a.hasPrefix("-") { return nil } else { dir = a }
            }
        }
        guard let dir else { return nil }
        o.dir = URL(fileURLWithPath: dir)
        return o
    }

    struct Row { let video: String; let content: String; let frames: [String] }

    static func run(_ o: Options) throws -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        let manifest = try String(contentsOf: o.dir.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
        var rows: [Row] = manifest.split(separator: "\n").compactMap { line in
            guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let frames = j["frames"] as? [String], frames.count == 3 else { return nil }
            if o.split != "all", (j["split"] as? String) != o.split { return nil }
            return Row(video: j["video"] as? String ?? "?", content: j["content"] as? String ?? "video", frames: frames)
        }
        guard !rows.isEmpty else { throw FGError("no triplets for split \(o.split) in \(o.dir.path)") }
        if rows.count > o.limit {   // evenly spaced sample
            let step = Double(rows.count) / Double(o.limit)
            rows = (0..<o.limit).map { rows[Int(Double($0) * step)] }
        }

        let flow = try FlowEstimator(device: device)
        let neural = try NeuralFlow(device: device, content: o.content)
        let detector = try ChangeDetector(device: device, pool: flow.pool)
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.neuralForAnime = neural.specialization == "anime"
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw FGError("no texture cache") }
        if let out = o.out { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }

        struct Score { var classic = 0.0, neural = 0.0, fade = 0.0, n = 0, wins = 0 }
        var byGroup: [String: Score] = [:]
        var results: [(gain: Double, row: Row, images: [[UInt8]], w: Int, h: Int, p: (Double, Double))] = []
        print("\(rows.count) triplets from \(o.dir.path) (split \(o.split)); model \(neural.modelURL.lastPathComponent)")

        for (k, row) in rows.enumerated() {
            let px = try row.frames.map { try loadBGRA(o.dir.appendingPathComponent($0)) }
            let (w, h) = (px[0].w, px[0].h)
            guard px.allSatisfy({ $0.w == w && $0.h == h }) else { continue }
            let a = try frame(device, cache, px[0].data, w, h, index: 1)
            let c = try frame(device, cache, px[2].data, w, h, index: 2)
            let auxA = flow.process(frame: a.tex, prev: nil).0
            let mask = detector.compare(a.tex, c.tex).mask
            let auxC = flow.process(frame: c.tex, prev: auxA, changeMask: mask).0
            auxA.small = neural.shrink(a.tex)
            auxC.small = neural.shrink(c.tex)
            if let sa = auxA.small, let sc = auxC.small { auxC.neural = try neural.infer(sa, sc); auxC.neuralOwner = neural }
            let fa = CapturedFrame(index: 1, pixelBuffer: a.pb, cvTexture: a.cv, texture: a.tex, displayTime: 0, arrivalTime: 0, aux: auxA)
            let fc = CapturedFrame(index: 2, pixelBuffer: c.pb, cvTexture: c.cv, texture: c.tex, displayTime: 1, arrivalTime: 0, aux: auxC)
            guard let field = auxC.flowFromPrev else { continue }
            renderer.content = o.content ?? ContentType(rawValue: row.content == "animation" ? "video" : row.content) ?? .video
            renderer.engine = .classic
            let gc = render(device, renderer, .interpolate(fa, fc, flow: field, t: 0.5), w, h)
            renderer.engine = .neural
            let gn = render(device, renderer, .interpolate(fa, fc, flow: field, t: 0.5), w, h)
            let fade = zip(px[0].data, px[2].data).map { UInt8((Int($0) + Int($1) + 1) / 2) }
            let gt = px[1].data
            let pc = psnr(gc, gt), pn = psnr(gn, gt), pf = psnr(fade, gt)
            for key in [row.video, "all"] {
                var s = byGroup[key] ?? Score()
                s.classic += pc; s.neural += pn; s.fade += pf; s.n += 1; s.wins += pn > pc ? 1 : 0
                byGroup[key] = s
            }
            if o.out != nil { results.append((pn - pc, row, [px[0].data, gt, gc, gn], w, h, (pc, pn))) }
            if (k + 1) % 25 == 0 { print("  \(k + 1)/\(rows.count)"); fflush(stdout) }
        }

        print("\nPSNR dB vs the real middle frame (higher is better)")
        print("  group                  n    classic   neural   crossfade   neural better")
        for key in byGroup.keys.sorted(by: { $0 == "all" ? false : ($1 == "all" ? true : $0 < $1) }) {
            let s = byGroup[key]!
            let n = Double(s.n)
            print(String(format: "  %@ %5d   %7.2f  %7.2f    %7.2f      %3.0f%%", key.padding(toLength: 18, withPad: " ", startingAt: 0), s.n,
                         s.classic / n, s.neural / n, s.fade / n, Double(s.wins) / n * 100))
        }

        if let out = o.out, !results.isEmpty {
            results.sort { $0.gain < $1.gain }
            let half = max(1, o.sheets / 2)
            let picks = Array(results.prefix(half)) + Array(results.suffix(half)).reversed()
            for (i, r) in picks.enumerated() {
                let tag = i < half ? "neural_worse" : "neural_better"
                let name = String(format: "%@_%02d_%@_%@.png", tag, i % half, r.row.video,
                                  (r.row.frames[0] as NSString).lastPathComponent.replacingOccurrences(of: "_a.jpg", with: ""))
                writeSheet(r.images, r.w, r.h, labels: ["A", "real middle", String(format: "classic %.1f dB", r.p.0),
                                                        String(format: "neural %.1f dB", r.p.1)],
                           to: out.appendingPathComponent(name))
            }
            print("\nsheets (A | real middle | classic | neural) in \(out.path)")
        }
        return true
    }

    // MARK: Helpers

    static func loadBGRA(_ url: URL) throws -> (data: [UInt8], w: Int, h: Int) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw FGError("cannot read \(url.path)") }
        let w = img.width, h = img.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else { throw FGError("context") }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (data, w, h)
    }

    static func frame(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ px: [UInt8], _ w: Int, _ h: Int,
                      index: Int) throws -> (pb: CVPixelBuffer, cv: CVMetalTexture, tex: MTLTexture) {
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { throw FGError("pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        let dst = CVPixelBufferGetBaseAddress(pb)!, rb = CVPixelBufferGetBytesPerRow(pb)
        px.withUnsafeBytes { s in for y in 0..<h { memcpy(dst + y * rb, s.baseAddress! + y * w * 4, w * 4) } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard let cv, let tex = CVMetalTextureGetTexture(cv) else { throw FGError("texture") }
        return (pb, cv, tex)
    }

    static func render(_ device: MTLDevice, _ renderer: Renderer, _ job: Renderer.Job, _ w: Int, _ h: Int) -> [UInt8] {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let target = device.makeTexture(descriptor: d)!
        let cmd = renderer.makeCommandBuffer()!
        renderer.encode(job, into: target, cmd: cmd)
        cmd.commit(); cmd.waitUntilCompleted()
        var out = [UInt8](repeating: 0, count: w * h * 4)
        target.getBytes(&out, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return out
    }

    static func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var se = 0.0
        for i in stride(from: 0, to: a.count, by: 4) {
            for c in 0..<3 { let d = Double(a[i + c]) - Double(b[i + c]); se += d * d }
        }
        let mse = se / Double(a.count / 4 * 3)
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    /// 2×2 sheet of BGRA images with labels.
    static func writeSheet(_ ims: [[UInt8]], _ w: Int, _ h: Int, labels: [String], to url: URL) {
        let W = w * 2, H = h * 2
        var sheet = [UInt8](repeating: 0, count: W * H * 4)
        for (k, im) in ims.enumerated() {
            let ox = (k % 2) * w, oy = (k / 2) * h
            for y in 0..<h {
                sheet.withUnsafeMutableBytes { d in
                    im.withUnsafeBytes { s in
                        memcpy(d.baseAddress! + ((oy + y) * W + ox) * 4, s.baseAddress! + y * w * 4, w * 4)
                    }
                }
            }
        }
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = CGContext(data: &sheet, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)!
        // Labels (CoreGraphics origin is bottom-left).
        let attrs: [NSAttributedString.Key: Any] = [.font: CTFontCreateWithName("Menlo-Bold" as CFString, 18, nil),
                                                    .foregroundColor: CGColor(red: 1, green: 1, blue: 0, alpha: 1)]
        for (k, label) in labels.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
            ctx.textPosition = CGPoint(x: (k % 2) * w + 10, y: H - (k / 2) * h - 28)
            CTLineDraw(line, ctx)
        }
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
