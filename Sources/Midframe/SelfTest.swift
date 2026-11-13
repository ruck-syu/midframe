import AppKit
import CoreVideo
import Foundation
import Metal
import QuartzCore
import ImageIO
import UniformTypeIdentifiers

/// Offscreen test of the interpolator against synthetic frames with known ground truth.
///
/// Scene: static textured background + a textured rectangle that moves by `shift` between
/// frame A and frame B. The ground truth at phase t has the rectangle moved by t·shift.
/// We compare: generated frame vs plain cross-fade vs "no frame generation" (repeat A).
enum SelfTest {
    static let width = 3456, height = 2168           // 16" MBP full-screen at 2x
    static let objSize = (w: 720, h: 450)
    static let objOrigin = (x: 1200, y: 800)

    static func run() throws -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        print("device: \(device.name), frame \(width)x\(height)\n")
        var ok = testPacer()

        let flow = try FlowEstimator(device: device)
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw FGError("no texture cache") }

        let cases: [(dx: Int, dy: Int)] = [(0, 0), (24, -12), (96, 48), (-180, 0), (300, 120)]
        print("interpolation quality (PSNR dB in the moving region; higher is better)")
        print("  shift        t     generated  crossfade  repeat   interior   flow@obj (expected)")
        for c in cases {
            let a = try makeFrame(device, cache, objDX: 0, objDY: 0, index: 1, flow: flow)
            let b = try makeFrame(device, cache, objDX: Double(c.dx), objDY: Double(c.dy), index: 2,
                                  prevAux: a.aux, flow: flow)
            let (bAux, _) = (b.aux!, 0)
            guard let field = bAux.flowFromPrev else { print("  no flow produced"); return false }
            let measured = sampleFlow(device, field, renderer: renderer)
            print("  global motion: \(bAux.globalMotion.map { String(format: "(%.2f, %.2f)", $0.x, $0.y) })")

            for t in [1.0 / 3.0, 0.5] {
                let gt = render(objDX: Double(c.dx) * t, objDY: Double(c.dy) * t)
                let gen = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let fade = crossfade(a: render(objDX: 0, objDY: 0), b: render(objDX: Double(c.dx), objDY: Double(c.dy)), t: t)
                let rep = render(objDX: 0, objDY: 0)
                let roi = region(dx: c.dx, dy: c.dy)
                let pg = psnr(gen, gt, roi), pf = psnr(fade, gt, roi), pr = psnr(rep, gt, roi)
                // Interior of the object at time t (excludes the occlusion bands at its edges).
                let ix = objOrigin.x + Int(Double(c.dx) * t), iy = objOrigin.y + Int(Double(c.dy) * t)
                let pi = psnr(gen, gt, (x0: ix + 48, y0: iy + 48, x1: ix + objSize.w - 48, y1: iy + objSize.h - 48))
                print(String(format: "  (%4d,%4d)  %.2f   %7.2f    %7.2f   %7.2f   %7.2f   (%6.1f,%6.1f) (%d,%d)",
                             c.dx, c.dy, t, pg, pf, pr, pi, measured.x, measured.y, c.dx, c.dy))
                if let dir = ProcessInfo.processInfo.environment["FG_SELFTEST_DUMP"] {
                    let tag = "\(c.dx)_\(c.dy)_t\(Int(t * 100))"
                    writePNG(gen, roi, "\(dir)/\(tag)_gen.png")
                    writePNG(gt, roi, "\(dir)/\(tag)_gt.png")
                    writePNG(diffImage(gen, gt), roi, "\(dir)/\(tag)_diff.png")
                    writePNG(readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)), debugMode: 2), roi,
                             "\(dir)/\(tag)_branch.png")
                }
                let isStatic = c.dx == 0 && c.dy == 0
                // Pass criteria: static is (near) lossless; moving cases clearly beat cross-fade and
                // repeat across the whole moving region, and the object itself is reconstructed well.
                // Motions beyond the phase-correlation range (±256 px/frame) get no global candidate,
                // so the object's corners over static background are only partially recovered.
                let beyondGlobalRange = max(abs(c.dx), abs(c.dy)) > 256
                if isStatic ? pg < 45 : (pg < pf + 5 || pg < pr + 5 || pi < (beyondGlobalRange ? 28 : 30)) {
                    print("    ✗ below threshold"); ok = false
                }
            }
            let err = hypot(measured.x - Double(c.dx), measured.y - Double(c.dy))
            if err > 4 { print("    ✗ flow error \(String(format: "%.1f", err)) px"); ok = false }
        }

        ok = try testText(device, cache, flow, renderer) && ok
        ok = try testContentModes(device, cache, flow, renderer) && ok
        renderer.content = .games
        ok = try testNeural(device, cache, flow, renderer) && ok
        renderer.content = .games
        renderer.engine = .classic

        // Timing.
        let a = try makeFrame(device, cache, objDX: 0, objDY: 0, index: 1)
        let b = try makeFrame(device, cache, objDX: 96, objDY: 48, index: 2)
        var aux = flow.process(frame: a.texture, prev: nil).0
        var flowTimes: [Double] = []
        for i in 0..<40 {
            let (next, gpu) = flow.process(frame: (i % 2 == 0 ? b : a).texture, prev: aux)
            aux = next
            if i >= 5 { flowTimes.append(gpu) }
        }
        // Warp timing through the same path as capture (change mask included).
        let ta = try makeFrame(device, cache, objDX: 0, objDY: 0, index: 1, flow: flow)
        let tb = try makeFrame(device, cache, objDX: 96, objDY: 48, index: 2, prevAux: ta.aux, flow: flow)
        let field = tb.aux!.flowFromPrev!
        let target = makeTarget(device, forTiming: true)
        var warpTimes: [Double] = []
        for i in 0..<40 {
            let cmd = renderer.makeCommandBuffer()!
            renderer.encode(.interpolate(ta, tb, flow: field, t: 0.5), into: target, cmd: cmd)
            cmd.commit(); cmd.waitUntilCompleted()
            if i >= 5 { warpTimes.append(cmd.gpuEndTime - cmd.gpuStartTime) }
        }
        // Whole screen moving (camera pan): the worst realistic case.
        let pa = try makeFrame(device, cache, pixels: hudScene(pan: 0), index: 1, flow: flow)
        let pb = try makeFrame(device, cache, pixels: hudScene(pan: 60), index: 2, prevAux: pa.aux, flow: flow)
        var panTimes: [Double] = []
        for i in 0..<40 {
            let cmd = renderer.makeCommandBuffer()!
            renderer.encode(.interpolate(pa, pb, flow: pb.aux!.flowFromPrev!, t: 0.5), into: target, cmd: cmd)
            cmd.commit(); cmd.waitUntilCompleted()
            if i >= 5 { panTimes.append(cmd.gpuEndTime - cmd.gpuStartTime) }
        }

        // Static content (nothing moved): the common case on a desktop or paused game.
        let staticMask = try ChangeDetector(device: device, pool: flow.pool).compare(a.texture, a.texture).mask
        let aux2 = flow.process(frame: a.texture, prev: flow.process(frame: a.texture, prev: nil).0, changeMask: staticMask).0
        let a2 = CapturedFrame(index: 9, pixelBuffer: a.pixelBuffer, cvTexture: a.cvTexture, texture: a.texture,
                               displayTime: 1, arrivalTime: 0, aux: aux2)
        var staticTimes: [Double] = []
        for i in 0..<40 {
            let cmd = renderer.makeCommandBuffer()!
            renderer.encode(.interpolate(a, a2, flow: aux2.flowFromPrev!, t: 0.5), into: target, cmd: cmd)
            cmd.commit(); cmd.waitUntilCompleted()
            if i >= 5 { staticTimes.append(cmd.gpuEndTime - cmd.gpuStartTime) }
        }
        let detector = try ChangeDetector(device: device, pool: flow.pool)
        var diffTimes: [Double] = []
        for i in 0..<40 {
            let t0 = CACurrentMediaTime()
            if let m = detector.compare(a.texture, b.texture).mask { detector.recycle(m) }
            if i >= 5 { diffTimes.append(CACurrentMediaTime() - t0) }
        }
        func ms(_ v: [Double]) -> String {
            let s = v.sorted()
            return String(format: "median %.2f ms, p95 %.2f ms", s[s.count / 2] * 1000, s[Int(Double(s.count) * 0.95)] * 1000)
        }
        print("\nGPU timing at \(width)x\(height)")
        print("  pyramid + flow (once per source frame): \(ms(flowTimes))")
        print("  warp + blend, object moving 96 px     : \(ms(warpTimes))")
        print("  warp + blend, whole screen panning    : \(ms(panTimes))")
        print("  warp, static content                  : \(ms(staticTimes))")
        print("  change detection (per raw delivery, wall): \(ms(diffTimes))")

        print(ok ? "\nPASS" : "\nFAIL")
        return ok
    }

    // MARK: Neural engine

    /// Gives a frame pair the neural model's motion, as Capture does.
    static func attachNeural(_ neural: NeuralFlow, _ a: CapturedFrame, _ b: CapturedFrame) throws {
        a.aux?.small = neural.shrink(a.texture)
        b.aux?.small = neural.shrink(b.texture)
        guard let sa = a.aux?.small, let sb = b.aux?.small else { throw FGError("shrink failed") }
        b.aux?.neural = try neural.infer(sa, sb)
        b.aux?.neuralOwner = neural
    }

    /// The neural engine against the classic one on every synthetic scene. It must not fall behind
    /// classic by more than `slack` dB anywhere (the scenes are classic's home ground: exact
    /// colours, rigid motion, text), and static content must stay (near) lossless.
    static func testNeural(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                           _ renderer: Renderer) throws -> Bool {
        let neural: NeuralFlow
        do { neural = try NeuralFlow(device: device) } catch {
            print("\nneural engine: skipped (\(error))")
            return true
        }
        print("\nneural engine vs classic (PSNR dB; model \(neural.modelURL.lastPathComponent))")
        print("  scene                                         t     neural   classic  crossfade")
        typealias ROI = (x0: Int, y0: Int, x1: Int, y1: Int)
        struct Scene { let name: String; let content: ContentType; let a: [UInt8]; let b: [UInt8]
                       let want: (Double) -> [UInt8]; let roi: ROI; let slack: Double }
        let grainA = addGrain(render(objDX: 0, objDY: 0), seed: 101, amplitude: 0.03)
        let grainB = addGrain(render(objDX: 96, objDY: 48), seed: 202, amplitude: 0.03)
        let scenes: [Scene] = [
            Scene(name: "static", content: .games, a: render(objDX: 0, objDY: 0), b: render(objDX: 0, objDY: 0),
                  want: { _ in render(objDX: 0, objDY: 0) }, roi: region(dx: 0, dy: 0), slack: 0),
            Scene(name: "object 24,-12", content: .games, a: render(objDX: 0, objDY: 0), b: render(objDX: 24, objDY: -12),
                  want: { render(objDX: 24 * $0, objDY: -12 * $0) }, roi: region(dx: 24, dy: -12), slack: 1),
            Scene(name: "object 96,48", content: .games, a: render(objDX: 0, objDY: 0), b: render(objDX: 96, objDY: 48),
                  want: { render(objDX: 96 * $0, objDY: 48 * $0) }, roi: region(dx: 96, dy: 48), slack: 1),
            Scene(name: "object -180,0", content: .games, a: render(objDX: 0, objDY: 0), b: render(objDX: -180, objDY: 0),
                  want: { render(objDX: -180 * $0, objDY: 0) }, roi: region(dx: -180, dy: 0), slack: 1),
            Scene(name: "page scrolling 37 px", content: .games, a: textPage(scroll: 0), b: textPage(scroll: 37),
                  want: { textPage(scroll: 37 * $0) }, roi: (x0: 100, y0: 100, x1: width - 100, y1: height - 100), slack: 1),
            Scene(name: "HUD text, background panning 60 px", content: .games, a: hudScene(pan: 0), b: hudScene(pan: 60),
                  want: { hudScene(pan: 60 * $0) }, roi: hudRect, slack: 1),
            Scene(name: "anime: pan 40 px, new drawing", content: .anime, a: animeScene(pan: 0, drawing: 0),
                  b: animeScene(pan: 40, drawing: 1), want: { animeScene(pan: 40 * $0, drawing: $0 < 0.5 ? 0 : 1) },
                  roi: charRect, slack: 1),
            Scene(name: "film grain, object 96,48", content: .video, a: grainA, b: grainB,
                  want: { render(objDX: 96 * $0, objDY: 48 * $0) }, roi: region(dx: 96, dy: 48), slack: 1),
        ]
        var ok = true
        for sc in scenes {
            let a = try makeFrame(device, cache, pixels: sc.a, index: 1, flow: flow)
            let b = try makeFrame(device, cache, pixels: sc.b, index: 2, prevAux: a.aux, flow: flow)
            try attachNeural(neural, a, b)
            guard let field = b.aux?.flowFromPrev else { print("  no flow"); return false }
            if ProcessInfo.processInfo.environment["FG_NEURAL_DEBUG"] != nil, let nf = b.aux?.neural {
                let w = nf.flow.width, h = nf.flow.height
                var raw = [Float16](repeating: 0, count: w * h * 4)
                nf.flow.getBytes(&raw, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
                let cx = (sc.roi.x0 + sc.roi.x1) / 2 * w / width, cy = (sc.roi.y0 + sc.roi.y1) / 2 * h / height
                let i = (cy * w + cx) * 4
                print("    flow@centre (model px) A:(\(raw[i]), \(raw[i+1])) B:(\(raw[i+2]), \(raw[i+3]))  corner A:(\(raw[0]), \(raw[1]))")
            }
            renderer.content = sc.content
            for t in [1.0 / 3.0, 0.5] {
                let want = sc.want(t)
                renderer.engine = .neural
                let gn = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                renderer.engine = .classic
                let gc = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let pn = psnr(gn, want, sc.roi), pc = psnr(gc, want, sc.roi)
                let pf = psnr(crossfade(a: sc.a, b: sc.b, t: t), want, sc.roi)
                print(String(format: "  %-44@ %.2f  %7.2f  %7.2f  %7.2f", sc.name as NSString, t, pn, pc, pf))
                if let dir = ProcessInfo.processInfo.environment["FG_SELFTEST_DUMP"], t == 0.5 {
                    let tag = "neural_\(sc.name.prefix(10).replacingOccurrences(of: " ", with: "_"))"
                    let full = (x0: 0, y0: 0, x1: width, y1: height)
                    writePNG(sc.a, full, "\(dir)/\(tag)_A.png", scale: 1)
                    writePNG(sc.b, full, "\(dir)/\(tag)_B.png", scale: 1)
                    writePNG(want, full, "\(dir)/\(tag)_GT.png", scale: 1)
                    print("    roi \(sc.roi)")
                }
                if let dir = ProcessInfo.processInfo.environment["FG_SELFTEST_DUMP"] {
                    let tag = "neural_\(sc.name.prefix(10).replacingOccurrences(of: " ", with: "_"))_t\(Int(t * 100))"
                    let crop = (x0: sc.roi.x0, y0: sc.roi.y0, x1: min(sc.roi.x1, sc.roi.x0 + 1400), y1: min(sc.roi.y1, sc.roi.y0 + 900))
                    writePNG(gn, crop, "\(dir)/\(tag)_neural.png", scale: 1)
                    writePNG(gc, crop, "\(dir)/\(tag)_classic.png", scale: 1)
                    writePNG(want, crop, "\(dir)/\(tag)_want.png", scale: 1)
                    renderer.engine = .neural
                    writePNG(readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)), debugMode: 2), crop,
                             "\(dir)/\(tag)_branch.png", scale: 1)
                    writePNG(readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)), debugMode: 3), crop,
                             "\(dir)/\(tag)_classic_kind.png", scale: 1)
                }
                let pass = sc.name == "static" ? pn >= 45 : pn >= pc - sc.slack
                if !pass { print("    ✗ neural below classic"); ok = false }
            }
        }

        // Timing: shrink + inference per source frame (wall, as Capture sees it), and the warp.
        let a = try makeFrame(device, cache, pixels: hudScene(pan: 0), index: 1, flow: flow)
        let b = try makeFrame(device, cache, pixels: hudScene(pan: 60), index: 2, prevAux: a.aux, flow: flow)
        try attachNeural(neural, a, b)
        var shrinkT: [Double] = [], inferT: [Double] = [], warpT: [Double] = []
        let small = a.aux!.small!
        for i in 0..<40 {
            let t0 = CACurrentMediaTime()
            let sb = neural.shrink(b.texture)!
            let t1 = CACurrentMediaTime()
            neural.recycle(try neural.infer(small, sb))
            let t2 = CACurrentMediaTime()
            if i >= 5 { shrinkT.append(t1 - t0); inferT.append(t2 - t1) }
        }
        renderer.engine = .neural
        renderer.content = .games
        let target = makeTarget(device, forTiming: true)
        for i in 0..<40 {
            let cmd = renderer.makeCommandBuffer()!
            renderer.encode(.interpolate(a, b, flow: b.aux!.flowFromPrev!, t: 0.5), into: target, cmd: cmd)
            cmd.commit(); cmd.waitUntilCompleted()
            if i >= 5 { warpT.append(cmd.gpuEndTime - cmd.gpuStartTime) }
        }
        func ms(_ v: [Double]) -> String {
            let s = v.sorted()
            return String(format: "median %.2f ms, p95 %.2f ms", s[s.count / 2] * 1000, s[Int(Double(s.count) * 0.95)] * 1000)
        }
        print("  timing at \(width)x\(height) (model input \(neural.inputWidth)x\(neural.inputHeight))")
        print("    shrink (GPU, wall)              : \(ms(shrinkT))")
        print("    model (Neural Engine, wall)     : \(ms(inferT))")
        print("    neural warp, whole screen pan   : \(ms(warpT))")
        return ok
    }

    // MARK: Text

    /// Text is where frame generation artifacts are most visible: misaligned warps double strokes,
    /// and coarse motion bleeding onto static text (HUDs, subtitles) makes it wobble.
    static func testText(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                         _ renderer: Renderer) throws -> Bool {
        var ok = true
        // `motion`: the true motion of the moving layer, used for the oracle (perfect-motion warp).
        // `staticMask`: pixels of static content the oracle keeps from A (the HUD text).
        struct Scene { let name: String; let render: (Double) -> [UInt8]; let roi: (x0: Int, y0: Int, x1: Int, y1: Int)
                       let motion: (Double, Double); let staticLayer: Bool; let maxGapToOracle: Double; let minGain: Double }
        let scenes = [
            Scene(name: "page scrolling 37 px/frame", render: { textPage(scroll: 37 * $0) },
                  roi: (x0: 100, y0: 100, x1: width - 100, y1: height - 100), motion: (0, -37), staticLayer: false, maxGapToOracle: 4, minGain: 8),
            Scene(name: "static HUD text, background panning 60 px", render: { hudScene(pan: 60 * $0) },
                  roi: hudRect, motion: (-60, 0), staticLayer: true, maxGapToOracle: 4, minGain: 3),
        ]
        print("\ntext (PSNR dB in the text region; oracle = warp with the exact true motion)")
        print("  scene                                        t     generated  oracle   crossfade  repeat")
        for sc in scenes {
            let pa = sc.render(0), pb = sc.render(1)
            let a = try makeFrame(device, cache, pixels: pa, index: 1, flow: flow)
            let b = try makeFrame(device, cache, pixels: pb, index: 2, prevAux: a.aux, flow: flow)
            guard let field = b.aux?.flowFromPrev else { print("  no flow"); return false }
            print("  [\(sc.name)] global motion: \(b.aux!.globalMotion.map { String(format: "(%.2f, %.2f)", $0.x, $0.y) })")
            for t in [1.0 / 3.0, 0.5] {
                let gt = sc.render(t)
                let gen = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let pg = psnr(gen, gt, sc.roi), pf = psnr(crossfade(a: pa, b: pb, t: t), gt, sc.roi), pr = psnr(pa, gt, sc.roi)
                let orc = oracle(pa, pb, motion: sc.motion, t: t, keepStatic: sc.staticLayer)
                let po = psnr(orc, gt, sc.roi)
                print(String(format: "  %-44@ %.2f   %7.2f   %7.2f   %7.2f   %7.2f", sc.name as NSString, t, pg, po, pf, pr))
                if let dir = ProcessInfo.processInfo.environment["FG_SELFTEST_DUMP"] {
                    let tag = "text_\(sc.name.prefix(4))_t\(Int(t * 100))"
                    let crop = (x0: sc.roi.x0, y0: sc.roi.y0, x1: min(sc.roi.x1, sc.roi.x0 + 1400), y1: min(sc.roi.y1, sc.roi.y0 + 500))
                    writePNG(gen, crop, "\(dir)/\(tag)_gen.png", scale: 1)
                    writePNG(gt, crop, "\(dir)/\(tag)_gt.png", scale: 1)
                    writePNG(diffImage(gen, gt), crop, "\(dir)/\(tag)_diff.png", scale: 1)
                    writePNG(readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)), debugMode: 2), crop,
                             "\(dir)/\(tag)_branch.png", scale: 1)
                }
                // Pass: clearly better than naive methods, and close to what perfect motion achieves.
                if pg < max(pf, pr) + sc.minGain || pg < po - sc.maxGapToOracle { print("    ✗ below threshold"); ok = false }
            }
        }
        return ok
    }

    static let hudRect = (x0: 160, y0: 1460, x1: 1700, y1: 1900)

    // MARK: Content modes

    static let charRect = (x0: 1350, y0: 600, x1: 2250, y1: 1500)

    /// Anime-style frame: painted background panning left by `pan`, and a flat-shaded character that
    /// belongs to the scene (moves with the pan) drawn as `drawing` 0 or 1.
    static func animeScene(pan: Double, drawing: Int) -> [UInt8] {
        var px = hudScene(pan: pan, withText: false)
        draw(into: &px) {
            let cx = 1800 - pan, cy = 1050.0
            NSColor(red: 0.95, green: 0.8, blue: 0.7, alpha: 1).setFill()
            NSColor.black.setStroke()
            let head = NSBezierPath(ovalIn: NSRect(x: cx - 120, y: cy - 330, width: 240, height: 260))
            head.lineWidth = 6; head.fill(); head.stroke()
            NSColor(red: 0.2, green: 0.3, blue: 0.7, alpha: 1).setFill()
            let body = NSBezierPath(roundedRect: NSRect(x: cx - 150, y: cy - 60, width: 300, height: 380), xRadius: 40, yRadius: 40)
            body.lineWidth = 6; body.fill(); body.stroke()
            // The two drawings differ the way consecutive key drawings do: the arm is raised.
            let arm = drawing == 0
                ? NSBezierPath(roundedRect: NSRect(x: cx + 140, y: cy - 20, width: 60, height: 300), xRadius: 25, yRadius: 25)
                : NSBezierPath(roundedRect: NSRect(x: cx + 140, y: cy - 330, width: 60, height: 300), xRadius: 25, yRadius: 25)
            arm.lineWidth = 6; arm.fill(); arm.stroke()
            NSColor.black.setFill()
            let eyeY = drawing == 0 ? cy - 230 : cy - 240
            NSBezierPath(ovalIn: NSRect(x: cx - 60, y: eyeY, width: 28, height: 40)).fill()
            NSBezierPath(ovalIn: NSRect(x: cx + 32, y: eyeY, width: 28, height: 40)).fill()
        }
        return px
    }

    /// Deterministic film grain, different per frame.
    static func addGrain(_ px: [UInt8], seed: UInt32, amplitude: Double) -> [UInt8] {
        var out = px
        out.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let n = (hash(x, y, seed) + hash(x + 7, y + 3, seed &+ 1) - 1.0) * amplitude
                    let i = (y * width + x) * 4
                    for c in 0..<3 { o[i + c] = UInt8(max(0, min(255, Double(o[i + c]) + n * 255))) }
                }
            }
        }
        return out
    }

    static func testContentModes(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                 _ renderer: Renderer) throws -> Bool {
        var ok = true
        print("\ncontent modes (PSNR dB)")

        // Anime: what an anime viewer wants at time t is the background panned by t, and the
        // character as the nearer drawing, carried along with the pan. Full motion interpolation
        // instead morphs the two drawings into an in-between that was never drawn.
        do {
            let pa = animeScene(pan: 0, drawing: 0), pb = animeScene(pan: 40, drawing: 1)
            let a = try makeFrame(device, cache, pixels: pa, index: 1, flow: flow)
            let b = try makeFrame(device, cache, pixels: pb, index: 2, prevAux: a.aux, flow: flow)
            let field = b.aux!.flowFromPrev!
            print("  anime: background pans 40 px, character drawing changes          t     anime-mode  games-mode  repeat")
            for t in [1.0 / 3.0, 0.6] {
                let want = animeScene(pan: 40 * t, drawing: t < 0.5 ? 0 : 1)
                renderer.content = .anime
                let an = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                renderer.content = .games
                let gm = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let roi = charRect
                let pan = psnr(an, want, roi), pgm = psnr(gm, want, roi), pr = psnr(pa, want, roi)
                // Background away from the character: anime mode must still interpolate the pan.
                let bg = (x0: 200, y0: 200, x1: 1100, y1: 1400)
                let pbg = psnr(an, want, bg)
                print(String(format: "    character region                                             %.2f   %7.2f    %7.2f    %7.2f", t, pan, pgm, pr))
                print(String(format: "    background (pan) region                                      %.2f   %7.2f", t, pbg))
                if let dir = ProcessInfo.processInfo.environment["FG_SELFTEST_DUMP"] {
                    let tag = "anime_t\(Int(t * 100))"
                    writePNG(an, roi, "\(dir)/\(tag)_animemode.png")
                    writePNG(gm, roi, "\(dir)/\(tag)_gamesmode.png")
                    writePNG(want, roi, "\(dir)/\(tag)_want.png")
                }
                if pan < pgm + 3 || pan < 30 || pbg < 35 { print("    ✗ below threshold"); ok = false }
            }
        }

        // Movies & shows: film grain (independent per frame) defeats exact colour matching; the
        // video tolerance should keep motion interpolation working.
        do {
            let ca = render(objDX: 0, objDY: 0), cb = render(objDX: 96, objDY: 48)
            let ga = addGrain(ca, seed: 101, amplitude: 0.03), gb = addGrain(cb, seed: 202, amplitude: 0.03)
            let a = try makeFrame(device, cache, pixels: ga, index: 1, flow: flow)
            let b = try makeFrame(device, cache, pixels: gb, index: 2, prevAux: a.aux, flow: flow)
            let field = b.aux!.flowFromPrev!
            print("  movies: object moving 96 px with film grain                       t     video-mode  games-mode  crossfade")
            for t in [1.0 / 3.0, 0.5] {
                let want = render(objDX: 96 * t, objDY: 48 * t)
                renderer.content = .video
                let vd = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                renderer.content = .games
                let gm = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let roi = region(dx: 96, dy: 48)
                let pv = psnr(vd, want, roi), pg = psnr(gm, want, roi), pf = psnr(crossfade(a: ga, b: gb, t: t), want, roi)
                print(String(format: "    moving region                                                %.2f   %7.2f    %7.2f    %7.2f", t, pv, pg, pf))
                if pv < pg - 0.5 || pv < pf + 5 { print("    ✗ below threshold"); ok = false }
            }
        }
        return ok
    }

    /// Bilinear warp of A and B along the exact motion, blended by t. With `keepStatic`, pixels
    /// identical in A and B (the static layer) are copied instead.
    static func oracle(_ a: [UInt8], _ b: [UInt8], motion: (Double, Double), t: Double, keepStatic: Bool) -> [UInt8] {
        var out = a
        func bil(_ px: [UInt8], _ x: Double, _ y: Double, _ c: Int) -> Double {
            let xf = min(max(x - 0.5, 0), Double(width - 1)), yf = min(max(y - 0.5, 0), Double(height - 1))
            let x0 = Int(xf), y0 = Int(yf), x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
            let fx = xf - Double(x0), fy = yf - Double(y0)
            func p(_ x: Int, _ y: Int) -> Double { Double(px[(y * width + x) * 4 + c]) }
            return (p(x0, y0) * (1 - fx) + p(x1, y0) * fx) * (1 - fy) + (p(x0, y1) * (1 - fx) + p(x1, y1) * fx) * fy
        }
        out.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if keepStatic && abs(Int(a[i]) - Int(b[i])) + abs(Int(a[i + 1]) - Int(b[i + 1])) + abs(Int(a[i + 2]) - Int(b[i + 2])) < 3 { continue }
                    let fx = Double(x) + 0.5, fy = Double(y) + 0.5
                    for c in 0..<3 {
                        let va = bil(a, fx - t * motion.0, fy - t * motion.1, c)
                        let vb = bil(b, fx + (1 - t) * motion.0, fy + (1 - t) * motion.1, c)
                        o[i + c] = UInt8((va * (1 - t) + vb * t).rounded())
                    }
                }
            }
        }
        return out
    }

    /// Draws into a BGRA buffer with a top-left origin.
    static func draw(into px: inout [UInt8], _ body: () -> Void) {
        px.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            body()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static let words = ["frame", "generation", "motion", "vector", "occlusion", "latency", "Metal", "pixel",
                        "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "0123456789", "window"]

    /// A document page scrolled up by `scroll` px (dark text on white, like a browser or editor).
    static func textPage(scroll: Double) -> [UInt8] {
        var px = [UInt8](repeating: 255, count: width * height * 4)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor(white: 0.1, alpha: 1)]
        draw(into: &px) {
            let lineH = 40.0
            let first = Int(floor(scroll / lineH)) - 1
            for i in first...(first + Int(Double(height) / lineH) + 2) {
                let y = 40 + Double(i) * lineH - scroll
                var line = String(format: "%04d  ", i)
                for k in 0..<14 { line += words[abs(i &* 7 &+ k &* 13) % words.count] + " " }
                (line as NSString).draw(at: NSPoint(x: 120, y: y), withAttributes: attrs)
            }
        }
        return px
    }

    /// Textured background panning horizontally, with static outlined HUD text on top.
    static func hudScene(pan: Double, withText: Bool = true) -> [UInt8] {
        var px = [UInt8](repeating: 255, count: width * height * 4)
        px.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let v = pattern(Double(x) + 0.5 + pan, Double(y) + 0.5, seed: 11)
                    let i = (y * width + x) * 4
                    buf[i] = UInt8(min(255, (0.5 * v + 0.2) * 255)); buf[i + 1] = UInt8(min(255, (0.7 * v + 0.1) * 255))
                    buf[i + 2] = UInt8(min(255, 0.6 * v * 255)); buf[i + 3] = 255
                }
            }
        }
        if !withText { return px }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 44), .foregroundColor: NSColor.white,
            .strokeColor: NSColor.black, .strokeWidth: -4.0]
        draw(into: &px) {
            let lines = ["HP 100 / 100    AMMO 30 / 120", "Objective: reach the extraction point",
                         "FPS 60   PING 23 ms", "[E] Interact    [R] Reload"]
            for (i, l) in lines.enumerated() {
                (l as NSString).draw(at: NSPoint(x: 200, y: 1500 + i * 90), withAttributes: attrs)
            }
        }
        return px
    }

    // MARK: Pacer

    static func testPacer() -> Bool {
        var ok = true
        func check(_ name: String, _ got: Pacer.Decision?, _ want: Pacer.Decision) {
            if got != want { print("  ✗ pacer \(name): got \(String(describing: got)), want \(want)"); ok = false }
        }
        let times = [0.0, 1.0 / 30, 2.0 / 30]
        let p2 = Pacer(multiplier: 2), p3 = Pacer(multiplier: 3), pa = Pacer(multiplier: 0)
        let i = 1.0 / 30
        check("2x start", p2.decide(times: times, contentTime: i * 0.1), .single(index: 0, kind: .source))
        check("2x mid", p2.decide(times: times, contentTime: i * 0.6), .interpolate(a: 0, b: 1, t: 0.5))
        check("2x 2nd pair", p2.decide(times: times, contentTime: i * 1.7), .interpolate(a: 1, b: 2, t: 0.5))
        check("3x third", p3.decide(times: times, contentTime: i * 0.4), .interpolate(a: 0, b: 1, t: 1.0 / 3))
        check("3x two-thirds", p3.decide(times: times, contentTime: i * 0.7), .interpolate(a: 0, b: 1, t: 2.0 / 3))
        check("auto continuous", pa.decide(times: times, contentTime: i * 0.25), .interpolate(a: 0, b: 1, t: 0.25))
        check("starved", p2.decide(times: times, contentTime: 0.2), .single(index: 2, kind: .held))
        check("too old", p2.decide(times: times, contentTime: -0.1), .single(index: 0, kind: .source))
        print(ok ? "pacer: ok\n" : "pacer: FAILED\n")
        return ok
    }

    // MARK: Scene

    @inline(__always) static func hash(_ x: Int, _ y: Int, _ seed: UInt32) -> Double {
        var h = UInt32(truncatingIfNeeded: x) &* 0x8da6b343 ^ UInt32(truncatingIfNeeded: y) &* 0xd8163841 ^ seed &* 0xcb1ab31f
        h ^= h >> 13; h = h &* 0x5bd1e995; h ^= h >> 15
        return Double(h & 0xffff) / 65535.0
    }

    /// Smooth-ish multi-scale value noise, so the pattern has detail at several scales.
    static func pattern(_ x: Double, _ y: Double, seed: UInt32) -> Double {
        func value(_ s: Double) -> Double {
            let fx = x / s, fy = y / s
            let x0 = Int(floor(fx)), y0 = Int(floor(fy))
            let tx = fx - floor(fx), ty = fy - floor(fy)
            let sx = tx * tx * (3 - 2 * tx), sy = ty * ty * (3 - 2 * ty)
            let a = hash(x0, y0, seed), b = hash(x0 + 1, y0, seed)
            let c = hash(x0, y0 + 1, seed), d = hash(x0 + 1, y0 + 1, seed)
            return (a + (b - a) * sx) * (1 - sy) + (c + (d - c) * sx) * sy
        }
        return 0.5 * value(40) + 0.3 * value(10) + 0.2 * value(3)
    }

    /// BGRA8 image with the object displaced by (objDX, objDY).
    static func render(objDX: Double, objDY: Double) -> [UInt8] {
        var px = [UInt8](repeating: 255, count: width * height * 4)
        let ox = Double(objOrigin.x) + objDX, oy = Double(objOrigin.y) + objDY
        px.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let fx = Double(x) + 0.5, fy = Double(y) + 0.5
                    let lx = fx - ox, ly = fy - oy
                    var r: Double, g: Double, b: Double
                    if lx >= 0 && ly >= 0 && lx < Double(objSize.w) && ly < Double(objSize.h) {
                        let v = pattern(lx, ly, seed: 7)
                        r = 0.9 * v + 0.1; g = 0.5 * v + 0.2; b = 0.2 * v
                    } else {
                        let v = pattern(fx, fy, seed: 3)
                        r = 0.25 * v; g = 0.45 * v + 0.05; b = 0.6 * v + 0.1
                    }
                    buf[i] = UInt8(min(255, b * 255)); buf[i + 1] = UInt8(min(255, g * 255))
                    buf[i + 2] = UInt8(min(255, r * 255)); buf[i + 3] = 255
                }
            }
        }
        return px
    }

    static func makeFrame(_ device: MTLDevice, _ cache: CVMetalTextureCache, objDX: Double, objDY: Double,
                          index: UInt64, prevAux: FrameAux? = nil, flow: FlowEstimator? = nil) throws -> CapturedFrame {
        try makeFrame(device, cache, pixels: render(objDX: objDX, objDY: objDY), index: index, prevAux: prevAux, flow: flow)
    }

    /// Source texture of each aux created by makeFrame (selftest-only bookkeeping for change masks).
    nonisolated(unsafe) static var prevTexture: [ObjectIdentifier: MTLTexture] = [:]

    static func makeFrame(_ device: MTLDevice, _ cache: CVMetalTextureCache, pixels: [UInt8],
                          index: UInt64, prevAux: FrameAux? = nil, flow: FlowEstimator? = nil) throws -> CapturedFrame {
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { throw FGError("pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        let dst = CVPixelBufferGetBaseAddress(pb)!
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        pixels.withUnsafeBytes { src in
            for y in 0..<height {
                memcpy(dst + y * rowBytes, src.baseAddress! + y * width * 4, width * 4)
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        var cvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, width, height, 0, &cvTex)
        guard let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { throw FGError("texture") }
        var aux: FrameAux?
        if let flow {
            var mask: MTLTexture?
            if let prevTex = prevAux.flatMap({ prevTexture[ObjectIdentifier($0)] }) {
                mask = try ChangeDetector(device: device, pool: flow.pool).compare(prevTex, tex).mask
            }
            aux = flow.process(frame: tex, prev: prevAux, changeMask: mask).0
            prevTexture[ObjectIdentifier(aux!)] = tex
        }
        return CapturedFrame(index: index, pixelBuffer: pb, cvTexture: cvTex, texture: tex,
                             displayTime: Double(index) / 30, arrivalTime: 0, aux: aux)
    }

    /// `forTiming`: private storage like a real drawable (shared storage is slower to render to).
    static func makeTarget(_ device: MTLDevice, forTiming: Bool = false) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = forTiming ? .private : .shared
        return device.makeTexture(descriptor: d)!
    }

    static func readback(_ device: MTLDevice, _ renderer: Renderer, _ job: Renderer.Job, debugMode: Int32? = nil) -> [UInt8] {
        let target = makeTarget(device)
        let cmd = renderer.makeCommandBuffer()!
        renderer.encode(job, into: target, cmd: cmd, debugMode: debugMode)
        cmd.commit(); cmd.waitUntilCompleted()
        var out = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&out, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return out
    }

    /// Median motion vector (full-res px) over the object's interior.
    static func sampleFlow(_ device: MTLDevice, _ fields: (a: MTLTexture, b: MTLTexture), renderer: Renderer) -> (x: Double, y: Double) {
        let field = fields.a
        // Copy the private flow texture to a shared one for readback.
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: field.width, height: field.height, mipmapped: false)
        d.storageMode = .shared
        let shared = device.makeTexture(descriptor: d)!
        let cmd = renderer.makeCommandBuffer()!
        let blit = cmd.makeBlitCommandEncoder()!
        blit.copy(from: field, to: shared)
        blit.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        var raw = [Float16](repeating: 0, count: field.width * field.height * 4)
        shared.getBytes(&raw, bytesPerRow: field.width * 8, from: MTLRegionMake2D(0, 0, field.width, field.height), mipmapLevel: 0)
        let sx = Double(width) / Double(field.width), sy = Double(height) / Double(field.height)
        // Interior of the object's position in A (field a lives on A's grid), inset to avoid edges.
        var xs: [Double] = [], ys: [Double] = []
        let x0 = Int(Double(objOrigin.x + 120) / sx), x1 = Int(Double(objOrigin.x + objSize.w - 120) / sx)
        let y0 = Int(Double(objOrigin.y + 100) / sy), y1 = Int(Double(objOrigin.y + objSize.h - 100) / sy)
        for y in y0..<y1 { for x in x0..<x1 {
            let i = (y * field.width + x) * 4
            xs.append(Double(raw[i]) * sx); ys.append(Double(raw[i + 1]) * sy)
        } }
        xs.sort(); ys.sort()
        return (xs[xs.count / 2], ys[ys.count / 2])
    }

    static func diffImage(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = a
        for i in stride(from: 0, to: a.count, by: 4) {
            for c in 0..<3 { out[i + c] = UInt8(min(255, 4 * abs(Int(a[i + c]) - Int(b[i + c])))) }
            out[i + 3] = 255
        }
        return out
    }

    /// Writes the region of a BGRA buffer as a PNG, downscaled by `scale`.
    static func writePNG(_ px: [UInt8], _ r: (x0: Int, y0: Int, x1: Int, y1: Int), _ path: String, scale: Int = 2) {
        let w = (r.x1 - r.x0) / scale, h = (r.y1 - r.y0) / scale
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let si = ((r.y0 + y * scale) * width + (r.x0 + x * scale)) * 4, di = (y * w + x) * 4
            rgba[di] = px[si + 2]; rgba[di + 1] = px[si + 1]; rgba[di + 2] = px[si]
        } }
        let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let img = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }

    static func crossfade(a: [UInt8], b: [UInt8], t: Double) -> [UInt8] {
        var out = a
        for i in 0..<out.count { out[i] = UInt8((Double(a[i]) * (1 - t) + Double(b[i]) * t).rounded()) }
        return out
    }

    /// Union of the object's A and B rectangles, padded.
    static func region(dx: Int, dy: Int) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        let pad = 16
        return (max(0, objOrigin.x + min(0, dx) - pad), max(0, objOrigin.y + min(0, dy) - pad),
                min(width, objOrigin.x + objSize.w + max(0, dx) + pad),
                min(height, objOrigin.y + objSize.h + max(0, dy) + pad))
    }

    static func psnr(_ a: [UInt8], _ b: [UInt8], _ r: (x0: Int, y0: Int, x1: Int, y1: Int)) -> Double {
        var se = 0.0, n = 0
        for y in r.y0..<r.y1 { for x in r.x0..<r.x1 {
            let i = (y * width + x) * 4
            for c in 0..<3 { let d = Double(a[i + c]) - Double(b[i + c]); se += d * d }
            n += 3
        } }
        let mse = se / Double(max(n, 1))
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }
}
