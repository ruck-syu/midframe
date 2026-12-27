import CoreText
import CoreVideo
import Foundation
import ImageIO
import Metal
import os
import UniformTypeIdentifiers

/// `midframe eval`: both engines on real footage, through the same code path as a live session.
///
/// Input is a triplet folder made by `ml/midframe_ml/prepare.py` (frames a, b, c; b is the real
/// middle frame). For each triplet the engines interpolate from a and c at b's time, and are scored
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

    struct ReplayOptions {
        let dir: URL
        var content: ContentType?
        var engine: Engine?
        var t: Float?
        var out: URL?
    }

    private struct ReplayMetadata: Decodable {
        let t: Float?
        let content: String?
        let engine: String?
    }

    static let usage = """
    midframe eval <triplet-dir> [--split val|train|all] [--limit N] [--content anime|games|video]
                                [--out <dir>] [--sheets N]
      Scores the classic and neural engines on real frame triplets (see ml/scripts/compare_clip.sh).
    """

    static let replayUsage = """
    midframe replay <dir> [--content anime|games|video] [--engine neural|classic] [--t 0.5] [--out <dir>]
      Replays A.png and B.png; --engine selects the diagnostic views. Both engines are rendered.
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

    static func parseReplay(_ args: [String]) -> ReplayOptions? {
        var it = args.makeIterator()
        guard let dir = it.next(), !dir.isEmpty, !dir.hasPrefix("-") else { return nil }
        var o = ReplayOptions(dir: URL(fileURLWithPath: dir))
        while let flag = it.next() {
            guard let value = it.next(), !value.isEmpty, !value.hasPrefix("--") else { return nil }
            switch flag {
            case "--content":
                guard let content = ContentType(rawValue: value) else { return nil }
                o.content = content
            case "--engine":
                guard let engine = Engine(rawValue: value) else { return nil }
                o.engine = engine
            case "--t":
                guard let t = Float(value), (0...1).contains(t) else { return nil }
                o.t = t
            case "--out": o.out = URL(fileURLWithPath: value)
            default: return nil
            }
        }
        return o
    }

    struct Row: Decodable {
        let video: String
        let content: String
        let split: String?
        let frames: [String]
        let t: Double?

        private enum CodingKeys: String, CodingKey {
            case video, content, split, frames, t
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            video = (try? values.decode(String.self, forKey: .video)) ?? "?"
            content = (try? values.decode(String.self, forKey: .content)) ?? "video"
            split = try? values.decode(String.self, forKey: .split)
            frames = try values.decode([String].self, forKey: .frames)
            t = try? values.decode(Double.self, forKey: .t)
        }
    }

    static func manifestRows(_ manifest: String, options o: Options) throws -> [Row] {
        // Cut only at standalone LF, since String.split(separator: "\n") treats CRLF
        // as a single, different character. Each worker gets complete JSON lines.
        let bytes = manifest.utf8
        var chunks: [Substring] = []
        var start = bytes.startIndex
        while let probe = bytes.index(start, offsetBy: 128 * 1024, limitedBy: bytes.endIndex),
              let lf = bytes[probe...].indices.first(where: {
                  bytes[$0] == 0x0A && bytes[bytes.index(before: $0)] != 0x0D
              }) {
            let end = bytes.index(after: lf)
            chunks.append(manifest[start..<end])
            start = end
        }
        chunks.append(manifest[start...])

        let results = OSAllocatedUnfairLock(initialState: [[Row]](repeating: [], count: chunks.count))
        DispatchQueue.concurrentPerform(iterations: chunks.count) { [chunks, split = o.split] index in
            let decoder = JSONDecoder()
            let chunk = chunks[index]
            let lines = chunk.utf8.contains(0x0D)
                ? chunk.split(separator: "\n").map(\.utf8)
                : chunk.utf8.split(separator: 0x0A)
            let rows: [Row] = lines.compactMap { line in
                guard let row = try? decoder.decode(Row.self, from: Data(line)),
                      row.frames.count == 3, split == "all" || row.split == split else { return nil }
                return row
            }
            results.withLock { $0[index] = rows }
        }

        // Sample in file order without copying every decoded row into another array.
        let batches = results.withLock { $0 }
        let count = batches.reduce(0) { $0 + $1.count }
        guard count > 0 else { throw FGError("no triplets for split \(o.split) in \(o.dir.path)") }
        guard count > o.limit else { return batches.flatMap { $0 } }
        let step = Double(count) / Double(o.limit)
        var batch = 0, offset = 0
        return (0..<o.limit).map { i in
            let target = Int(Double(i) * step)
            while target >= offset + batches[batch].count {
                offset += batches[batch].count
                batch += 1
            }
            return batches[batch][target - offset]
        }
    }

    static func run(_ o: Options) throws -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        let manifest = try String(contentsOf: o.dir.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
        let rows = try manifestRows(manifest, options: o)

        let flow = try FlowEstimator(device: device)
        let neural = try NeuralFlow(device: device, content: o.content)
        let detector = try ChangeDetector(device: device, pool: flow.pool)
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.neuralForAnime = neural.specialization == "anime"
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw FGError("no texture cache") }
        if let out = o.out { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }

        struct Score {
            var classic = 0.0, neural = 0.0, fade = 0.0, n = 0, wins = 0
            var classicArtifacts = ArtifactScore()
            var neuralArtifacts = ArtifactScore()
            var branches = BranchCounts()
        }
        var byGroup: [String: Score] = [:]
        var candidates: [(index: Int, gain: Double, row: Row, classicPSNR: Double, neuralPSNR: Double)] = []

        func renderTriplet(_ row: Row) throws
            -> (frames: [(data: [UInt8], w: Int, h: Int)], classic: [UInt8], neural: [UInt8],
                job: Renderer.Job, t: Float, usesNeural: Bool)? {
            let px = try row.frames.map { try loadBGRA(o.dir.appendingPathComponent($0)) }
            let (w, h) = (px[0].w, px[0].h)
            guard px.allSatisfy({ $0.w == w && $0.h == h }) else { return nil }
            let content = o.content ?? ContentType(rawValue: row.content == "animation" ? "video" : row.content) ?? .video
            let (fa, fc) = try makePair(px[0].data, px[2].data, w, h, content: content,
                                        cache: cache, flow: flow, detector: detector)
            guard let field = fc.aux?.flowFromPrev else { return nil }
            let attachedNeural = try attachNeural(neural, to: fa, fc)
            renderer.content = content
            let t = Float(row.t.map { min(max($0, 0.05), 0.95) } ?? 0.5)
            let job = Renderer.Job.interpolate(fa, fc, flow: field, t: t)
            renderer.engine = .classic
            let gc = try render(device, renderer, job, w, h)
            renderer.engine = .neural
            let gn = try render(device, renderer, job, w, h)
            let usesNeural = attachedNeural && (renderer.content != .anime || renderer.neuralForAnime)
            return (px, gc, gn, job, t, usesNeural)
        }

        print("\(rows.count) triplets from \(o.dir.path) (split \(o.split)); model \(neural.modelURL.lastPathComponent)")
        for (k, row) in rows.enumerated() {
            try autoreleasepool {
                guard let triplet = try renderTriplet(row) else { return }
                let px = triplet.frames
                let (w, h) = (px[0].w, px[0].h)
                let branchImage = try render(device, renderer, triplet.job, w, h, debugMode: 2)
                let branches = BranchCounts(branchImage, usesNeural: triplet.usesNeural)
                let fade = SelfTest.crossfade(a: px[0].data, b: px[2].data, t: Double(triplet.t))
                let scores = artifactScores(a: px[0].data, b: px[1].data, c: px[2].data,
                                            classic: triplet.classic, neural: triplet.neural, fade: fade,
                                            width: w, height: h)
                let pc = scores.classicPSNR, pn = scores.neuralPSNR, pf = scores.fadePSNR
                for key in [row.video, "all"] {
                    var s = byGroup[key] ?? Score()
                    s.classic += pc; s.neural += pn; s.fade += pf; s.n += 1; s.wins += pn > pc ? 1 : 0
                    s.classicArtifacts.merge(scores.classic)
                    s.neuralArtifacts.merge(scores.neural)
                    s.branches.merge(branches)
                    byGroup[key] = s
                }
                if o.out != nil { candidates.append((k, pn - pc, row, pc, pn)) }
                if (k + 1) % 25 == 0 { print("  \(k + 1)/\(rows.count)"); fflush(stdout) }
            }
        }

        print("\nPSNR dB vs the real middle frame (higher is better)")
        print("  group                  n    classic   neural   crossfade   neural better")
        let groups = byGroup.keys.sorted { $0 == "all" ? false : ($1 == "all" ? true : $0 < $1) }
        for key in groups {
            let s = byGroup[key]!
            let n = Double(s.n)
            print(String(format: "  %@ %5d   %7.2f  %7.2f    %7.2f      %3.0f%%", key.padding(toLength: 18, withPad: " ", startingAt: 0), s.n,
                         s.classic / n, s.neural / n, s.fade / n, Double(s.wins) / n * 100))
        }

        print("\nArtifact metrics vs the real middle frame")
        print("  group              engine    moving PSNR   worst-5% tile PSNR   worse than trivial   static HUD max error")
        for key in groups {
            let s = byGroup[key]!
            printArtifactScore(s.classicArtifacts, group: key, engine: .classic)
            printArtifactScore(s.neuralArtifacts, group: key, engine: .neural)
        }
        print("\nNeural branch distribution (% of pixels, including Classic fallback)")
        printBranchHeader()
        for key in groups { byGroup[key]!.branches.printRow(key) }

        if let out = o.out, !candidates.isEmpty {
            candidates.sort { lhs, rhs in
                if lhs.gain != rhs.gain { return lhs.gain < rhs.gain }
                return lhs.index < rhs.index
            }
            let half = max(1, o.sheets / 2)
            let picks = Array(candidates.prefix(half)) + candidates.suffix(half).reversed()
            for (i, r) in picks.enumerated() {
                try autoreleasepool {
                    guard let triplet = try renderTriplet(r.row) else {
                        throw FGError("cannot re-render sheet for \(r.row.frames[0])")
                    }
                    let a = triplet.frames[0], gt = triplet.frames[1]
                    let tag = i < half ? "neural_worse" : "neural_better"
                    let name = String(format: "%@_%02d_%@_%@.png", tag, i % half, r.row.video,
                                      (r.row.frames[0] as NSString).lastPathComponent.replacingOccurrences(of: "_a.jpg", with: ""))
                    try writeSheet([a.data, gt.data, triplet.classic, triplet.neural], a.w, a.h,
                                   labels: ["A", "real middle", String(format: "classic %.1f dB", r.classicPSNR),
                                            String(format: "neural %.1f dB", r.neuralPSNR)],
                                   to: out.appendingPathComponent(name))
                }
            }
            print("\nsheets (A | real middle | classic | neural) in \(out.path)")
        }
        return true
    }

    static func runReplay(_ o: ReplayOptions) throws -> Bool {
        let a = try loadBGRA(o.dir.appendingPathComponent("A.png"))
        let b = try loadBGRA(o.dir.appendingPathComponent("B.png"))
        let (w, h) = (a.w, a.h)
        guard b.w == w, b.h == h else { throw FGError("A.png and B.png have different dimensions") }

        let metadataURL = o.dir.appendingPathComponent("meta.json")
        let metadata: ReplayMetadata?
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            metadata = try? JSONDecoder().decode(ReplayMetadata.self, from: Data(contentsOf: metadataURL))
            if metadata == nil { fputs("warning: ignoring invalid or unreadable meta.json\n", stderr) }
        } else {
            metadata = nil
        }
        let content = o.content ?? metadata?.content.flatMap(ContentType.init(rawValue:)) ?? .video
        let engine = o.engine ?? metadata?.engine.flatMap(Engine.init(rawValue:)) ?? .neural
        let t = o.t ?? metadata?.t ?? 0.5
        guard (0...1).contains(t) else { throw FGError("replay phase must be between 0 and 1") }

        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw FGError("no texture cache") }
        let flow = try FlowEstimator(device: device)
        let detector = try ChangeDetector(device: device, pool: flow.pool)
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.content = content
        let (fa, fb) = try makePair(a.data, b.data, w, h, content: content, cache: cache, flow: flow, detector: detector)
        guard let auxB = fb.aux, let field = auxB.flowFromPrev else { throw FGError("cannot estimate flow for replay pair") }

        var usesNeural = false
        do {
            let neural = try NeuralFlow(device: device, content: content)
            renderer.neuralForAnime = neural.specialization == "anime"
            if content != .anime || renderer.neuralForAnime {
                usesNeural = try attachNeural(neural, to: fa, fb)
            }
            if !usesNeural { print("Neural motion unavailable for this pair, using classic") }
        } catch {
            print("Neural motion unavailable (\(error)), using classic")
        }

        let out = o.out ?? o.dir
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let job = Renderer.Job.interpolate(fa, fb, flow: field, t: t)
        func save(_ pixels: [UInt8], as name: String) throws {
            try writePNG(pixels, width: w, height: h, to: out.appendingPathComponent("replay_\(name).png"))
        }

        renderer.engine = .classic
        let classic = try render(device, renderer, job, w, h)
        try save(classic, as: "classic")
        renderer.engine = .neural
        let neural = usesNeural ? try render(device, renderer, job, w, h) : classic
        try save(neural, as: "neural")

        renderer.engine = engine
        let branch = try render(device, renderer, job, w, h, debugMode: 2)
        try save(branch, as: "branch")
        try save(render(device, renderer, job, w, h, debugMode: 3), as: "kind")
        try save(render(device, renderer, job, w, h, debugMode: 1), as: "flow")
        try writeSheet([a.data, b.data, classic, neural], w, h,
                       labels: ["A", "B", "classic", usesNeural ? "neural" : "neural (classic fallback)"],
                       to: out.appendingPathComponent("replay_sheet.png"))

        let motions = auxB.globalMotion.map { String(format: "(%.2f, %.2f)", $0.x, $0.y) }
        print("Replay \(content.rawValue) at t=\(t), \(engine.rawValue) diagnostics")
        print("Global motions (A → B, px) \(motions.isEmpty ? "none" : motions.joined(separator: ", "))")
        print("Branch distribution (% of pixels)")
        printBranchHeader()
        BranchCounts(branch, usesNeural: engine == .neural && usesNeural).printRow("replay")
        print("Replay images in \(out.path)")
        return true
    }

    // MARK: Helpers

    private static func makePair(_ a: [UInt8], _ b: [UInt8], _ w: Int, _ h: Int,
                                 content: ContentType, cache: CVMetalTextureCache,
                                 flow: FlowEstimator, detector: ChangeDetector)
        throws -> (CapturedFrame, CapturedFrame) {
        let first = try frame(cache, a, w, h)
        let second = try frame(cache, b, w, h)
        let auxA = flow.process(frame: first.tex, prev: nil).0
        let mask = detector.compare(first.tex, second.tex).mask
        let auxB = flow.process(frame: second.tex, prev: auxA, changeMask: mask, content: content).0
        let fa = CapturedFrame(index: 1, pixelBuffer: first.pb, cvTexture: first.cv, texture: first.tex,
                               displayTime: 0, arrivalTime: 0, aux: auxA)
        let fb = CapturedFrame(index: 2, pixelBuffer: second.pb, cvTexture: second.cv, texture: second.tex,
                               displayTime: 1, arrivalTime: 0, aux: auxB)
        return (fa, fb)
    }

    private static func attachNeural(_ neural: NeuralFlow, to a: CapturedFrame, _ b: CapturedFrame) throws -> Bool {
        guard let auxB = b.aux, let sa = neural.shrink(a.texture), let sb = neural.shrink(b.texture) else { return false }
        auxB.neural = try neural.infer(sa, sb)
        auxB.neuralOwner = neural
        return true
    }

    static func loadBGRA(_ url: URL) throws -> (data: [UInt8], w: Int, h: Int) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw FGError("cannot read \(url.path)") }
        let w = img.width, h = img.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        try data.withUnsafeMutableBytes { pixels in
            guard let ctx = CGContext(data: pixels.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
            else { throw FGError("cannot decode pixels from \(url.path)") }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (data, w, h)
    }

    private static func frame(_ cache: CVMetalTextureCache, _ px: [UInt8], _ w: Int, _ h: Int)
        throws -> (pb: CVPixelBuffer, cv: CVMetalTexture, tex: MTLTexture) {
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

    static func render(_ device: MTLDevice, _ renderer: Renderer, _ job: Renderer.Job, _ w: Int, _ h: Int,
                       debugMode: Int32 = 0, useFastPass: Bool = true) throws -> [UInt8] {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        guard let target = device.makeTexture(descriptor: d), let cmd = renderer.makeCommandBuffer() else {
            throw FGError("cannot allocate offscreen render resources")
        }
        renderer.encode(job, into: target, cmd: cmd, debugMode: debugMode, useFastPass: useFastPass)
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw cmd.error ?? FGError("offscreen render failed") }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        target.getBytes(&out, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return out
    }

    static func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var se = 0.0
        for i in stride(from: 0, to: a.count, by: 4) {
            for c in 0..<3 { let d = Double(a[i + c]) - Double(b[i + c]); se += d * d }
        }
        return psnr(squaredError: se, pixels: a.count / 4)
    }

    private static func psnr(squaredError: Double, pixels: Int) -> Double {
        let mse = squaredError / Double(pixels * 3)
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    struct ArtifactScore {
        var movingSquaredError: Int64 = 0
        var movingPixels = 0
        var worstTilePSNRSum = 0.0
        var framesWithMovingTiles = 0
        var worseTiles = 0
        var movingTiles = 0
        var hudMaxError: Int?

        mutating func merge(_ other: ArtifactScore) {
            movingSquaredError += other.movingSquaredError
            movingPixels += other.movingPixels
            worstTilePSNRSum += other.worstTilePSNRSum
            framesWithMovingTiles += other.framesWithMovingTiles
            worseTiles += other.worseTiles
            movingTiles += other.movingTiles
            if let error = other.hudMaxError { hudMaxError = max(hudMaxError ?? 0, error) }
        }

        mutating func recordTileTail(_ scores: [Double]) {
            guard !scores.isEmpty else { return }
            // Round up so each frame with moving tiles contributes at least one tile.
            let count = (scores.count + 19) / 20
            worstTilePSNRSum += scores.sorted().prefix(count).reduce(0, +) / Double(count)
            framesWithMovingTiles += 1
        }
    }

    struct FrameScores {
        let classic: ArtifactScore
        let neural: ArtifactScore
        let classicPSNR: Double
        let neuralPSNR: Double
        let fadePSNR: Double
    }

    static func artifactScores(a: [UInt8], b: [UInt8], c: [UInt8], classic: [UInt8], neural: [UInt8],
                               fade: [UInt8], width: Int, height: Int) -> FrameScores {
        // Each unaligned load below reads exactly one complete BGRA pixel.
        let byteCount = width * height * 4
        precondition([a, b, c, classic, neural, fade].allSatisfy { $0.count >= byteCount })

        struct Totals {
            var classicScore = ArtifactScore(), neuralScore = ArtifactScore()
            var classicSE = 0, neuralSE = 0, fadeSE = 0
            var classicTiles: [Double] = [], neuralTiles: [Double] = []
        }
        let totals = OSAllocatedUnfairLock(initialState: Totals())
        let tileSize = 64
        let changeThreshold: Int32 = 2
        let columns = (width + tileSize - 1) / tileSize
        let rows = (height + tileSize - 1) / tileSize
        DispatchQueue.concurrentPerform(iterations: rows * columns) { index in
            let y = index / columns * tileSize, x = index % columns * tileSize
            let bottom = min(height, y + tileSize), right = min(width, x + tileSize)

            // One BGRA pixel per vector. Keep channels independent and drop alpha before
            // each reduction. Even 64×64×3×255² fits in Int32, so wrapping is exact.
            typealias Channels = SIMD4<Int32>
            func rgb(_ bgra: Channels) -> Channels {
                var bgr = bgra
                bgr.w = 0
                return bgr
            }
            func magnitude(_ delta: Channels) -> Channels {
                pointwiseMax(delta, .zero &- delta)
            }
            var classicSum = Channels.zero, neuralSum = Channels.zero
            var fadeSum = Channels.zero, repeatSum = Channels.zero
            var movingClassic = Channels.zero, movingNeural = Channels.zero
            var moving = 0
            var maxRange = Channels.zero, maxClassic = Channels.zero, maxNeural = Channels.zero
            for row in y..<bottom {
                for col in x..<right {
                    let i = (row * width + col) * 4
                    func pixel(_ image: [UInt8]) -> Channels {
                        let bytes = image.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: SIMD4<UInt8>.self) }
                        return Channels(truncatingIfNeeded: bytes)
                    }
                    let start = pixel(a), truth = pixel(b), end = pixel(c)
                    let ec = pixel(classic) &- truth, en = pixel(neural) &- truth
                    let ef = pixel(fade) &- truth, er = start &- truth
                    let classicSquared = ec &* ec, neuralSquared = en &* en
                    classicSum &+= classicSquared
                    neuralSum &+= neuralSquared
                    fadeSum &+= ef &* ef
                    repeatSum &+= er &* er

                    let high = pointwiseMax(start, end), low = pointwiseMin(start, end)
                    maxRange = pointwiseMax(maxRange, pointwiseMax(high, truth) &- pointwiseMin(low, truth))
                    maxClassic = pointwiseMax(maxClassic, magnitude(ec))
                    maxNeural = pointwiseMax(maxNeural, magnitude(en))
                    if rgb(high &- low).max() > changeThreshold {
                        moving += 1
                        movingClassic &+= classicSquared
                        movingNeural &+= neuralSquared
                    }
                }
            }

            let classicSE = Int(rgb(classicSum).wrappedSum()), neuralSE = Int(rgb(neuralSum).wrappedSum())
            let fadeSE = Int(rgb(fadeSum).wrappedSum()), repeatSE = Int(rgb(repeatSum).wrappedSum())
            let classicMovingSE = Int64(rgb(movingClassic).wrappedSum())
            let neuralMovingSE = Int64(rgb(movingNeural).wrappedSum())
            let isStatic = rgb(maxRange).max() <= changeThreshold
            let classicMax = Int(rgb(maxClassic).max()), neuralMax = Int(rgb(maxNeural).max())

            // Merge once per tile. Integer sums and maxima are order independent.
            // recordTileTail sorts the PSNR values before summing them.
            totals.withLock { [moving] frame in
                frame.classicSE += classicSE
                frame.neuralSE += neuralSE
                frame.fadeSE += fadeSE
                frame.classicScore.movingSquaredError += classicMovingSE
                frame.neuralScore.movingSquaredError += neuralMovingSE
                frame.classicScore.movingPixels += moving
                frame.neuralScore.movingPixels += moving
                if isStatic {
                    frame.classicScore.hudMaxError = max(frame.classicScore.hudMaxError ?? 0, classicMax)
                    frame.neuralScore.hudMaxError = max(frame.neuralScore.hudMaxError ?? 0, neuralMax)
                }
                if moving >= 16 {
                    let pixels = (right - x) * (bottom - y)
                    frame.classicTiles.append(psnr(squaredError: Double(classicSE), pixels: pixels))
                    frame.neuralTiles.append(psnr(squaredError: Double(neuralSE), pixels: pixels))
                    let bestTrivialSE = min(fadeSE, repeatSE)
                    if classicSE > bestTrivialSE { frame.classicScore.worseTiles += 1 }
                    if neuralSE > bestTrivialSE { frame.neuralScore.worseTiles += 1 }
                }
            }
        }
        let frame = totals.withLock { $0 }
        var classicScore = frame.classicScore, neuralScore = frame.neuralScore
        classicScore.movingTiles = frame.classicTiles.count
        neuralScore.movingTiles = frame.neuralTiles.count
        classicScore.recordTileTail(frame.classicTiles)
        neuralScore.recordTileTail(frame.neuralTiles)
        let pixels = width * height
        return FrameScores(classic: classicScore, neural: neuralScore,
                           classicPSNR: psnr(squaredError: Double(frame.classicSE), pixels: pixels),
                           neuralPSNR: psnr(squaredError: Double(frame.neuralSE), pixels: pixels),
                           fadePSNR: psnr(squaredError: Double(frame.fadeSE), pixels: pixels))
    }

    private static func printArtifactScore(_ score: ArtifactScore, group: String, engine: Engine) {
        let moving = score.movingPixels > 0
            ? String(format: "%.2f dB", psnr(squaredError: Double(score.movingSquaredError), pixels: score.movingPixels)) : "—"
        let tail = score.framesWithMovingTiles > 0
            ? String(format: "%.2f dB", score.worstTilePSNRSum / Double(score.framesWithMovingTiles)) : "—"
        let worse = score.movingTiles > 0
            ? String(format: "%.1f%%", 100 * Double(score.worseTiles) / Double(score.movingTiles)) : "—"
        let hud = score.hudMaxError.map { String($0) } ?? "—"
        let columns = [(group, 18), (engine.label, 8), (moving, 13), (tail, 19), (worse, 17), (hud, 0)]
        print("  " + columns.map { $0.0.padding(toLength: max($0.0.count, $0.1), withPad: " ", startingAt: 0) }
            .joined(separator: " "))
    }

    struct BranchCounts {
        private(set) var counts = [Int](repeating: 0, count: 6)

        init() {}

        init(_ bgra: [UInt8], usesNeural: Bool) {
            // Only the last alpha byte can be absent. Keep small images serial and
            // reduce larger ones in 1 MiB blocks, with at most four local histograms.
            precondition(bgra.count % 4 == 0 || bgra.count % 4 == 3)
            let block = 1 << 20
            let workers = min(4, bgra.count / block)
            if workers < 2 {
                add(bgra, 0..<bgra.count)
            } else {
                let totals = OSAllocatedUnfairLock(initialState: BranchCounts())
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    var local = BranchCounts()
                    for start in stride(from: worker * block, to: bgra.count, by: workers * block) {
                        local.add(bgra, start..<min(start + block, bgra.count))
                    }
                    totals.withLock { [local] in $0.merge(local) }
                }
                self = totals.withLock { $0 }
            }
            // Classic uses green for a two-sided match.
            if !usesNeural {
                counts[2] += counts[4]
                counts[4] = 0
            }
            counts[5] = (bgra.count + 1) / 4 - counts.reduce(0, +)
        }

        private mutating func add(_ bgra: [UInt8], _ range: Range<Int>) {
            typealias Pixels = SIMD4<UInt32>
            var mask = Pixels.zero, still = Pixels.zero, classic = Pixels.zero
            var occluder = Pixels.zero, model = Pixels.zero

            // Little-endian BGRA words become 0x00RRGGBB after dropping alpha.
            // Only the two grays accept either low bit in each channel (38/39 and 76/77).
            @inline(__always) func accumulate(_ words: Pixels) {
                let rgb = words & 0x00ffffff
                let gray = rgb & 0x00fefefe
                mask &+= Pixels.zero.replacing(with: 1, where: gray .== 0x262626)
                still &+= Pixels.zero.replacing(with: 1, where: gray .== 0x4c4c4c)
                classic &+= Pixels.zero.replacing(with: 1, where: rgb .== 0x3366ff)
                occluder &+= Pixels.zero.replacing(with: 1, where: rgb .== 0xff00ff)
                model &+= Pixels.zero.replacing(with: 1, where: rgb .== 0x009900)
            }

            bgra.withUnsafeBytes { bytes in
                var i = range.lowerBound
                while i + 16 <= range.upperBound {
                    accumulate(bytes.loadUnaligned(fromByteOffset: i, as: Pixels.self))
                    i += 16
                }
                if i < range.upperBound {
                    // Black padding matches no palette entry.
                    var tail = Pixels.zero
                    withUnsafeMutableBytes(of: &tail) { $0.copyBytes(from: bytes[i..<range.upperBound]) }
                    accumulate(tail)
                }
            }
            // Each block fits in UInt32 even if all pixels match the same color.
            counts[0] += Int(mask.wrappedSum())
            counts[1] += Int(still.wrappedSum())
            counts[2] += Int(classic.wrappedSum())
            counts[3] += Int(occluder.wrappedSum())
            counts[4] += Int(model.wrappedSum())
        }

        mutating func merge(_ other: BranchCounts) {
            for i in counts.indices { counts[i] += other.counts[i] }
        }

        func printRow(_ group: String) {
            let total = Double(counts.reduce(0, +))
            guard total > 0 else { return }
            let groupLabel = group.padding(toLength: max(group.count, 18), withPad: " ", startingAt: 0)
            let values = counts.map { String(format: "%10.2f", 100 * Double($0) / total) }
            print("  \(groupLabel) \(values.joined(separator: " "))")
        }
    }

    private static func printBranchHeader() {
        print("  group                 mask copy     static    classic   occluder      model      other")
    }

    static func writePNG(_ bgra: [UInt8], width: Int, height: Int, to url: URL) throws {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bgra) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { throw FGError("cannot create image for \(url.path)") }
        try writePNG(image, to: url)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw FGError("cannot create \(url.path)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw FGError("cannot write \(url.path)") }
    }

    /// 2×2 sheet of BGRA images with labels.
    static func writeSheet(_ ims: [[UInt8]], _ w: Int, _ h: Int, labels: [String], to url: URL) throws {
        let W = w * 2, H = h * 2
        var sheet = [UInt8](repeating: 0, count: W * H * 4)
        for (k, im) in ims.enumerated() {
            let ox = (k % 2) * w, oy = (k / 2) * h
            for y in 0..<h {
                _ = sheet.withUnsafeMutableBytes { d in
                    im.withUnsafeBytes { s in
                        memcpy(d.baseAddress! + ((oy + y) * W + ox) * 4, s.baseAddress! + y * w * 4, w * 4)
                    }
                }
            }
        }
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        try sheet.withUnsafeMutableBytes { pixels in
            guard let ctx = CGContext(data: pixels.baseAddress, width: W, height: H, bitsPerComponent: 8,
                                      bytesPerRow: W * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
            else { throw FGError("cannot create comparison sheet") }
            // Labels (CoreGraphics origin is bottom-left).
            let attrs: [NSAttributedString.Key: Any] = [.font: CTFontCreateWithName("Menlo-Bold" as CFString, 18, nil),
                                                        .foregroundColor: CGColor(red: 1, green: 1, blue: 0, alpha: 1)]
            for (k, label) in labels.enumerated() {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
                ctx.textPosition = CGPoint(x: (k % 2) * w + 10, y: H - (k / 2) * h - 28)
                CTLineDraw(line, ctx)
            }
            guard let image = ctx.makeImage() else { throw FGError("cannot create comparison sheet image") }
            try writePNG(image, to: url)
        }
    }
}
