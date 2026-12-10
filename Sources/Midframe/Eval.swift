import CoreText
import CoreVideo
import Foundation
import ImageIO
import Metal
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

    static func run(_ o: Options) throws -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        let manifest = try String(contentsOf: o.dir.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
        let decoder = JSONDecoder()
        var rows: [Row] = manifest.split(separator: "\n").compactMap { line in
            guard let row = try? decoder.decode(Row.self, from: Data(line.utf8)),
                  row.frames.count == 3, o.split == "all" || row.split == o.split else { return nil }
            return row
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
                let gt = px[1].data
                let pc = psnr(triplet.classic, gt), pn = psnr(triplet.neural, gt), pf = psnr(fade, gt)
                let artifacts = artifactScores(a: px[0].data, b: gt, c: px[2].data,
                                               classic: triplet.classic, neural: triplet.neural, fade: fade,
                                               width: w, height: h)
                for key in [row.video, "all"] {
                    var s = byGroup[key] ?? Score()
                    s.classic += pc; s.neural += pn; s.fade += pf; s.n += 1; s.wins += pn > pc ? 1 : 0
                    s.classicArtifacts.merge(artifacts.classic)
                    s.neuralArtifacts.merge(artifacts.neural)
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

    static func artifactScores(a: [UInt8], b: [UInt8], c: [UInt8], classic: [UInt8], neural: [UInt8],
                                       fade: [UInt8], width: Int, height: Int)
        -> (classic: ArtifactScore, neural: ArtifactScore) {
        var classicScore = ArtifactScore(), neuralScore = ArtifactScore()
        var classicTiles: [Double] = [], neuralTiles: [Double] = []
        let tileSize = 64
        let changeThreshold = 2
        for y in stride(from: 0, to: height, by: tileSize) {
            for x in stride(from: 0, to: width, by: tileSize) {
                let bottom = min(height, y + tileSize), right = min(width, x + tileSize)
                var classicSE = 0, neuralSE = 0, fadeSE = 0, repeatSE = 0
                var moving = 0
                var isStatic = true
                var classicMax = 0, neuralMax = 0
                for row in y..<bottom {
                    for col in x..<right {
                        let i = (row * width + col) * 4
                        var pixelClassicSE = 0, pixelNeuralSE = 0
                        var endpointChange = 0
                        for channel in i..<(i + 3) {
                            let start = Int(a[channel]), truth = Int(b[channel]), end = Int(c[channel])
                            let ec = abs(Int(classic[channel]) - truth), en = abs(Int(neural[channel]) - truth)
                            let ef = Int(fade[channel]) - truth, er = start - truth
                            pixelClassicSE += ec * ec
                            pixelNeuralSE += en * en
                            fadeSE += ef * ef
                            repeatSE += er * er
                            endpointChange = max(endpointChange, abs(start - end))
                            isStatic = isStatic && max(start, truth, end) - min(start, truth, end) <= changeThreshold
                            classicMax = max(classicMax, ec)
                            neuralMax = max(neuralMax, en)
                        }
                        classicSE += pixelClassicSE
                        neuralSE += pixelNeuralSE
                        if endpointChange > changeThreshold {
                            moving += 1
                            classicScore.movingSquaredError += Int64(pixelClassicSE)
                            neuralScore.movingSquaredError += Int64(pixelNeuralSE)
                        }
                    }
                }
                classicScore.movingPixels += moving
                neuralScore.movingPixels += moving
                if isStatic {
                    classicScore.hudMaxError = max(classicScore.hudMaxError ?? 0, classicMax)
                    neuralScore.hudMaxError = max(neuralScore.hudMaxError ?? 0, neuralMax)
                }
                if moving >= 16 {
                    let pixels = (right - x) * (bottom - y)
                    classicTiles.append(psnr(squaredError: Double(classicSE), pixels: pixels))
                    neuralTiles.append(psnr(squaredError: Double(neuralSE), pixels: pixels))
                    // On the same tile, lower squared error is equivalent to higher PSNR.
                    let bestTrivialSE = min(fadeSE, repeatSE)
                    if classicSE > bestTrivialSE { classicScore.worseTiles += 1 }
                    if neuralSE > bestTrivialSE { neuralScore.worseTiles += 1 }
                }
            }
        }
        classicScore.movingTiles = classicTiles.count
        neuralScore.movingTiles = neuralTiles.count
        classicScore.recordTileTail(classicTiles)
        neuralScore.recordTileTail(neuralTiles)
        return (classicScore, neuralScore)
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

    private struct BranchCounts {
        private var counts = [Int](repeating: 0, count: 6)

        init() {}

        init(_ bgra: [UInt8], usesNeural: Bool) {
            for i in stride(from: 0, to: bgra.count, by: 4) {
                // Mode 2 emits a fixed RGB palette. Classic uses green for a two-sided match.
                let branch: Int
                switch (bgra[i + 2], bgra[i + 1], bgra[i]) {
                case (38...39, 38...39, 38...39): branch = 0
                case (76...77, 76...77, 76...77): branch = 1
                case (51, 102, 255): branch = 2
                case (255, 0, 255): branch = 3
                case (0, 153, 0): branch = usesNeural ? 4 : 2
                default: branch = 5   // Includes the anime motion fallback and Classic's red branch.
                }
                counts[branch] += 1
            }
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
