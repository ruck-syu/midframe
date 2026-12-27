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
            let measured = sampleFlow(field.a, renderer: renderer)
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
        let neural: NeuralFlow?
        do { neural = try NeuralFlow(device: device) } catch {
            print("\npipelined flow and neural engine: skipped (\(error))")
            neural = nil
        }
        if let neural {
            ok = try testPipelinedFlow(device, cache, flow, neural) && ok
            ok = try testNeural(device, cache, flow, renderer, neural: neural) && ok
        }
        ok = try testThirdPersonCharacter(device, cache, flow, renderer, neural: neural) && ok
        ok = try testNV12Pipeline(device, cache, flow, renderer, neural: neural) && ok
        ok = try testWave1Features(device, cache, flow, renderer, neural: neural) && ok
        renderer.content = .games
        renderer.engine = .classic

        // Timing.
        let pixelsA = render(objDX: 0, objDY: 0), pixelsB = render(objDX: 96, objDY: 48)
        let a = try makeFrame(device, cache, pixels: pixelsA, index: 1)
        let b = try makeFrame(device, cache, pixels: pixelsB, index: 2)
        let nvA = try makeNV12(cache, pixels: pixelsA), nvB = try makeNV12(cache, pixels: pixelsB)
        let nvDuplicate = try makeNV12(cache, pixels: pixelsA)
        let duplicate = try makeFrame(device, cache, pixels: pixelsA, index: 3)
        ok = try testChangeDetector(device, cache, flow, a, b, duplicate, nvA, nvDuplicate) && ok
        var aux = flow.process(frame: a.texture, prev: nil).0
        var lightweightAux = aux
        var nvAux = flow.process(frame: nvA.input, prev: nil).0
        var flowTimes: [Double] = []
        var lightweightFlowTimes: [Double] = []
        var nvFlowTimes: [Double] = []
        for i in 0..<40 {
            let texture = (i % 2 == 0 ? b : a).texture
            // Measure the flow passes on the same frames, excluding model input preparation.
            // Give both timing paths the first dispatch in each direction equally often.
            let lightweightFirst = (i / 2).isMultiple(of: 2)
            for isLightweight in [lightweightFirst, !lightweightFirst] {
                if isLightweight {
                    var gpu = 0.0
                    let (next, pending) = flow.processPipelined(
                        frame: .bgra(texture), prev: lightweightAux, changeMask: nil, neural: nil,
                        subpixel: false, lightweightFlow: true) { gpu = $0 }
                    pending?.wait()
                    guard next.flowFromPrev != nil else { throw FGError("lightweight flow timing produced no field") }
                    lightweightAux = next
                    if i >= 5 { lightweightFlowTimes.append(gpu) }
                } else {
                    let (next, gpu) = flow.process(frame: texture, prev: aux)
                    aux = next
                    if i >= 5 { flowTimes.append(gpu) }
                }
            }

            let (nvNext, nvGPU) = flow.process(frame: (i % 2 == 0 ? nvB : nvA).input, prev: nvAux)
            nvAux = nvNext
            if i >= 5 { nvFlowTimes.append(nvGPU) }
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
        let scalar = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue, coalesced: false)
        let quad = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
        let prevBGRA = ta.aux!.copy!
        let prevNV12Aux = flow.process(frame: nvA.input, prev: nil).0
        guard let prevNV12 = prevNV12Aux.retainNV12() else { throw FGError("missing previous NV12 planes") }
        let comparisons: [() -> MTLTexture?] = [
            { detector.compare(a.texture, b.texture).mask },
            { scalar.compare(prevBGRA, b.texture).mask },
            { quad.compare(prevBGRA, b.texture).mask },
            { scalar.compare(prevBGRA, duplicate.texture).mask },
            { quad.compare(prevBGRA, duplicate.texture).mask },
            { detector.compareNV12(yA: prevNV12.y, cbcrA: prevNV12.cbcr, yB: nvB.y, cbcrB: nvB.cbcr).mask },
            { detector.compareNV12(yA: prevNV12.y, cbcrA: prevNV12.cbcr,
                                   yB: nvDuplicate.y, cbcrB: nvDuplicate.cbcr).mask },
        ]
        var diffTimes = [[Double]](repeating: [], count: comparisons.count)
        for i in 0..<125 {
            // Rotate the order to avoid always timing one kernel first after a wait.
            for j in comparisons.indices {
                let k = (i + j) % comparisons.count
                let start = CACurrentMediaTime()
                if let mask = comparisons[k]() { detector.recycle(mask) }
                if i >= 5 { diffTimes[k].append(CACurrentMediaTime() - start) }
            }
        }
        withExtendedLifetime((a, b, duplicate, nvA, nvB, nvDuplicate, ta, prevNV12.token)) {}
        func ms(_ v: [Double]) -> String {
            let s = v.sorted()
            return String(format: "median %.2f ms, p95 %.2f ms", s[s.count / 2] * 1000, s[Int(Double(s.count) * 0.95)] * 1000)
        }
        print("\nGPU timing at \(width)x\(height)")
        print("  pyramid + flow (once per source frame): \(ms(flowTimes))")
        print("  pyramid + flow, lightweight (Games neural): \(ms(lightweightFlowTimes))")
        print("  pyramid + flow, NV12 (includes conversion): \(ms(nvFlowTimes))")
        print("  warp + blend, object moving 96 px     : \(ms(warpTimes))")
        print("  warp + blend, whole screen panning    : \(ms(panTimes))")
        print("  warp, static content                  : \(ms(staticTimes))")
        print("  change detection (per raw delivery, wall): \(ms(diffTimes[0]))")
        print("  change detection, BGRA changed (wall)   : scalar \(ms(diffTimes[1])); quad \(ms(diffTimes[2]))")
        print("  change detection, BGRA duplicate (wall) : scalar \(ms(diffTimes[3])); quad \(ms(diffTimes[4]))")
        print("  change detection, NV12 changed (wall)   : \(ms(diffTimes[5]))")
        print("  change detection, NV12 duplicate (wall) : \(ms(diffTimes[6]))")

        print(ok ? "\nPASS" : "\nFAIL")
        return ok
    }

    // MARK: Quality gate, HUD lock, HDR and replay

    static func testWave1Features(_ device: MTLDevice, _ cache: CVMetalTextureCache,
                                  _ flow: FlowEstimator, _ renderer: Renderer, neural: NeuralFlow?) throws -> Bool {
        print("\nquality gate, HUD lock, HDR and replay")
        let detector = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
        renderer.content = .games
        renderer.engine = .classic
        var ok = try testQualityGate(device, cache, flow, detector: detector, neural: neural)
        ok = try testHUDMask(device, cache, flow, renderer, detector: detector) && ok
        ok = try testHDR(device, flow, detector: detector) && ok
        ok = try testDumpReplay(device, flow, renderer, detector: detector) && ok
        ok = try testWave3Features(device: device, flow: flow, neural: neural) && ok
        return ok
    }

    // MARK: Wave 3

    private static func testWave3Features(device: MTLDevice, flow: FlowEstimator, neural: NeuralFlow?) throws -> Bool {
        print("\nWave 3 GPU checks")
        try testFusedQualityGate(device, flow)
        print("  fused quality gate and HUD: flash, recovery and eight-pair HUD lock match standalone")
        let hdrOK: Bool
        if let neural {
            hdrOK = try testNeuralHDRShrink(device, neural)
        } else {
            hdrOK = NeuralFlow.locateModel(content: nil) == nil
            print(hdrOK ? "  neural HDR shrink: skipped (MidNet unavailable)"
                        : "  neural HDR shrink: FAILED to initialize the available MidNet model")
        }
        let fallbackOK = try testNeuralConfidenceFallback(device, flow)
        let learnedFallbackOK = try testLearnedConfidenceFallback(device, flow)
        let darkForegroundOK = try testDarkNeuralForeground(device, flow)
        return hdrOK && fallbackOK && learnedFallbackOK && darkForegroundOK
    }

    private static func testFusedQualityGate(_ device: MTLDevice, _ flow: FlowEstimator) throws {
        let w = 48, h = 32
        let hudX = 4..<12, hudY = 6..<14
        let hudCenter = 10 * w + 8
        let backgroundCenter = 16 * w + 24
        let fusedGate = try QualityGate(device: device, queue: flow.queue)
        let standaloneGate = try QualityGate(device: device, queue: flow.queue)
        let fusedHUD = try HUDMaskTracker(device: device, pool: flow.pool, queue: flow.queue)
        let standaloneHUD = try HUDMaskTracker(device: device, pool: flow.pool, queue: flow.queue)
        let motion = [SIMD4<Float16>](repeating: SIMD4(1, 0, 0, 0), count: w * h)
        let field = try makeWave3Texture(device, .rgba16Float, w, h, motion)

        typealias Scene = (luma: MTLTexture, pixels: [UInt8])
        func scene(pan: Int, flash: Bool = false) throws -> Scene {
            var pixels = [UInt8](repeating: 255, count: w * h)
            if !flash {
                for y in 0..<h {
                    for x in 0..<w {
                        // Shift alternating luma columns one grid cell per pair under a fixed HUD.
                        let background: UInt8 = (x + pan).isMultiple(of: 2) ? 32 : 96
                        pixels[y * w + x] = hudX.contains(x) && hudY.contains(y) ? 160 : background
                    }
                }
            }
            return (try makeWave3Texture(device, .r8Unorm, w, h, pixels), pixels)
        }

        func check(_ a: Scene, _ b: Scene, label: String, gated: Bool, flash: Bool = false,
                   locked: Bool = false) throws {
            let changed = zip(a.pixels, b.pixels).map { $0 == $1 ? UInt8(0) : 255 }
            let changes = try makeWave3Texture(device, .r8Unorm, w, h, changed)
            let changedCount = changed.reduce(0) { $0 + ($1 == 0 ? 0 : 1) }
            let fraction = Double(changedCount) / Double(changed.count)
            let fused = fusedGate.evaluateAndTrackHUD(hudTracker: fusedHUD, prevLuma: a.luma, curLuma: b.luma,
                                                      flowA: field, flowB: field, neuralFlow: nil, changeMask: changes,
                                                      changedFraction: fraction, hasDominantMotion: true,
                                                      content: .games, evaluateGate: true)
            let expected = standaloneGate.evaluate(prevLuma: a.luma, curLuma: b.luma, flowA: field, flowB: field,
                                                   neuralFlow: nil, changeMask: changes, changedFraction: fraction,
                                                   hasDominantMotion: true, content: .games)
            let standaloneMask = standaloneHUD.update(prevLuma: a.luma, curLuma: b.luma, changeMask: changes,
                                                      changedFraction: fraction, hasDominantMotion: true)
            defer {
                if let mask = fused.hudMask { flow.pool.recycle(mask) }
                if let mask = standaloneMask { flow.pool.recycle(mask) }
            }
            guard let assessment = fused.assessment, let mask = fused.hudMask, let standaloneMask else {
                throw FGError("Wave 3 \(label): quality gate or HUD GPU pass produced no result")
            }
            guard assessment.shouldGate == gated, assessment.isFadeOrFlash == flash,
                  assessment.shouldGate == expected.shouldGate, assessment.isFadeOrFlash == expected.isFadeOrFlash,
                  assessment.meanLumaDelta == expected.meanLumaDelta,
                  assessment.lowConfidenceFraction == expected.lowConfidenceFraction else {
                throw FGError("Wave 3 \(label): unexpected quality gate assessment \(assessment), standalone \(expected)")
            }
            let fusedBytes = try readBytes(mask, bytesPerPixel: 1, queue: flow.queue)
            let standaloneBytes = try readBytes(standaloneMask, bytesPerPixel: 1, queue: flow.queue)
            guard fusedBytes == standaloneBytes, fusedBytes[hudCenter] == (locked ? 255 : 0),
                  fusedBytes[backgroundCenter] == 0 else {
                throw FGError("Wave 3 \(label): unexpected HUD mask (HUD \(fusedBytes[hudCenter]), "
                              + "background \(fusedBytes[backgroundCenter]), matches standalone \(fusedBytes == standaloneBytes))")
            }
        }

        let a = try scene(pan: 0), b = try scene(pan: 1), flash = try scene(pan: 2, flash: true)
        try check(a, b, label: "clean pan", gated: false)
        try check(b, flash, label: "flash", gated: true, flash: true)
        try check(a, b, label: "first recovery pair", gated: true)
        try check(b, a, label: "second recovery pair", gated: false)

        fusedHUD.reset()
        standaloneHUD.reset()
        for pair in 1...8 {
            let odd = !pair.isMultiple(of: 2)
            try check(odd ? a : b, odd ? b : a, label: "HUD pair \(pair)", gated: false, locked: pair == 8)
        }
    }

    private static func testNeuralHDRShrink(_ device: MTLDevice, _ neural: NeuralFlow) throws -> Bool {
        let w = 16, h = 16
        func shrinkGray(_ linear: Float16) throws -> UInt8 {
            let pixels = [SIMD4<Float16>](repeating: SIMD4(linear, linear, linear, 1), count: w * h)
            let texture = try makeWave3Texture(device, .rgba16Float, w, h, pixels)
            guard let buffer = neural.shrink(texture),
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                throw FGError("Wave 3: cannot read neural HDR shrink output at \(linear)")
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                throw FGError("Wave 3: missing neural HDR shrink buffer bytes")
            }
            let x = CVPixelBufferGetWidth(buffer) / 2, y = CVPixelBufferGetHeight(buffer) / 2
            let texel = base.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
            guard texel[0] == texel[1], texel[1] == texel[2], texel[3] == 255 else {
                throw FGError("Wave 3: expected opaque gray from neural HDR shrink at \(linear)")
            }
            return texel[0]
        }
        let shadow = try shrinkGray(0.05), knee = try shrinkGray(0.75)
        let diffuseWhite = try shrinkGray(1), highlight = try shrinkGray(3)
        let ok = (55...75).contains(shadow) && (221...229).contains(knee)
            && (232...246).contains(diffuseWhite) && (247...254).contains(highlight)
        print("  neural HDR shrink: gray values \(shadow), \(knee), \(diffuseWhite), \(highlight) "
              + "for linear 0.05, 0.75, 1, 3 (\(ok ? "ok" : "FAILED"))")
        return ok
    }

    private static func testNeuralConfidenceFallback(_ device: MTLDevice, _ flow: FlowEstimator) throws -> Bool {
        let w = 96, h = 64
        let bX = 36..<56, objectY = 16..<40
        var aPixels = [SIMD4<UInt8>](repeating: SIMD4(0, 0, 208, 255), count: w * h)
        var bPixels = [SIMD4<UInt8>](repeating: SIMD4(245, 30, 0, 255), count: w * h)
        for y in objectY {
            for x in bX {
                aPixels[y * w + x - 20] = SIMD4(0, 0, 240, 255)
                bPixels[y * w + x] = SIMD4(48, 80, 0, 255)
            }
        }
        let aTexture = try makeWave3Texture(device, .bgra8Unorm, w, h, aPixels)
        let bTexture = try makeWave3Texture(device, .bgra8Unorm, w, h, bPixels)
        let nw = w / 4, nh = h / 4
        // The 5 model-pixel inconsistency reaches full penalty even at 1:1 model scale.
        let badFlow = [SIMD4<Float16>](repeating: SIMD4(2.5, 0, 2.5, 0), count: nw * nh)
        let neuralFlow = try makeWave3Texture(device, .rgba16Float, nw, nh, badFlow)
        let neuralMask = try makeWave3Texture(device, .r8Unorm, nw, nh, [UInt8](repeating: 128, count: nw * nh))
        let fw = w / FlowEstimator.baseDownscale, fh = h / FlowEstimator.baseDownscale
        let zeroFlow = try makeWave3Texture(device, .rgba16Float, fw, fh,
                                            [SIMD4<Float16>](repeating: .zero, count: fw * fh))
        let a = CapturedFrame(index: 0, texture: aTexture, displayTime: 0, arrivalTime: 0, aux: nil)
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.engine = .neural
        renderer.content = .games

        func check(_ label: String, globals: [SIMD2<Float>], expectedOffset: Int) throws -> Bool {
            let aux = FrameAux(pyramid: [], flowFromPrev: nil, tiles: nil, tileCount: 0, tileSetID: 0,
                               globalMotion: globals, pool: flow.pool)
            aux.neural = (neuralFlow, neuralMask)
            let b = CapturedFrame(index: 1, texture: bTexture, displayTime: 1.0 / 60, arrivalTime: 0, aux: aux)
            let job = Renderer.Job.interpolate(a, b, flow: (zeroFlow, zeroFlow), t: 0.5)
            let branch = try Eval.render(device, renderer, job, w, h, debugMode: DebugView.branch.mode)
            let normal = try Eval.render(device, renderer, job, w, h, debugMode: DebugView.off.mode)

            // Straddle B's object edge so a missed pan shifts visibly different pixels.
            let sampleX = 32..<40, sampleY = 20..<28
            var pinkCount = 0, maxError = 0
            for y in sampleY {
                for x in sampleX {
                    let pixel = y * w + x, i = pixel * 4
                    if branch[i + 2] > 235, (45...85).contains(branch[i + 1]), (175...210).contains(branch[i]) {
                        pinkCount += 1
                    }
                    for channel in 0..<3 {
                        let expected = bPixels[pixel + expectedOffset][channel]
                        maxError = max(maxError, abs(Int(normal[i + channel]) - Int(expected)))
                    }
                }
            }
            let sampleCount = sampleX.count * sampleY.count
            let i = (sampleY.lowerBound * w + sampleX.lowerBound) * 4
            let ok = pinkCount == sampleCount && maxError <= 2
            print("  neural confidence fallback (\(label)): \(pinkCount)/\(sampleCount) pink pixels, "
                  + "sample RGB \(branch[i + 2]),\(branch[i + 1]),\(branch[i]), "
                  + "max B error \(maxError) (\(ok ? "ok" : "FAILED"))")
            return ok
        }

        let stationaryOK = try check("stationary", globals: [], expectedOffset: 0)
        let panOK = try check("pan", globals: [SIMD2(-16, 0), SIMD2(8, 0)], expectedOffset: 4)
        return stationaryOK && panOK
    }

    private static func testLearnedConfidenceFallback(_ device: MTLDevice, _ flow: FlowEstimator) throws -> Bool {
        let w = 48, h = 32
        // The left half favors the model. The right half has a clean classic match that qualifies for tier 1.
        let aRow = [SIMD4<UInt8>](repeating: SIMD4(0, 0, 204, 255), count: w / 2)
                 + [SIMD4<UInt8>](repeating: SIMD4(64, 64, 64, 255), count: w / 2)
        let bRow = [SIMD4<UInt8>](repeating: SIMD4(240, 40, 0, 255), count: w / 2)
                 + [SIMD4<UInt8>](repeating: SIMD4(70, 70, 70, 255), count: w / 2)
        let aTexture = try makeWave3Texture(device, .bgra8Unorm, w, h, (0..<h).flatMap { _ in aRow })
        let bTexture = try makeWave3Texture(device, .bgra8Unorm, w, h, (0..<h).flatMap { _ in bRow })
        let a = CapturedFrame(index: 0, texture: aTexture, displayTime: 0, arrivalTime: 0, aux: nil)
        let nw = w / 4, nh = h / 4
        let zeroFlow = try makeWave3Texture(device, .rgba16Float, nw, nh,
                                            [SIMD4<Float16>](repeating: .zero, count: nw * nh))
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.engine = .neural
        renderer.content = .games

        func render(confidence: Float16?) throws -> (branch: [UInt8], normal: [UInt8]) {
            let mask: MTLTexture
            if let confidence {
                let values = [SIMD2<Float16>](repeating: SIMD2(Float16(128.0 / 255.0), confidence), count: nw * nh)
                mask = try makeWave3Texture(device, .rg16Float, nw, nh, values)
            } else {
                mask = try makeWave3Texture(device, .r8Unorm, nw, nh, [UInt8](repeating: 128, count: nw * nh))
            }
            let aux = FrameAux(pyramid: [], flowFromPrev: nil, tiles: nil, tileCount: 0, tileSetID: 0,
                               globalMotion: [], pool: flow.pool)
            aux.neural = (zeroFlow, mask)
            let b = CapturedFrame(index: 1, texture: bTexture, displayTime: 1.0 / 60, arrivalTime: 0, aux: aux)
            let job = Renderer.Job.interpolate(a, b, flow: (zeroFlow, zeroFlow), t: 0.5)
            return (try Eval.render(device, renderer, job, w, h, debugMode: DebugView.branch.mode),
                    try Eval.render(device, renderer, job, w, h, debugMode: DebugView.off.mode))
        }

        func maxError(_ pixels: [UInt8], x: Int, rgb: SIMD3<UInt8>) -> Int {
            var error = 0
            for y in (h / 2 - 4)..<(h / 2 + 4) {
                for x in (x - 4)..<(x + 4) {
                    let i = (y * w + x) * 4
                    for c in 0..<3 {
                        error = max(error, abs(Int(pixels[i + 2 - c]) - Int(rgb[c])))
                    }
                }
            }
            return error
        }

        let low = try render(confidence: 0.05)
        let upgraded = try render(confidence: 0.88)
        let high = try render(confidence: 1)
        let legacy = try render(confidence: nil)
        let left = w / 4, right = 3 * w / 4
        let modelPinkError = maxError(low.branch, x: left, rgb: SIMD3(255, 64, 191))
        let modelFallbackError = maxError(low.normal, x: left, rgb: SIMD3(0, 40, 240))
        let modelBranchError = maxError(upgraded.branch, x: left, rgb: SIMD3(0, 153, 0))
        let upgradedMatches = upgraded.normal == high.normal
        let classicBranchError = maxError(low.branch, x: right, rgb: SIMD3(51, 102, 255))
        let classicBlendError = maxError(low.normal, x: right, rgb: SIMD3(repeating: 67))
        let legacyMatches = legacy.normal == high.normal && legacy.branch == high.branch
        let ok = modelPinkError == 0 && modelFallbackError == 0 && modelBranchError == 0 && upgradedMatches
            && classicBranchError == 0 && classicBlendError == 0 && legacyMatches
        print("  learned confidence fallback: model pink / frame B errors \(modelPinkError)/\(modelFallbackError), "
              + "0.88 model branch error \(modelBranchError), bit-exact at 0.88: \(upgradedMatches), "
              + "classic blue / blend errors \(classicBranchError)/\(classicBlendError), "
              + "legacy bit-exact: \(legacyMatches) (\(ok ? "ok" : "FAILED"))")
        return ok
    }

    private static func testDarkNeuralForeground(_ device: MTLDevice, _ flow: FlowEstimator) throws -> Bool {
        let w = 96, h = 64, x = 48, y = 24
        let nw = w / 4, nh = h / 4
        let fw = w / FlowEstimator.baseDownscale, fh = h / FlowEstimator.baseDownscale
        let renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        let confidence = [SIMD2<Float16>](repeating: SIMD2(0.5, 0.88), count: nw * nh)
        let mask = try makeWave3Texture(device, .rg16Float, nw, nh, confidence)

        func check(_ name: String, classic: Int, modelA: Int, modelB: Int, centerB: UInt8) throws -> Bool {
            func gray(_ value: UInt8) -> SIMD4<UInt8> { SIMD4(value, value, value, 255) }
            var aRow = [SIMD4<UInt8>](repeating: gray(8), count: w)
            var bRow = aRow
            aRow[x + modelA] = gray(36)
            bRow[x + modelB] = gray(40)
            bRow[x] = gray(centerB)
            if centerB == 8 { bRow[x + classic] = gray(40) }
            let ta = try makeWave3Texture(device, .bgra8Unorm, w, h, (0..<h).flatMap { _ in aRow })
            let tb = try makeWave3Texture(device, .bgra8Unorm, w, h, (0..<h).flatMap { _ in bRow })
            let vectors = SIMD4<Float16>(Float16(modelA), 0, Float16(modelB), 0)
            let neural = try makeWave3Texture(device, .rgba16Float, nw, nh,
                                              [SIMD4<Float16>](repeating: vectors, count: nw * nh))
            let v = SIMD4<Float16>(Float16(classic) / Float16(FlowEstimator.baseDownscale), 0, 0, 0)
            let classicField = try makeWave3Texture(device, .rgba16Float, fw, fh,
                                                   [SIMD4<Float16>](repeating: v, count: fw * fh))
            let a = CapturedFrame(index: 0, texture: ta, displayTime: 0, arrivalTime: 0, aux: nil)
            let aux = FrameAux(pyramid: [], flowFromPrev: nil, tiles: nil, tileCount: 0, tileSetID: 0,
                               globalMotion: [SIMD2(Float(classic), 0)], pool: flow.pool)
            aux.neural = (neural, mask)
            let b = CapturedFrame(index: 1, texture: tb, displayTime: 1.0 / 30, arrivalTime: 0, aux: aux)
            let job = Renderer.Job.interpolate(a, b, flow: (classicField, classicField), t: 0.5)
            let normal = try Eval.render(device, renderer, job, w, h, debugMode: DebugView.off.mode)
            let branch = try Eval.render(device, renderer, job, w, h, debugMode: DebugView.branch.mode)
            let i = (y * w + x) * 4
            let ok = normal[i..<(i + 3)].allSatisfy { abs(Int($0) - 38) <= 1 }
                && branch[i..<(i + 3)].elementsEqual([0, 153, 0])
            print("  dark neural foreground (\(name)): \(Array(normal[i..<(i + 3)])), \(ok ? "ok" : "FAILED")")
            return ok
        }

        let conflicting = try check("conflicting motion", classic: -24, modelA: -4, modelB: 4, centerB: 12)
        let stationary = try check("flat overlap", classic: -24, modelA: -4, modelB: 4, centerB: 8)
        let displaced = try check("matching motion, different samples", classic: 8, modelA: -9, modelB: -1, centerB: 12)
        return conflicting && stationary && displaced
    }

    private static func makeWave3Texture<Pixel>(_ device: MTLDevice, _ format: MTLPixelFormat,
                                                _ w: Int, _ h: Int, _ pixels: [Pixel]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw FGError("Wave 3: cannot allocate \(format) fixture")
        }
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: w * MemoryLayout<Pixel>.stride)
        }
        return texture
    }

    private static func preparedFrame(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                      pixels: [UInt8], index: UInt64, prev: CapturedFrame? = nil) throws -> CapturedFrame {
        let frame = try makeFrame(device, cache, pixels: pixels, index: index)
        let aux = flow.process(frame: frame.texture, prev: prev?.aux).0
        return CapturedFrame(index: index, pixelBuffer: frame.pixelBuffer, cvTexture: frame.cvTexture,
                             texture: frame.texture, displayTime: frame.displayTime, arrivalTime: 0, aux: aux)
    }

    private static func testQualityGate(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                        detector: ChangeDetector, neural: NeuralFlow?) throws -> Bool {
        let gate = try QualityGate(device: device, queue: flow.queue)
        let a = try preparedFrame(device, cache, flow, pixels: hudScene(pan: 0), index: 0)
        let b = try preparedFrame(device, cache, flow, pixels: hudScene(pan: 60), index: 1, prev: a)
        if let neural { try attachNeural(neural, a, b) }
        let white = [UInt8](repeating: 255, count: width * height * 4)
        let flash = try preparedFrame(device, cache, flow, pixels: white, index: 2, prev: b)

        func assess(_ a: CapturedFrame, _ b: CapturedFrame) throws -> QualityGate.Assessment {
            guard let aLuma = a.aux?.retainLumaLevel0(), let aux = b.aux,
                  let bLuma = aux.retainLumaLevel0(), let fields = aux.flowFromPrev else {
                throw FGError("missing flow or luma for quality gate")
            }
            let comparison = detector.compare(a.texture, b.texture)
            guard let mask = comparison.mask else { throw FGError("missing quality gate change mask") }
            defer { detector.recycle(mask) }
            return withExtendedLifetime((aLuma.token, bLuma.token)) {
                gate.evaluate(prevLuma: aLuma.texture, curLuma: bLuma.texture, flowA: fields.a, flowB: fields.b,
                              neuralFlow: aux.neural?.flow, changeMask: mask,
                              changedFraction: Double(comparison.changedBlocks) / Double(mask.width * mask.height),
                              hasDominantMotion: aux.globalMotion.contains { hypot($0.x, $0.y) >= 0.5 },
                              content: .games)
            }
        }

        let clean = try assess(a, b)
        let flashed = try assess(b, flash)
        let firstRecovery = try assess(a, b)
        let secondRecovery = try assess(a, b)
        let cleanOK = !clean.shouldGate && !clean.isFadeOrFlash
        let flashOK = flashed.shouldGate && flashed.isFadeOrFlash && flashed.meanLumaDelta > 0.25
        let recoveryOK = firstRecovery.shouldGate && !firstRecovery.isFadeOrFlash
            && !secondRecovery.shouldGate && !secondRecovery.isFadeOrFlash
        print("  quality gate: clean \(cleanOK ? "ok" : "FAILED"), flash \(flashOK ? "ok" : "FAILED"), "
              + "two-pair recovery \(recoveryOK ? "ok" : "FAILED") (flash luma Δ \(flashed.meanLumaDelta))")
        return cleanOK && flashOK && recoveryOK
    }

    private static func testHUDMask(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                    _ renderer: Renderer, detector: ChangeDetector) throws -> Bool {
        let tracker = try HUDMaskTracker(device: device, pool: flow.pool, queue: flow.queue)
        func update(_ a: CapturedFrame, _ b: CapturedFrame) throws -> MTLTexture {
            guard let aLuma = a.aux?.retainLumaLevel0(), let aux = b.aux,
                  let bLuma = aux.retainLumaLevel0() else { throw FGError("missing luma for HUD tracker") }
            let comparison = detector.compare(a.texture, b.texture)
            guard let changes = comparison.mask else { throw FGError("missing HUD change mask") }
            defer { detector.recycle(changes) }
            let mask = withExtendedLifetime((aLuma.token, bLuma.token)) {
                tracker.update(prevLuma: aLuma.texture, curLuma: bLuma.texture, changeMask: changes,
                               changedFraction: Double(comparison.changedBlocks) / Double(changes.width * changes.height),
                               hasDominantMotion: aux.globalMotion.contains { hypot($0.x, $0.y) >= 0.5 })
            }
            guard let mask else { throw FGError("HUD tracker produced no mask for panning scene") }
            return mask
        }

        var a = try preparedFrame(device, cache, flow, pixels: hudScene(pan: 0), index: 0)
        var b = a
        var lastStartPixels: [UInt8] = []
        var lastEndPixels: [UInt8] = []
        for step in 1...8 {
            a = b
            let pixels = hudScene(pan: Double(step * 20))
            if step == 7 { lastStartPixels = pixels }
            if step == 8 { lastEndPixels = pixels }
            b = try preparedFrame(device, cache, flow, pixels: pixels, index: UInt64(step), prev: a)
            let mask = try update(a, b)
            if step == 8 { b.aux?.hudMask = mask }
            else { flow.pool.recycle(mask) }
        }
        guard let mask = b.aux?.hudMask, let fields = b.aux?.flowFromPrev else {
            throw FGError("missing final HUD mask or flow")
        }

        let block = FlowEstimator.baseDownscale
        let lockedBytes = try readBytes(mask, bytesPerPixel: 1, queue: flow.queue)
        let job = Renderer.Job.interpolate(a, b, flow: fields, t: 0.5)
        b.aux?.hudMask = nil
        defer { b.aux?.hudMask = mask }
        let unmasked = try Eval.render(device, renderer, job, width, height)
        b.aux?.hudMask = mask
        let masked = try Eval.render(device, renderer, job, width, height)
        let truth = hudScene(pan: 150), background = hudScene(pan: 150, withText: false)
        var textSamples = 0, maskedError = 0.0, unmaskedError = 0.0
        var lockedBlocks = Set<Int>()
        for y in hudRect.y0..<hudRect.y1 {
            for x in hudRect.x0..<hudRect.x1 {
                let offset = (y * width + x) * 4
                let channels = offset..<(offset + 3)
                guard channels.contains(where: { truth[$0] != background[$0] }),
                      channels.allSatisfy({ truth[$0] == lastStartPixels[$0] && truth[$0] == lastEndPixels[$0] })
                else { continue }
                let blockIndex = y / block * mask.width + x / block
                if lockedBytes[blockIndex] > 0 { lockedBlocks.insert(blockIndex) }
                for channel in channels {
                    let maskedDelta = Double(masked[channel]) - Double(truth[channel])
                    let unmaskedDelta = Double(unmasked[channel]) - Double(truth[channel])
                    maskedError += maskedDelta * maskedDelta
                    unmaskedError += unmaskedDelta * unmaskedDelta
                    textSamples += 1
                }
            }
        }
        func score(_ squaredError: Double) -> Double {
            squaredError == 0 ? 99 : 10 * log10(255 * 255 * Double(textSamples) / squaredError)
        }
        let plainPSNR = score(unmaskedError), trackedPSNR = score(maskedError)

        // Reveal a flat, contrasting patch under the HUD. The rest of the scene continues
        // panning, while the patch removes both the old text and any matching background edges.
        var removed = hudScene(pan: 180, withText: false)
        for y in (hudRect.y0 - 2 * block)..<(hudRect.y1 + 2 * block) {
            for x in (hudRect.x0 - 2 * block)..<(hudRect.x1 + 2 * block) {
                let offset = (y * width + x) * 4
                removed[offset] = 255
                removed[offset + 1] = 0
                removed[offset + 2] = 255
            }
        }
        let next = try preparedFrame(device, cache, flow, pixels: removed, index: 9, prev: b)
        let releasedMask = try update(b, next)
        defer { flow.pool.recycle(releasedMask) }
        let releasedBytes = try readBytes(releasedMask, bytesPerPixel: 1, queue: flow.queue)
        let rows = (hudRect.y0 / block)...((hudRect.y1 - 1) / block)
        let columns = (hudRect.x0 / block)...((hudRect.x1 - 1) / block)
        let remaining = rows.reduce(0) { count, row in
            count + columns.filter { releasedBytes[row * releasedMask.width + $0] > 0 }.count
        }
        let ok = !lockedBlocks.isEmpty && textSamples > 0 && trackedPSNR >= plainPSNR && remaining == 0
        print(String(format: "  HUD mask: %d locked text blocks, PSNR %.2f → %.2f dB, %d still locked after removal (%@)",
                     lockedBlocks.count, plainPSNR, trackedPSNR, remaining, ok ? "ok" : "FAILED"))
        return ok
    }

    private static func testHDR(_ device: MTLDevice, _ flow: FlowEstimator, detector: ChangeDetector) throws -> Bool {
        let w = 128, h = 96
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.storageMode = .shared
        d.usage = .shaderRead
        guard let a = device.makeTexture(descriptor: d), let b = device.makeTexture(descriptor: d) else {
            throw FGError("cannot allocate HDR fixtures")
        }
        var pixels = [SIMD4<Float16>](repeating: SIMD4(0.25, 0.5, 0.75, 1), count: w * h)
        for y in 24..<72 {
            for x in 24..<96 { pixels[y * w + x] = SIMD4(3, 3, 3, 1) }
        }
        let wholeFrame = MTLRegionMake2D(0, 0, w, h)
        pixels.withUnsafeBytes { bytes in
            for texture in [a, b] {
                texture.replace(region: wholeFrame, mipmapLevel: 0, withBytes: bytes.baseAddress!, bytesPerRow: w * 8)
            }
        }
        let same = detector.compare(a, b)
        guard let sameMask = same.mask else { throw FGError("missing identical HDR comparison mask") }
        detector.recycle(sameMask)
        let editedHighlight = [SIMD4<Float16>](repeating: SIMD4(2, 2, 2, 1), count: 64)
        editedHighlight.withUnsafeBytes { bytes in
            b.replace(region: MTLRegionMake2D(64, 32, 8, 8), mipmapLevel: 0,
                      withBytes: bytes.baseAddress!, bytesPerRow: 8 * 8)
        }
        let changed = detector.compare(a, b)
        guard let changeMask = changed.mask else { throw FGError("missing modified HDR comparison mask") }
        let auxA = flow.process(frame: a, prev: nil).0
        let auxB = flow.process(frame: b, prev: auxA, changeMask: changeMask).0
        guard let copy = auxB.copy, copy.pixelFormat == .rgba16Float, let fields = auxB.flowFromPrev else {
            print("  HDR: FAILED to produce float copy and flow")
            return false
        }

        let renderer = try Renderer(device: device, pixelFormat: .rgba16Float)
        renderer.engine = .classic
        d.usage = .renderTarget
        guard let target = device.makeTexture(descriptor: d), let cmd = renderer.makeCommandBuffer() else {
            throw FGError("cannot allocate HDR render resources")
        }
        let fa = CapturedFrame(index: 0, texture: a, displayTime: 0, arrivalTime: 0, aux: auxA)
        let fb = CapturedFrame(index: 1, texture: b, displayTime: 1.0 / 30, arrivalTime: 0, aux: auxB)
        renderer.encode(.interpolate(fa, fb, flow: fields, t: 0.5), into: target, cmd: cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw cmd.error ?? FGError("HDR render failed") }

        func red(_ texture: MTLTexture) throws -> Float16 {
            let bytes = try readBytes(texture, bytesPerPixel: 8, queue: flow.queue)
            let bits = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: (48 * w + 48) * 8, as: UInt16.self) }
            return Float16(bitPattern: bits)
        }
        let copied = try red(copy), rendered = try red(target)
        let ok = same.changedBlocks == 0 && changed.changedBlocks == 1 && copied == 3 && rendered > 2.5
        print("  HDR: identical/edited blocks \(same.changedBlocks)/\(changed.changedBlocks), "
              + "copied highlight \(copied), rendered highlight \(rendered) (\(ok ? "ok" : "FAILED"))")
        return ok
    }

    private static func testDumpReplay(_ device: MTLDevice, _ flow: FlowEstimator, _ renderer: Renderer,
                                       detector: ChangeDetector) throws -> Bool {
        let w = 128, h = 96
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.storageMode = .shared
        d.usage = .shaderRead
        func makeInput(shift: Int) throws -> MTLTexture {
            guard let texture = device.makeTexture(descriptor: d) else { throw FGError("cannot allocate dump fixture") }
            var pixels = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let shade = UInt8(255 * pattern(Double(x + shift), Double(y), seed: 11))
                    let offset = (y * w + x) * 4
                    pixels[offset] = shade
                    pixels[offset + 1] = shade
                    pixels[offset + 2] = shade
                }
            }
            pixels.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                                withBytes: bytes.baseAddress!, bytesPerRow: w * 4)
            }
            return texture
        }

        let a = try makeInput(shift: 0), b = try makeInput(shift: 8)
        let auxA = flow.process(frame: a, prev: nil).0
        let change = detector.compare(a, b)
        guard let mask = change.mask else { throw FGError("missing dump fixture change mask") }
        let auxB = flow.process(frame: b, prev: auxA, changeMask: mask).0
        guard let fields = auxB.flowFromPrev else { throw FGError("missing dump fixture flow") }
        let fa = CapturedFrame(index: 0, texture: a, displayTime: 0, arrivalTime: 0, aux: auxA)
        let fb = CapturedFrame(index: 1, texture: b, displayTime: 1.0 / 30, arrivalTime: 0, aux: auxB)

        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("midframe-selftest-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        let pair = try FrameDump.write(device: device, renderer: renderer, a: fa, b: fb, flow: fields, t: 0.5,
                                       content: .games, engine: .classic, statsLine: "selftest", to: directory)
        let pngs = ["A.png", "B.png", "generated.png", "flow.png", "branch.png", "kind.png"]
        let missingDump = (pngs + ["meta.json"]).filter { !fm.fileExists(atPath: pair.appendingPathComponent($0).path) }
        guard missingDump.isEmpty else {
            print("  dump: FAILED, missing \(missingDump.joined(separator: ", "))")
            return false
        }
        let metadata = try JSONDecoder().decode(FrameDump.Metadata.self,
                                                from: Data(contentsOf: pair.appendingPathComponent("meta.json")))
        let output = directory.appendingPathComponent("replay", isDirectory: true)
        let replayed = try Eval.runReplay(Eval.ReplayOptions(dir: pair, out: output))
        let missingReplay = ["classic", "neural", "flow", "branch", "kind", "sheet"].filter {
            !fm.fileExists(atPath: output.appendingPathComponent("replay_\($0).png").path)
        }
        let ok = replayed && missingReplay.isEmpty && metadata.width == w && metadata.height == h
            && metadata.engine == Engine.classic.rawValue && metadata.content == ContentType.games.rawValue && metadata.t == 0.5
        print(ok ? "  dump and replay: ok" : "  dump and replay: FAILED (missing replay outputs: \(missingReplay))")
        return ok
    }

    // MARK: Capture formats

    private struct NV12Fixture {
        let backing: (CVPixelBuffer, [CVMetalTexture])?
        let y: MTLTexture
        let cbcr: MTLTexture
        let matrix: YCbCrMatrix
        let location: ChromaLocation

        var input: FlowInput { .nv12(y: y, cbcr: cbcr, matrix: matrix, chromaLocation: location) }
    }

    /// Quantize to full-range 4:2:0 at the requested sample location.
    private static func makeNV12(_ cache: CVMetalTextureCache, pixels: [UInt8],
                                 matrix: YCbCrMatrix = .bt709Full, location: ChromaLocation = .center) throws -> NV12Fixture {
        let kr = matrix == .bt709Full ? 0.2126 : 0.299
        let kb = matrix == .bt709Full ? 0.0722 : 0.114
        let kg = 1 - kr - kb
        func quantize(_ v: Double) -> UInt8 { UInt8(clamping: Int(v.rounded())) }
        let samples = location == .left ? 2.0 : 4.0
        return try makeNV12(cache, width: width, height: height, matrix: matrix, location: location) { y, yStride, cbcr, cStride in
            for cy in 0..<(height / 2) {
                for cx in 0..<(width / 2) {
                    var cb = 0.0, cr = 0.0
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            let x = cx * 2 + dx, row = cy * 2 + dy
                            let i = (row * width + x) * 4
                            let r = Double(pixels[i + 2]), g = Double(pixels[i + 1]), b = Double(pixels[i])
                            let luma = kr * r + kg * g + kb * b
                            y[row * yStride + x] = quantize(luma)
                            if dx == 0 || location == .center {
                                cb += b - luma
                                cr += r - luma
                            }
                        }
                    }
                    cbcr[cy * cStride + 2 * cx] = quantize(128 + cb / (2 * samples * (1 - kb)))
                    cbcr[cy * cStride + 2 * cx + 1] = quantize(128 + cr / (2 * samples * (1 - kr)))
                }
            }
        }
    }

    private static func makeNV12(_ cache: CVMetalTextureCache, width: Int, height: Int,
                                 matrix: YCbCrMatrix = .bt709Full, location: ChromaLocation = .center,
                                 fill: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt8>, Int) -> Void)
        throws -> NV12Fixture {
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw FGError("NV12 fixture buffer")
        }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let cbcr = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        fill(y, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cbcr, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        func wrap(_ format: MTLPixelFormat, plane: Int) throws -> (CVMetalTexture, MTLTexture) {
            var wrapper: CVMetalTexture?
            let w = CVPixelBufferGetWidthOfPlane(buffer, plane), h = CVPixelBufferGetHeightOfPlane(buffer, plane)
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, w, h, plane, &wrapper)
                    == kCVReturnSuccess, let wrapper, let texture = CVMetalTextureGetTexture(wrapper) else {
                throw FGError("NV12 fixture texture")
            }
            return (wrapper, texture)
        }
        let (yWrapper, yTexture) = try wrap(.r8Unorm, plane: 0)
        let (cbcrWrapper, cbcrTexture) = try wrap(.rg8Unorm, plane: 1)
        return NV12Fixture(backing: (buffer, [yWrapper, cbcrWrapper]), y: yTexture, cbcr: cbcrTexture,
                           matrix: matrix, location: location)
    }

    private static func makeOddNV12(_ device: MTLDevice, chromaSize: (Int, Int) = (38, 10),
                                    lumaEdge: UInt8 = 128, chromaEdge: UInt8 = 128,
                                    location: ChromaLocation = .center) throws -> NV12Fixture {
        // Make explicit Metal planes to exercise both chroma layouts.
        let w = 75, h = 19
        let (cw, ch) = chromaSize
        let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        let cbcrDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: cw, height: ch, mipmapped: false)
        yDesc.storageMode = .shared
        cbcrDesc.storageMode = .shared
        guard let y = device.makeTexture(descriptor: yDesc), let cbcr = device.makeTexture(descriptor: cbcrDesc) else {
            throw FGError("odd NV12 fixture textures")
        }
        var luma = [UInt8](repeating: 128, count: w * h)
        var chroma = [UInt8](repeating: 128, count: cw * ch * 2)
        luma[luma.count - 1] = lumaEdge
        chroma[chroma.count - 2] = chromaEdge
        y.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: luma, bytesPerRow: w)
        cbcr.replace(region: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0, withBytes: chroma, bytesPerRow: cw * 2)
        return NV12Fixture(backing: nil, y: y, cbcr: cbcr, matrix: .bt709Full, location: location)
    }

    private static func readBytes(_ texture: MTLTexture, bytesPerPixel: Int, queue: MTLCommandQueue) throws -> [UInt8] {
        let w = texture.width, h = texture.height
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat, width: w, height: h, mipmapped: false)
        d.storageMode = .shared
        guard let shared = texture.device.makeTexture(descriptor: d), let cmd = queue.makeCommandBuffer(),
              let blit = cmd.makeBlitCommandEncoder() else { throw FGError("texture readback setup") }
        blit.copy(from: texture, to: shared)
        blit.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw FGError("texture readback failed") }
        var bytes = [UInt8](repeating: 0, count: w * h * bytesPerPixel)
        shared.getBytes(&bytes, bytesPerRow: w * bytesPerPixel, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return bytes
    }

    private static func testChangeDetector(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                           _ a: CapturedFrame, _ b: CapturedFrame, _ duplicate: CapturedFrame,
                                           _ nvA: NV12Fixture, _ nvDuplicate: NV12Fixture) throws -> Bool {
        let scalar = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue, coalesced: false)
        let quad = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
        print("\nchange detector (8x8 block counts and mask bytes)")
        var ok = true
        func read(_ result: (changedBlocks: Int, mask: MTLTexture?)) throws -> (Int, [UInt8]) {
            guard let mask = result.mask else { throw FGError("missing change mask") }
            defer { scalar.recycle(mask) }
            return (result.changedBlocks, try readBytes(mask, bytesPerPixel: 1, queue: flow.queue))
        }
        func check(_ label: String, _ pass: Bool, count: Int) {
            print("  \(label): \(count) blocks\(pass ? "" : " (FAILED)")")
            ok = ok && pass
        }
        func compareBGRA(_ label: String, _ a: MTLTexture, _ b: MTLTexture, expected: Int? = nil,
                         expectedBlock: Int? = nil) throws {
            let original = try read(scalar.compare(a, b)), coalesced = try read(quad.compare(a, b))
            let changed = coalesced.1.indices.filter { coalesced.1[$0] == 255 }
            check("BGRA \(label), scalar/quad", original == coalesced && coalesced.0 == changed.count
                  && (expected.map { $0 == coalesced.0 } ?? true)
                  && (expectedBlock.map { [$0] == changed } ?? true), count: coalesced.0)
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 75, height: 19, mipmapped: false)
        d.storageMode = .shared
        let smallA = device.makeTexture(descriptor: d)!, smallB = device.makeTexture(descriptor: d)!
        let blank = [UInt8](repeating: 0, count: d.width * d.height * 4)
        let whole = MTLRegionMake2D(0, 0, d.width, d.height)
        smallA.replace(region: whole, mipmapLevel: 0, withBytes: blank, bytesPerRow: d.width * 4)
        smallB.replace(region: whole, mipmapLevel: 0, withBytes: blank, bytesPerRow: d.width * 4)
        smallB.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8(2), 2, 2, 255], bytesPerRow: 4)
        smallB.replace(region: MTLRegionMake2D(1, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8(255), 255, 255, 255], bytesPerRow: 4)
        try compareBGRA("threshold and skipped pixel", smallA, smallB, expected: 0)
        // The clamped right edge of the last block is in a partial SIMD group.
        let changedPixels = [UInt8](repeating: 255, count: 16)
        smallB.replace(region: MTLRegionMake2D(73, 17, 2, 2), mipmapLevel: 0, withBytes: changedPixels, bytesPerRow: 8)
        try compareBGRA("duplicate", a.texture, duplicate.texture, expected: 0)
        try compareBGRA("2x2 change at partial edge", smallA, smallB, expected: 1, expectedBlock: 29)
        try compareBGRA("object 96,48", a.texture, b.texture, expected: 6282)

        func compareNV12(_ label: String, _ a: NV12Fixture, _ b: NV12Fixture, expected: Int,
                         expectedBlock: Int? = nil) throws {
            let original = try read(scalar.compareNV12(yA: a.y, cbcrA: a.cbcr, yB: b.y, cbcrB: b.cbcr))
            let result = try read(quad.compareNV12(yA: a.y, cbcrA: a.cbcr, yB: b.y, cbcrB: b.cbcr))
            let changed = result.1.indices.filter { result.1[$0] == 255 }
            check("NV12 \(label), scalar/quad", original == result && result.0 == expected && changed.count == expected
                  && (expectedBlock.map { [$0] == changed } ?? true), count: result.0)
            withExtendedLifetime((a, b)) {}
        }
        func fixture(luma: Bool = false, chroma: Int? = nil, chromaValue: UInt8 = 200) throws -> NV12Fixture {
            try makeNV12(cache, width: 24, height: 24) { y, yStride, cbcr, cStride in
                memset(y, 128, yStride * 24)
                memset(cbcr, 128, cStride * 12)
                if luma { for row in 8..<10 { memset(y + row * yStride + 16, 200, 2) } }
                if let chroma {
                    for row in 4..<6 { for col in 8..<10 { cbcr[row * cStride + 2 * col + chroma] = chromaValue } }
                }
            }
        }
        let base = try fixture()
        try compareNV12("duplicate", nvA, nvDuplicate, expected: 0)
        try compareNV12("2x2 luma only", base, fixture(luma: true), expected: 1, expectedBlock: 5)
        try compareNV12("2x2 Cb only", base, fixture(chroma: 0), expected: 1, expectedBlock: 5)
        try compareNV12("2x2 Cr only", base, fixture(chroma: 1), expected: 1, expectedBlock: 5)
        try compareNV12("Cb +2/255 only", base, fixture(chroma: 0, chromaValue: 130), expected: 1, expectedBlock: 5)
        try compareNV12("Cr +2/255 only", base, fixture(chroma: 1, chromaValue: 130), expected: 1, expectedBlock: 5)
        let odd = try makeOddNV12(device)
        try compareNV12("75x19 luma +2/255 at partial edge", odd, makeOddNV12(device, lumaEdge: 130), expected: 0)
        try compareNV12("75x19 luma change at partial edge", odd, makeOddNV12(device, lumaEdge: 200),
                        expected: 1, expectedBlock: 29)
        try compareNV12("75x19 chroma change at clamped edge", odd, makeOddNV12(device, chromaEdge: 130),
                        expected: 1, expectedBlock: 29)
        let yMismatch = scalar.compareNV12(yA: base.y, cbcrA: base.cbcr, yB: nvA.y, cbcrB: base.cbcr)
        let chromaMismatch = scalar.compareNV12(yA: base.y, cbcrA: base.cbcr, yB: base.y, cbcrB: nvA.cbcr)
        let rejectsMismatch = [yMismatch, chromaMismatch].allSatisfy { $0.changedBlocks == Int.max && $0.mask == nil }
        print("  NV12 dimension mismatch: \(rejectsMismatch ? "rejected" : "FAILED")")
        return rejectsMismatch && ok
    }

    private static func testNV12Pipeline(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                         _ renderer: Renderer, neural: NeuralFlow?) throws -> Bool {
        typealias ROI = (x0: Int, y0: Int, x1: Int, y1: Int)
        let full: ROI = (0, 0, width, height)
        print("\nNV12 conversion and interpolation")
        var ok = true
        func check(_ pass: Bool, _ result: String) {
            print("  \(result)\(pass ? "" : " (FAILED)")")
            ok = ok && pass
        }
        func matchesBlue(_ actual: [UInt8], _ expected: [Int]) -> Bool {
            actual.count == expected.count && zip(actual, expected).allSatisfy { abs(Int($0.0) - $0.1) <= 1 }
        }

        func image(_ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> [UInt8] {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height { for x in 0..<width {
                let (r, g, b) = color(x, y), i = (y * width + x) * 4
                pixels[i] = b; pixels[i + 1] = g; pixels[i + 2] = r
            } }
            return pixels
        }
        func roundTrip(_ source: [UInt8], matrix: YCbCrMatrix = .bt709Full) throws -> [UInt8] {
            let nv = try makeNV12(cache, pixels: source, matrix: matrix)
            let aux = withExtendedLifetime(nv) { flow.process(frame: nv.input, prev: nil).0 }
            guard let copy = aux.copy, copy.pixelFormat == .bgra8Unorm,
                  copy.usage == [.shaderRead, .renderTarget] else { throw FGError("NV12 conversion target") }
            return try withExtendedLifetime(aux) { try readBytes(copy, bytesPerPixel: 4, queue: flow.queue) }
        }
        let gray = image { x, _ in
            let v = UInt8(x * 255 / (width - 1))
            return (v, v, v)
        }
        let decodedGray = try roundTrip(gray)
        var grayError = 0, grayTint = 0
        for i in stride(from: 0, to: gray.count, by: 4) {
            for c in 0..<3 { grayError = max(grayError, abs(Int(gray[i + c]) - Int(decodedGray[i + c]))) }
            grayTint = max(grayTint, abs(Int(decodedGray[i]) - Int(decodedGray[i + 1])),
                           abs(Int(decodedGray[i + 2]) - Int(decodedGray[i + 1])))
        }
        check(grayError <= 1 && grayTint == 0, "neutral gray ramp: max RGB error \(grayError)/255, tint \(grayTint)/255")

        let smooth = image { x, y in
            let u = Double(x) / Double(width - 1), v = Double(y) / Double(height - 1)
            return (UInt8(255 * u), UInt8(255 * v), UInt8(255 * (1 - 0.6 * u - 0.4 * v)))
        }
        let smoothPSNR = psnr(try roundTrip(smooth), smooth, full)
        check(smoothPSNR >= 45, String(format: "smooth color round-trip: %.2f dB (minimum 45 dB)", smoothPSNR))

        let colors: [(UInt8, UInt8, UInt8)] = [(255, 0, 0), (0, 255, 0), (0, 0, 255),
                                              (255, 255, 0), (0, 255, 255), (255, 0, 255)]
        let barWidth = width / colors.count
        let bars = image { x, _ in colors[x / barWidth] }
        for (matrix, name) in [(YCbCrMatrix.bt709Full, "BT.709"), (.bt601Full, "BT.601")] {
            let decoded = try roundTrip(bars, matrix: matrix)
            var error = 0
            // 4:2:0 deliberately blends the hard transitions. Check every bar's flat interior.
            for y in 0..<height { for x in 0..<width where x % barWidth >= 2 && x % barWidth < barWidth - 2 {
                let i = (y * width + x) * 4
                for c in 0..<3 { error = max(error, abs(Int(bars[i + c]) - Int(decoded[i + c]))) }
            } }
            check(error <= 2, "saturated bars \(name): max interior RGB error \(error)/255")
        }

        let left = try makeNV12(cache, width: 8, height: 8, location: .left) { y, yStride, cbcr, cStride in
            memset(y, 128, yStride * 8)
            memset(cbcr, 128, cStride * 4)
            for row in 0..<4 { cbcr[row * cStride + 2] = 160 }
        }
        let leftAux = withExtendedLifetime(left) { flow.process(frame: left.input, prev: nil).0 }
        guard let leftCopy = leftAux.copy, let lease = leftAux.retainNV12() else { throw FGError("left-sited NV12") }
        let leftBytes = try readBytes(leftCopy, bytesPerPixel: 4, queue: flow.queue)
        let blue = [leftBytes[4], leftBytes[8], leftBytes[12]] // Cb peak at x = 2, halfway at x = 1 and 3
        check(matchesBlue(blue, [158, 187, 158]), "left-sited chroma, blue at x=1–3: \(blue)")
        leftAux.releaseAnalysisInputs()
        let replacement = flow.pool.makePlaneCopy(of: left.y)
        check(leftAux.retainNV12() == nil && replacement !== lease.y, "NV12 plane lease survives analysis release")
        withExtendedLifetime(lease.token) { flow.pool.recycle(replacement) }

        // A Cb impulse in the last chroma texel makes both interpolation axes observable.
        for (chromaSize, location, name, expected) in [
            ((38, 10), ChromaLocation.center, "center", [128, 150, 195, 150, 128]),
            ((38, 10), .left, "left", [128, 173, 217, 158, 128]),
            ((37, 9), .center, "center", [217, 247, 247, 247, 217]),
        ] {
            let odd = try makeOddNV12(device, chromaSize: chromaSize, chromaEdge: 192, location: location)
            let aux = flow.process(frame: odd.input, prev: nil).0
            guard let copy = aux.copy, copy.width == 75, copy.height == 19 else { throw FGError("odd NV12 conversion target") }
            let bytes = try withExtendedLifetime(aux) { try readBytes(copy, bytesPerPixel: 4, queue: flow.queue) }
            let blue = [(72, 18), (73, 18), (74, 18), (74, 17), (74, 16)].map { x, y in bytes[(y * copy.width + x) * 4] }
            check(matchesBlue(blue, expected),
                  "75x19 NV12 with \(chromaSize.0)x\(chromaSize.1) chroma, \(name)-sited edge blue: \(blue)")
        }

        let detector = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
        func pair(_ first: FlowInput, _ second: FlowInput, content: ContentType, using model: NeuralFlow?) throws
            -> (CapturedFrame, CapturedFrame, (a: MTLTexture, b: MTLTexture)) {
            func process(_ input: FlowInput, prev: FrameAux?, mask: MTLTexture?) -> FrameAux {
                guard let model else {
                    return flow.process(frame: input, prev: prev, changeMask: mask, content: content).0
                }
                let (aux, pending) = flow.processPipelined(frame: input, prev: prev, changeMask: mask,
                                                         neural: model, content: content, subpixel: false) { _ in }
                pending?.wait()
                return aux
            }
            let a = process(first, prev: nil, mask: nil)
            guard let copyA = a.copy else { throw FGError("first pipeline frame") }
            let mask: MTLTexture?
            switch second {
            case .bgra(let b):
                mask = detector.compare(copyA, b).mask
            case .nv12(let y, let cbcr, _, _):
                guard let planes = a.retainNV12() else { throw FGError("NV12 planes were not retained") }
                mask = withExtendedLifetime(planes.token) {
                    detector.compareNV12(yA: planes.y, cbcrA: planes.cbcr, yB: y, cbcrB: cbcr).mask
                }
            }
            guard let mask else { throw FGError("pipeline pair change mask") }
            let b = process(second, prev: a, mask: mask)
            guard let copyB = b.copy, let fields = b.flowFromPrev else { throw FGError("second pipeline frame") }
            if let model {
                guard let sa = a.small, let sb = b.small else { throw FGError("pipeline model input") }
                b.neural = try model.infer(sa, sb)
                b.neuralOwner = model
            }
            a.releaseAnalysisInputs()
            guard a.retainNV12() == nil else { throw FGError("NV12 planes outlived analysis inputs") }
            return (CapturedFrame(index: 1, texture: copyA, displayTime: 0, arrivalTime: 0, aux: a),
                    CapturedFrame(index: 2, texture: copyB, displayTime: 1 / 30, arrivalTime: 0, aux: b), fields)
        }

        struct Scene {
            let name: String
            let content: ContentType
            let a: [UInt8], b: [UInt8]
            let groundTruth: (Double) -> [UInt8]
            let region: ROI
            let phases: [Double]
        }
        let scenes = [
            Scene(name: "film grain, object 96,48", content: .video,
                  a: addGrain(render(objDX: 0, objDY: 0), seed: 101, amplitude: 0.03),
                  b: addGrain(render(objDX: 96, objDY: 48), seed: 202, amplitude: 0.03),
                  groundTruth: { render(objDX: 96 * $0, objDY: 48 * $0) },
                  region: region(dx: 96, dy: 48), phases: [1.0 / 3.0, 0.5]),
            Scene(name: "anime", content: .anime, a: animeScene(pan: 0, drawing: 0), b: animeScene(pan: 40, drawing: 1),
                  groundTruth: { animeScene(pan: 40 * $0, drawing: $0 < 0.5 ? 0 : 1) },
                  region: charRect, phases: [1.0 / 3.0, 0.6]),
        ]
        print("  PSNR against the scene at the target phase (dB)")
        print("  BGRA 4:2:0 receives the decoded NV12 source pixels. BGRA 4:4:4 shows the original RGB reference.")
        let previousNeuralForAnime = renderer.neuralForAnime
        renderer.neuralForAnime = true
        defer { renderer.neuralForAnime = previousNeuralForAnime }
        var models: [NeuralFlow?] = [nil]
        if let neural { models.append(neural) }
        for scene in scenes {
            let a = try makeFrame(device, cache, pixels: scene.a, index: 1)
            let b = try makeFrame(device, cache, pixels: scene.b, index: 2)
            let nvA = try makeNV12(cache, pixels: scene.a, location: .left)
            let nvB = try makeNV12(cache, pixels: scene.b, location: .left)
            renderer.content = scene.content
            let truth = scene.phases.map(scene.groundTruth)
            for model in models {
                // The two engines use the same capture paths as their live counterparts.
                renderer.engine = model == nil ? .classic : .neural
                let bg = try pair(.bgra(a.texture), .bgra(b.texture), content: scene.content, using: model)
                let nv = try pair(nvA.input, nvB.input, content: scene.content, using: model)
                let decoded = try pair(.bgra(nv.0.texture), .bgra(nv.1.texture), content: scene.content, using: model)
                for (t, want) in zip(scene.phases, truth) {
                    let bgra = readback(device, renderer, .interpolate(bg.0, bg.1, flow: bg.2, t: Float(t)))
                    let bgra420 = readback(device, renderer, .interpolate(decoded.0, decoded.1, flow: decoded.2, t: Float(t)))
                    let nv12 = readback(device, renderer, .interpolate(nv.0, nv.1, flow: nv.2, t: Float(t)))
                    let reference = psnr(bgra420, want, scene.region), measured = psnr(nv12, want, scene.region)
                    let original = psnr(bgra, want, scene.region)
                    let delta = measured - reference
                    check(delta >= -0.15, String(format: "    %@ / %@ t=%.2f: NV12 %.2f, BGRA 4:2:0 %.2f (%+.3f), BGRA 4:4:4 %.2f (%+.3f)",
                                                 scene.name, model == nil ? "classic" : "neural", t, measured,
                                                 reference, delta, original, measured - original))
                }
            }
            renderer.engine = .classic
            withExtendedLifetime((a, b, nvA, nvB)) {}
        }
        if neural == nil { print("  NV12 neural quality: skipped (model unavailable)") }
        return ok
    }

    private static func testPipelinedFlow(_ device: MTLDevice, _ cache: CVMetalTextureCache,
                                          _ flow: FlowEstimator, _ neural: NeuralFlow) throws -> Bool {
        let frames = try [(0.0, 0.0), (24.0, -12.0), (96.0, 48.0)].enumerated().map { index, shift in
            try makeFrame(device, cache, objDX: shift.0, objDY: shift.1, index: UInt64(index))
        }
        let workers = 4
        let pairsPerWorker = 6
        let detectors = try (0..<workers).map { _ in
            try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
        }
        let textures = frames.map(\.texture)
        let reference = try textures.indices.map { i -> [[UInt16]] in
            let a = textures[(i + textures.count - 1) % textures.count], b = textures[i]
            let prev = flow.process(frame: a, prev: nil).0
            let mask = detectors[0].compare(a, b).mask
            let result = flow.process(frame: b, prev: prev, changeMask: mask).0
            guard let fields = result.flowFromPrev,
                  let forward = readFlow(fields.a, on: flow.queue.makeCommandBuffer()!),
                  let backward = readFlow(fields.b, on: flow.queue.makeCommandBuffer()!) else {
                throw FGError("pipelined flow test could not read synchronous reference")
            }
            return [forward, backward]
        }

        let lock = NSLock()
        var failures: [Int] = []
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            func matchesReference() -> Bool {
                var previous: FrameAux?
                for step in 0...pairsPerWorker {
                    let i = (worker + step) % textures.count
                    let a = textures[(i + textures.count - 1) % textures.count], b = textures[i]
                    let mask = previous == nil ? nil : detectors[worker].compare(a, b).mask
                    var completed = false
                    let (aux, pending) = flow.processPipelined(frame: b, prev: previous, changeMask: mask,
                                                               neural: neural, onFlowComplete: { _ in completed = true })
                    // The completion handler must keep these inputs alive while other workers reuse the pool.
                    previous?.releaseAnalysisInputs()
                    pending?.wait()
                    guard completed, aux.small != nil else { return false }
                    if step == 0 {
                        guard pending == nil, aux.flowFromPrev == nil else { return false }
                    } else {
                        guard pending != nil, let fields = aux.flowFromPrev, aux.changeMask != nil,
                              readFlow(fields.a, on: flow.queue.makeCommandBuffer()!) == reference[i][0],
                              readFlow(fields.b, on: flow.queue.makeCommandBuffer()!) == reference[i][1]
                        else { return false }
                    }
                    previous = aux
                }
                return true
            }
            if !matchesReference() { lock.withLock { failures.append(worker) } }
        }
        // Keep the source CVPixelBuffers and texture wrappers alive across all GPU reads.
        withExtendedLifetime(frames) {}
        if failures.isEmpty {
            print("\npipelined flow: \(workers * pairsPerWorker) frame pairs match synchronous flow bit for bit across \(workers) concurrent workers")
        } else {
            print("\npipelined flow: failed in workers \(failures.sorted())")
        }
        return failures.isEmpty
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
                           _ renderer: Renderer, neural: NeuralFlow) throws -> Bool {
        print("\nneural engine vs classic (PSNR dB; model \(neural.modelURL.lastPathComponent))")
        print("  scene                                         t     neural   classic  crossfade  neural without subpixel")
        let detector = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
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
            let b = try makeFrame(device, cache, pixels: sc.b, index: 2, prevAux: a.aux, flow: flow, content: sc.content)
            try attachNeural(neural, a, b)
            guard let field = b.aux?.flowFromPrev else { print("  no flow"); return false }
            let mask = detector.compare(a.texture, b.texture).mask
            let (unrefinedAux, pending) = flow.processPipelined(frame: b.texture, prev: a.aux, changeMask: mask,
                                                               neural: neural, content: sc.content, subpixel: false) { _ in }
            pending?.wait()
            guard let unrefinedField = unrefinedAux.flowFromPrev else { print("  no flow without subpixel"); return false }
            // Use the same inference to isolate the effect of the classic flow on the neural warp.
            unrefinedAux.neural = b.aux?.neural
            let unrefinedB = CapturedFrame(index: b.index, texture: b.texture, displayTime: b.displayTime,
                                           arrivalTime: b.arrivalTime, aux: unrefinedAux)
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
                let unrefined = withExtendedLifetime(b) {
                    readback(device, renderer, .interpolate(a, unrefinedB, flow: unrefinedField, t: Float(t)))
                }
                renderer.engine = .classic
                let gc = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let pn = psnr(gn, want, sc.roi), pc = psnr(gc, want, sc.roi)
                let pf = psnr(crossfade(a: sc.a, b: sc.b, t: t), want, sc.roi)
                let unrefinedPSNR = psnr(unrefined, want, sc.roi)
                print(String(format: "  %-44@ %.2f  %7.2f  %7.2f  %7.2f  %7.4f (%+.4f)",
                             sc.name as NSString, t, pn, pc, pf, unrefinedPSNR, unrefinedPSNR - pn))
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
                if unrefinedPSNR < pn - 0.10 { print("    ✗ neural without subpixel lost more than 0.10 dB"); ok = false }
            }
        }

        // Timing: shrink + inference per source frame (wall, as Capture sees it), and the warp.
        let a = try makeFrame(device, cache, pixels: hudScene(pan: 0), index: 1, flow: flow)
        let b = try makeFrame(device, cache, pixels: hudScene(pan: 60), index: 2, prevAux: a.aux, flow: flow)
        try attachNeural(neural, a, b)
        var shrinkT: [Double] = [], inferT: [Double] = []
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
        let target = makeTarget(device, forTiming: true)
        func ms(_ v: [Double]) -> String {
            let s = v.sorted()
            return String(format: "median %.2f ms, p95 %.2f ms", s[s.count / 2] * 1000, s[Int(Double(s.count) * 0.95)] * 1000)
        }
        print("  timing at \(width)x\(height) (model input \(neural.inputWidth)x\(neural.inputHeight))")
        print("    shrink (GPU, wall)              : \(ms(shrinkT))")
        print("    model (Neural Engine, wall)     : \(ms(inferT))")
        for content in [ContentType.games, .video] {
            renderer.content = content
            var warpT: [Double] = []
            for i in 0..<40 {
                let cmd = renderer.makeCommandBuffer()!
                renderer.encode(.interpolate(a, b, flow: b.aux!.flowFromPrev!, t: 0.5), into: target, cmd: cmd)
                cmd.commit(); cmd.waitUntilCompleted()
                if i >= 5 { warpT.append(cmd.gpuEndTime - cmd.gpuStartTime) }
            }
            print("    neural warp, whole screen pan (\(content.rawValue)): \(ms(warpT))")
        }
        renderer.content = .games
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
            let b = try makeFrame(device, cache, pixels: gb, index: 2, prevAux: a.aux, flow: flow, content: .video)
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

    /// 3rd-person character (slowly moving/animating with crisp cel-shaded outlines) in front of a
    /// fast-panning textured background (64 px/frame, typical of 25–30 fps 3D games).
    static func thirdPersonScene(pan: Double, charDX: Double, armShift: Double) -> [UInt8] {
        var px = hudScene(pan: pan, withText: false)
        draw(into: &px) {
            let cx = 1728.0 + charDX, cy = 1084.0
            NSColor.black.setStroke()
            // Hair / head with crisp cel-shaded outline.
            NSColor(red: 0.14, green: 0.25, blue: 0.65, alpha: 1).setFill()
            let hair = NSBezierPath(ovalIn: NSRect(x: cx - 125, y: cy - 355, width: 250, height: 220))
            hair.lineWidth = 6; hair.fill(); hair.stroke()
            NSColor(red: 0.96, green: 0.82, blue: 0.72, alpha: 1).setFill()
            let head = NSBezierPath(ovalIn: NSRect(x: cx - 95, y: cy - 280, width: 190, height: 210))
            head.lineWidth = 5; head.fill(); head.stroke()
            // Dark school jacket + white collar (high contrast against background).
            NSColor(red: 0.10, green: 0.12, blue: 0.20, alpha: 1).setFill()
            let body = NSBezierPath(roundedRect: NSRect(x: cx - 150, y: cy - 65, width: 300, height: 420),
                                    xRadius: 36, yRadius: 36)
            body.lineWidth = 6; body.fill(); body.stroke()
            NSColor(red: 0.92, green: 0.94, blue: 0.98, alpha: 1).setFill()
            let arm = NSBezierPath(roundedRect: NSRect(x: cx + 135, y: cy - 30 - armShift, width: 65, height: 290),
                                   xRadius: 24, yRadius: 24)
            arm.lineWidth = 6; arm.fill(); arm.stroke()
        }
        return px
    }

    static func testThirdPersonCharacter(_ device: MTLDevice, _ cache: CVMetalTextureCache, _ flow: FlowEstimator,
                                         _ renderer: Renderer, neural: NeuralFlow?) throws -> Bool {
        let pa = thirdPersonScene(pan: 0, charDX: 0, armShift: 0)
        let pb = thirdPersonScene(pan: 64, charDX: 4, armShift: 18)
        let a = try makeFrame(device, cache, pixels: pa, index: 1, flow: flow)
        let b = try makeFrame(device, cache, pixels: pb, index: 2, prevAux: a.aux, flow: flow)
        guard let field = b.aux?.flowFromPrev else { print("  no flow"); return false }
        let lightweight: (frame: CapturedFrame, field: (a: MTLTexture, b: MTLTexture))?
        if let neural {
            try attachNeural(neural, a, b)
            let detector = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
            let (aux, pending) = flow.processPipelined(
                frame: .bgra(b.texture), prev: a.aux, changeMask: detector.compare(a.texture, b.texture).mask,
                neural: nil, subpixel: false, lightweightFlow: true) { _ in }
            pending?.wait()
            guard let fields = aux.flowFromPrev else { print("  no lightweight flow"); return false }
            // Use the same inference output to isolate the effect of the classic fields.
            aux.neural = b.aux?.neural
            let frame = CapturedFrame(index: b.index, texture: b.texture, displayTime: b.displayTime,
                                      arrivalTime: b.arrivalTime, aux: aux)
            lightweight = (frame, fields)
        } else {
            lightweight = nil
        }

        let roi = (x0: 1460, y0: 680, x1: 2060, y1: 1500)
        let prevLowOverhead = renderer.lowOverheadGamesWarp
        renderer.content = .games
        renderer.lowOverheadGamesWarp = true
        defer { renderer.lowOverheadGamesWarp = prevLowOverhead }

        print("\n3rd-person character silhouette (64 px pan, Games lowOverhead; PSNR dB)")
        print("  phase    classic   neural   neural (lightweight flow)   crossfade  repeat")
        var ok = true
        for t in [0.25, 0.50, 0.75] {
            let want = thirdPersonScene(pan: 64 * t, charDX: 4 * t, armShift: 18 * t)
            renderer.engine = .classic
            let gc = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
            let pc = psnr(gc, want, roi)
            let pf = psnr(crossfade(a: pa, b: pb, t: t), want, roi)
            let pr = psnr(t < 0.5 ? pa : pb, want, roi)
            let minimum = max(pf, pr) + 3
            var passed = pc >= minimum
            var neuralScores = "    n/a                       n/a"
            if let lightweight {
                renderer.engine = .neural
                let gn = readback(device, renderer, .interpolate(a, b, flow: field, t: Float(t)))
                let gl = withExtendedLifetime(b) {
                    readback(device, renderer, .interpolate(a, lightweight.frame, flow: lightweight.field, t: Float(t)))
                }
                let pn = psnr(gn, want, roi), pl = psnr(gl, want, roi)
                neuralScores = String(format: "%7.2f  %24.2f", pn, pl)
                if pl < pn - 0.10 {
                    print("    ✗ neural with lightweight flow lost more than 0.10 dB")
                    ok = false
                }
                passed = passed && pn >= minimum && pl >= minimum
            }
            print(String(format: "   %.2f    %7.2f  %@     %7.2f %7.2f", t, pc, neuralScores, pf, pr))
            if !passed {
                print("    ✗ below threshold"); ok = false
            }
        }
        return ok
    }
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
        check("2x newest without an interval update", p2.decide(times: times, contentTime: times[2] + i / 4),
              .single(index: 2, kind: .source))
        check("starved", p2.decide(times: times, contentTime: 0.2), .single(index: 2, kind: .held))
        check("too old", p2.decide(times: times, contentTime: -0.1), .single(index: 0, kind: .source))
        func expect(_ name: String, _ condition: Bool) {
            if !condition { print("  ✗ pacer \(name)"); ok = false }
        }
        for hz in [60.0, 120.0] {
            let refresh = 1 / hz
            var locked = Pacer(multiplier: 0)
            let history = (0..<5).map { Double($0) * i }
            let target = history.last! + 4 * refresh
            // Feed a second of distinct, consistent source evidence before locking.
            for tick in 0...Int(hz) {
                let t = target - 1 + Double(tick) * refresh
                let advance = floor((Double(tick) / hz - 1) / i + 1e-6) * i
                let h = history.map { $0 + advance }
                locked.updateDelay(interval: i, readyLatency: 0.014, now: t - refresh,
                                   target: t, refresh: refresh, times: h)
            }
            locked.updateDelay(interval: i, readyLatency: 0.014, now: target - refresh,
                               target: target, refresh: refresh, times: history)
            expect("\(hz) Hz lock", locked.lockedRefresh == refresh)
            // At 120 Hz, filling all four phases reserves 3I/4, rather than I/2 for 2x.
            expect("\(hz) Hz delay", abs(locked.delay - 0.05) < 1e-6)
            let n = Int((i / refresh).rounded())
            for k in 0..<n {
                let r = i + Double(k) * refresh
                let expected: Pacer.Decision = k == 0 ? .single(index: 1, kind: .source)
                    : .interpolate(a: 1, b: 2, t: Double(k) / Double(n))
                check("\(hz) Hz phase \(k)", locked.decide(times: history, contentTime: r), expected)
            }
            check("latest is real", locked.decide(times: history, contentTime: history.last!),
                  .single(index: 4, kind: .source))
            // A constant source/display phase offset still lands exactly on the source grid.
            locked.updateDelay(interval: i, readyLatency: 0.014, now: target - refresh + 0.002,
                               target: target + 0.002, refresh: refresh, times: history)
            let steps = (target + 0.002 - locked.delay - history[0]) / refresh
            expect("phase offset", abs(steps - steps.rounded()) < 1e-6)
            let offGrid = (0..<5).map { Double($0) / 24 }
            locked.updateDelay(interval: 1 / 24, readyLatency: 0.014, now: target,
                               target: target + refresh, refresh: refresh, times: offGrid)
            // 24 fps is on-grid at 120 Hz, but not at 60 Hz.
            expect("off-grid fallback", hz == 120 || locked.lockedRefresh == 0)
            let irregular = [0.0, i, 2 * i + 0.004, 3 * i, 4 * i]
            locked.updateDelay(interval: i, readyLatency: 0, now: target + refresh,
                               target: target + 2 * refresh, refresh: refresh, times: irregular)
            expect("irregular fallback", locked.lockedRefresh == 0)
        }
        // Advance a real 30 fps capture timeline, admitting frames only after inference
        // completes. Start at the peak so the entire jitter run (including acquisition)
        // must retain the same grid step, rather than merely settling eventually.
        for hz in [60, 120] {
            let refresh = 1 / Double(hz)
            var p = Pacer(multiplier: 0)
            var initialSteps = 0
            var starved = 0, offPhase = 0, flips = 0, gridErrors = 0
            var phases = Set<Int>()
            var lastNewest = Int.min
            func history(_ now: Double, _ ready: Double) -> [Double] {
                // A slower inference cannot remove frames already delivered to the store.
                let newest = max(lastNewest, Int(floor((now - ready - 0.001) / i)))
                lastNewest = newest
                return ((newest - 4)...newest).map { Double($0) * i + 0.001 }
            }
            // Warm up qualification with the same worst-case ready/lead budget.
            for tick in (-hz)...(-1) {
                let target = 2 + Double(tick) * refresh
                let lead = refresh + 0.004
                let now = target - lead
                p.updateDelay(interval: i, readyLatency: 0.016, now: now, target: target,
                              refresh: refresh, times: history(now, 0.016))
            }
            for tick in 0..<(hz * 4) {
                let target = 2 + Double(tick) * refresh
                let lead = refresh + (tick % 2 == 0 ? 0.004 : -0.004)
                let ready = tick % 3 == 0 ? 0.016 : 0.012
                let now = target - lead
                let frames = history(now, ready)
                p.updateDelay(interval: i, readyLatency: ready, now: now, target: target,
                              refresh: refresh, times: frames)
                if tick == 0 { initialSteps = p.lockedSteps }
                if p.lockedSteps != initialSteps { flips += 1 }
                let r = target - p.delay
                let grid = (r - frames[0]) / refresh
                if abs(grid - grid.rounded()) > 1e-6 { gridErrors += 1 }
                switch p.decide(times: frames, contentTime: r) {
                case .single(_, let kind):
                    if kind == .held { starved += 1; p.noteStarved() }
                    else { phases.insert(0); p.noteFed() }
                case .interpolate(_, _, let t):
                    let phase = t * Double(hz / 30)
                    if abs(phase - phase.rounded()) > 1e-6 { offPhase += 1 }
                    phases.insert(Int(phase.rounded()))
                    p.noteFed()
                case nil: starved += 1
                }
            }
            expect("\(hz) Hz jitter constant steps", flips == 0)
            expect("\(hz) Hz jitter no starvation", starved == 0)
            expect("\(hz) Hz jitter source grid", gridErrors == 0)
            expect("\(hz) Hz jitter phases", offPhase == 0 && phases == Set(0..<(hz / 30)))

            // One refresh of extra inference must raise the budget on the very first tick.
            let highReady = 0.016 + refresh
            let target = 6.0
            let lead = refresh + 0.004
            let now = target - lead
            p.updateDelay(interval: i, readyLatency: highReady, now: now, target: target,
                          refresh: refresh, times: history(now, highReady))
            let raised = p.lockedSteps
            expect("\(hz) Hz immediate rise", raised == initialSteps + 1)
            // Sustain the higher requirement before dropping it again.
            for tick in 1...hz {
                let t = target + Double(tick) * refresh
                p.updateDelay(interval: i, readyLatency: highReady, now: t - lead, target: t,
                              refresh: refresh, times: history(t - lead, highReady))
                expect("\(hz) Hz sustained rise", p.lockedSteps == raised)
            }
            var firstDrop: Double?
            for tick in 1...(hz * 2) {
                let t = 7 + Double(tick) * refresh
                p.updateDelay(interval: i, readyLatency: 0.016, now: t - lead, target: t,
                              refresh: refresh, times: history(t - lead, 0.016))
                if p.lockedSteps < raised, firstDrop == nil { firstDrop = Double(tick) * refresh }
            }
            // Peak expires after 0.5 s, then a continuous 1 s lower-step qualification.
            expect("\(hz) Hz delayed fall", firstDrop.map { $0 >= 1.5 - 1e-6 && $0 <= 1.5 + 2 * refresh } ?? false)
            expect("\(hz) Hz fall one step", p.lockedSteps == initialSteps)
            let beforeStarved = p.lockedSteps
            let beforeDelay = p.delay
            p.noteStarved()
            expect("\(hz) Hz starvation raises immediately", p.lockedSteps == beforeStarved + 1
                   && abs(p.delay - beforeDelay - refresh) < 1e-9)
            p.noteStarved()
            expect("\(hz) Hz starvation once per episode", p.lockedSteps == beforeStarved + 1)
            p.updateDelay(interval: i, readyLatency: 0, now: 9.01 - lead, target: 9.01,
                          refresh: refresh, times: [0, i, 2 * i + 0.004, 3 * i])
            expect("\(hz) Hz lock state cleared", p.lockedRefresh == 0 && p.lockedSteps == 0)
            p.reset()
            expect("\(hz) Hz timeline reset", p.delay == 0 && p.lockedSteps == 0 && p.jitterMargin == 0.0015)
            print(String(format: "  pacing %d Hz: 4 s jitter, steps %d, flips %d, grid errors %d, starvation %d, phases %@; rise +1 in 1 tick, fall at %.3f s (0.5 s peak + 1 s safety)",
                         hz, initialSteps, flips, gridErrors, starved,
                         phases.sorted().map { String(format: "%.2f", Double($0) / Double(hz / 30)) }.joined(separator: ","),
                         firstDrop ?? -1))
        }
        // Alternating on-grid gaps must never lock, even though every timestamp is
        // grid aligned and the median happens to be an integer refresh multiple.
        var irregularPacer = Pacer(multiplier: 0)
        let refresh = 1.0 / 60
        var sourceTimes = [0.0]
        for frame in 1...180 {
            sourceTimes.append(sourceTimes.last! + Double(frame % 2 == 0 ? 2 : 3) * refresh)
            let target = sourceTimes.last! + 2 * refresh
            irregularPacer.updateDelay(interval: 2 * refresh, readyLatency: 0.014,
                                       now: target - refresh, target: target, refresh: refresh,
                                       times: Array(sourceTimes.suffix(5)))
            expect("variable on-grid cadence stays continuous", irregularPacer.lockedRefresh == 0
                   && irregularPacer.lockedSteps == 0)
        }
        var burst = Pacer(multiplier: 0)
        let shortHistory = (0..<5).map { Double($0) / 30 }
        for tick in 0...120 {
            let target = 1 + Double(tick) * refresh
            burst.updateDelay(interval: i, readyLatency: 0.014, now: target - refresh,
                              target: target, refresh: refresh, times: shortHistory)
        }
        expect("unchanged frames cannot acquire lock", burst.lockedRefresh == 0)
        var transition = Pacer(multiplier: 0)
        var evidence = [0.0]
        for frame in 1...40 {
            evidence.append(Double(frame) * i)
            let t = evidence.last! + 2 * refresh
            transition.updateDelay(interval: i, readyLatency: 0.014, now: t - refresh,
                                   target: t, refresh: refresh, times: Array(evidence.suffix(5)))
            if frame < 30 { expect("short stable burst stays continuous", transition.lockedRefresh == 0) }
        }
        expect("one second acquires lock", transition.lockedRefresh > 0)
        evidence.append(evidence.last! + 3 * refresh)
        var t = evidence.last! + 2 * refresh
        transition.updateDelay(interval: i, readyLatency: 0.014, now: t - refresh,
                               target: t, refresh: refresh, times: Array(evidence.suffix(5)))
        expect("changed multiple clears lock and steps", transition.lockedRefresh == 0 && transition.lockedSteps == 0)
        for _ in 0..<20 {
            evidence.append(evidence.last! + i)
            t = evidence.last! + 2 * refresh
            transition.updateDelay(interval: i, readyLatency: 0.014, now: t - refresh,
                                   target: t, refresh: refresh, times: Array(evidence.suffix(5)))
            expect("reacquisition needs fresh second", transition.lockedRefresh == 0)
        }
        for n in [2, 3] {
            var fixed = Pacer(multiplier: n)
            fixed.updateDelay(interval: i, readyLatency: 0.014, now: 1, target: 1)
            expect("fixed interval \(n)", abs(fixed.intervalPart - i * Double(n - 1) / Double(n)) < 1e-9)
        }

        func simulateFixedCadence(sourceHz: Int, multiplier: Int, steady: Bool, hz: Int = 120) {
            let refresh = 1 / Double(hz), interval = 1 / Double(sourceHz)
            let grid = hz / sourceHz, sourceSteps = grid / multiplier
            let name = "\(sourceHz)→\(hz) Hz \(multiplier)x \(steady ? "Video" : "Games")"
            let sourceOffset = 0.002
            let readyJitter = [0.016, 0.010, 0.013, 0.011, 0.014]
            let leadJitter = [-0.003, 0.003, -0.001, 0.001]
            let captureTimes = (0..<(8 * sourceHz)).map { Double($0) * interval + sourceOffset }
            let readyLatencies = captureTimes.indices.map { frame in
                steady && captureTimes[frame] >= 4 ? 0.010 : readyJitter[frame % readyJitter.count]
            }
            let readyTimes = zip(captureTimes, readyLatencies).map(+)
            var p = Pacer(multiplier: multiplier, steady: steady)
            var newest = -1, initialSteps = 0, initialGridTick = 0
            var holds = 0, flips = 0, cadenceErrors = 0, draws = 0, newestSourceTicks = 0
            var previousDraw: Int?
            let firstTick = 2 * hz, endTick = 8 * hz

            for tick in 0..<endTick {
                let target = Double(tick) * refresh
                let lead = refresh + (steady && target >= 4 ? -0.003 : leadJitter[tick % leadJitter.count])
                let now = target - lead
                while newest + 1 < readyTimes.count, readyTimes[newest + 1] <= now { newest += 1 }
                guard newest >= 0 else { continue }
                let first = max(0, newest - 4)
                let frames = Array(captureTimes[first...newest])
                p.updateDelay(interval: interval, readyLatency: readyLatencies[newest], now: now,
                              target: target, refresh: refresh, times: frames)
                // Qualify from actual arrivals, then count draws over six seconds of locked output.
                guard tick >= firstTick - 1 else { continue }
                let r = target - p.delay
                let decision = p.decide(times: frames, contentTime: r)
                var draw: Int?
                switch decision {
                case .single(let index, let kind):
                    draw = (first + index) * multiplier
                    if kind == .source, index == frames.count - 1, tick >= firstTick { newestSourceTicks += 1 }
                    if kind == .held { holds += 1; p.noteStarved() }
                    else { p.noteFed() }
                case .interpolate(let a, _, let phase):
                    draw = (first + a) * multiplier + Int((phase * Double(multiplier)).rounded())
                    p.noteFed()
                case nil:
                    break
                }
                if tick == firstTick {
                    initialSteps = p.lockedSteps
                    initialGridTick = Int(((r - sourceOffset) / refresh).rounded())
                }
                if tick >= firstTick {
                    if p.lockedRefresh != refresh || p.lockedSteps != initialSteps { flips += 1 }
                    let gridTick = initialGridTick + tick - firstTick
                    let source = gridTick / grid - first
                    let phase = gridTick % grid / sourceSteps
                    let expected: Pacer.Decision = phase == 0 ? .single(index: source, kind: .source)
                        : .interpolate(a: source, b: source + 1, t: Double(phase) / Double(multiplier))
                    if decision != expected || abs(r - sourceOffset - Double(gridTick) * refresh) > 1e-6 {
                        cadenceErrors += 1
                    }
                    if let draw, draw != previousDraw { draws += 1 }
                }
                previousDraw = draw
            }
            let expectedDraws = (endTick - firstTick) * sourceHz * multiplier / hz
            expect("\(name) interval reserve", abs(p.intervalPart - Double(grid - sourceSteps) * refresh) < 1e-9)
            expect("\(name) no holds", holds == 0)
            expect("\(name) constant locked steps", initialSteps > 0 && flips == 0)
            expect("\(name) exact cadence", cadenceErrors == 0)
            expect("\(name) consecutive distinct draws", draws == expectedDraws)
            if sourceHz == 60 { expect("\(name) presents the newest frame before its successor is ready", newestSourceTicks > 0) }

            let frames = Array(captureTimes[(newest - 4)...newest])
            for step in 0..<grid {
                let phase = step / sourceSteps
                let expected: Pacer.Decision = phase == 0 ? .single(index: 1, kind: .source)
                    : .interpolate(a: 1, b: 2, t: Double(phase) / Double(multiplier))
                for jitter in [-0.49, 0.49] {
                    check("\(name) grid step \(step) jitter \(jitter)",
                          p.decide(times: frames, contentTime: frames[1] + (Double(step) + jitter) * refresh), expected)
                }
            }
            for step in 0..<sourceSteps {
                check("\(name) newest source step \(step)",
                      p.decide(times: frames, contentTime: frames[4] + Double(step) * refresh), .single(index: 4, kind: .source))
            }
            check("\(name) missing next frame", p.decide(times: frames, contentTime: frames[4] + Double(sourceSteps) * refresh),
                  .single(index: 4, kind: .held))

            if steady {
                let wanted = p.intervalPart + p.readyPart + p.leadPart + p.jitterMargin
                expect("\(name) smaller budget would lower Games delay", wanted <= p.delay - refresh - 0.002)
                // A duplicate is filtered out of the store, leaving a gap in the source times.
                let before = p.delay
                let target = Double(endTick) * refresh
                p.updateDelay(interval: interval, readyLatency: 0.010, now: target - refresh + 0.003,
                              target: target, refresh: refresh, times: [frames[0], frames[1], frames[2], frames[4]])
                expect("\(name) duplicate clears lock", p.lockedRefresh == 0 && p.lockedSteps == 0)
                expect("\(name) duplicate resumes steady tracking", abs(p.delay - (before + 0.003 * (wanted - before))) < 1e-9)
                // Resume steady source frames after the duplicate and verify relocking doesn't dip and bounce.
                var resumed = [frames[0], frames[1], frames[2], frames[4]]
                var relocked = false, relockJumped = false
                for extra in 1...(2 * hz) {
                    let t = Double(endTick + extra) * refresh
                    let lead = refresh + leadJitter[extra % leadJitter.count]
                    let now = t - lead
                    let nextFrame = resumed.last! + interval
                    if nextFrame + 0.014 <= now {
                        resumed.append(nextFrame)
                        if resumed.count > 5 { resumed.removeFirst() }
                    }
                    let prevDelay = p.delay
                    let wasLocked = p.lockedRefresh > 0
                    p.updateDelay(interval: interval, readyLatency: readyJitter[extra % readyJitter.count],
                                  now: now, target: t, refresh: refresh, times: resumed)
                    if !wasLocked && p.lockedRefresh > 0 {
                        relocked = true
                        if abs(p.delay - prevDelay) > refresh * 0.5 + 1e-6 { relockJumped = true }
                    }
                    if relocked && p.delay < prevDelay - 1e-9 { relockJumped = true }
                }
                expect("\(name) relocks smoothly without dip", relocked && !relockJumped)
            }
            print("  pacing \(name): 6 s, steps \(initialSteps), flips \(flips), holds \(holds), cadence errors \(cadenceErrors), draws \(draws)/\(expectedDraws)")
        }
        simulateFixedCadence(sourceHz: 60, multiplier: 2, steady: false)
        simulateFixedCadence(sourceHz: 60, multiplier: 2, steady: true)
        simulateFixedCadence(sourceHz: 30, multiplier: 2, steady: false)
        simulateFixedCadence(sourceHz: 30, multiplier: 2, steady: false, hz: 60)
        simulateFixedCadence(sourceHz: 40, multiplier: 3, steady: false)

        let displayRefresh = 1.0 / 120
        for (sourceHz, multiplier) in [(50, 2), (24, 2), (30, 3), (60, 3)] {
            let interval = 1 / Double(sourceHz)
            let phase0 = interval / Double(multiplier)
            let name = "\(sourceHz)→120 Hz \(multiplier)x"
            var p = Pacer(multiplier: multiplier)
            var latest = 0.0
            var sourceTicks = 0, holds = 0
            for tick in 1...240 {
                let target = Double(tick) * displayRefresh, now = target - displayRefresh
                let newest = Int(floor((now - 0.012) / interval))
                guard newest >= 0 else { continue }
                let frames = (max(0, newest - 4)...newest).map { Double($0) * interval }
                latest = frames.last!
                p.updateDelay(interval: interval, readyLatency: 0.012, now: now, target: target,
                              refresh: displayRefresh, times: frames)
                expect("\(name) incompatible cadence stays unlocked", p.lockedRefresh == 0)
                let r = target - p.delay
                let decision = p.decide(times: frames, contentTime: r)
                if r >= latest, r < latest + phase0 - 1e-6 {
                    check("\(name) unlocked source tick \(tick)", decision, .single(index: frames.count - 1, kind: .source))
                    sourceTicks += 1
                }
                if case .single(_, .held) = decision { holds += 1 }
            }
            expect("\(name) unlocked cadence presents the newest frame without holds", sourceTicks > 0 && holds == 0)
            // A single retained frame still uses the last measured interval.
            for elapsed in [0, phase0 * 0.5, phase0 * 0.9] {
                check("\(name) unlocked source phase", p.decide(times: [latest], contentTime: latest + elapsed),
                      .single(index: 0, kind: .source))
            }
            check("\(name) unlocked starvation boundary", p.decide(times: [latest], contentTime: latest + phase0 * 1.05),
                  .single(index: 0, kind: .held))
            print("  pacing \(name): unlocked, newest-frame source ticks \(sourceTicks), holds \(holds)")
        }
        var unlockedAuto = Pacer(multiplier: 0)
        let interval60 = 1.0 / 60
        unlockedAuto.updateDelay(interval: interval60, readyLatency: 0.014, now: 0, target: displayRefresh,
                                 refresh: displayRefresh)
        let autoBudget = interval60 + 0.014 + displayRefresh + unlockedAuto.jitterMargin
        expect("60→120 Hz unlocked Auto reserves the full pipeline", unlockedAuto.lockedRefresh == 0
               && autoBudget > 2 * interval60 && abs(unlockedAuto.delay - autoBudget) < 1e-9)
        print(String(format: "  pacing 60→120 Hz unlocked Auto: delay %.2f ms (2 intervals %.2f ms)",
                     unlockedAuto.delay * 1000, 2 * interval60 * 1000))

        var margins: [Double] = []
        for hz in [60, 120] {
            var p = Pacer(multiplier: 2)
            p.updateDelay(interval: i, readyLatency: 0, now: 0, target: 0)
            p.noteStarved()
            for tick in 1...hz {
                p.updateDelay(interval: i, readyLatency: 0, now: Double(tick) / Double(hz),
                              target: Double(tick) / Double(hz))
            }
            margins.append(p.jitterMargin)
            expect("time decay", abs(p.jitterMargin - 0.002) < 1e-9)
        }
        expect("refresh-independent margin", abs(margins[0] - margins[1]) < 1e-9)
        var recovery = Pacer(multiplier: 0)
        recovery.updateDelay(interval: 0.125, readyLatency: 0.014, now: 0, target: 1 / 60.0)
        for tick in 1...60 {
            let now = Double(tick) / 60
            recovery.updateDelay(interval: i, readyLatency: 0.014, now: now, target: now + 1 / 60.0)
        }
        expect("hitch recovery within 1 s", abs(recovery.delay - (i + 0.014 + 1 / 60.0 + 0.0015)) < 0.005)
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
                          index: UInt64, prevAux: FrameAux? = nil, flow: FlowEstimator? = nil,
                          content: ContentType = .games) throws -> CapturedFrame {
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
            aux = flow.process(frame: tex, prev: prevAux, changeMask: mask, content: content).0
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

    /// Read the bits of a private rgba16Float flow texture through a shared copy.
    private static func readFlow(_ field: MTLTexture, on cmd: MTLCommandBuffer) -> [UInt16]? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: field.width, height: field.height, mipmapped: false)
        d.storageMode = .shared
        let shared = field.device.makeTexture(descriptor: d)!
        let blit = cmd.makeBlitCommandEncoder()!
        blit.copy(from: field, to: shared)
        blit.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }
        var raw = [UInt16](repeating: 0, count: field.width * field.height * 4)
        shared.getBytes(&raw, bytesPerRow: field.width * 8, from: MTLRegionMake2D(0, 0, field.width, field.height), mipmapLevel: 0)
        return raw
    }

    /// Median motion vector (full-res px) over the object's interior.
    static func sampleFlow(_ field: MTLTexture, renderer: Renderer) -> (x: Double, y: Double) {
        let raw = readFlow(field, on: renderer.makeCommandBuffer()!)!
        let sx = Double(width) / Double(field.width), sy = Double(height) / Double(field.height)
        // Interior of the object's position in A (field a lives on A's grid), inset to avoid edges.
        var xs: [Double] = [], ys: [Double] = []
        let x0 = Int(Double(objOrigin.x + 120) / sx), x1 = Int(Double(objOrigin.x + objSize.w - 120) / sx)
        let y0 = Int(Double(objOrigin.y + 100) / sy), y1 = Int(Double(objOrigin.y + objSize.h - 100) / sy)
        for y in y0..<y1 { for x in x0..<x1 {
            let i = (y * field.width + x) * 4
            xs.append(Double(Float16(bitPattern: raw[i])) * sx)
            ys.append(Double(Float16(bitPattern: raw[i + 1])) * sy)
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
        if t == 0.5 {
            // Widen before adding so odd sums round up without overflow. Swift can
            // vectorize this as a rounding halving add across all BGRA channels.
            return [UInt8](unsafeUninitializedCapacity: a.count) { out, count in
                for i in a.indices {
                    out[i] = UInt8((UInt16(a[i]) + UInt16(b[i]) + 1) >> 1)
                }
                count = a.count
            }
        }
        func reference(_ x: UInt8, _ y: UInt8) -> UInt8 {
            UInt8((Double(x) * (1 - t) + Double(y) * t).rounded())
        }
        return [UInt8](unsafeUninitializedCapacity: a.count) { out, count in
            count = a.count
            // Amortize the table over at least four bytes per entry.
            let pairCount = 256 * 256
            guard a.count >= 4 * pairCount, (0...1).contains(t) else {
                for i in a.indices { out[i] = reference(a[i], b[i]) }
                return
            }

            // The weighted sum plus half a unit fits in UInt32 (255.5 * 2^24).
            // Wrapping operators let Swift vectorize the loop without overflow checks.
            let scale: UInt32 = 1 << 24
            let right = UInt32((t * Double(scale)).rounded()), left = scale - right
            func blend(_ x: UInt8, _ y: UInt8) -> UInt8 {
                UInt8((UInt32(x) &* left &+ UInt32(y) &* right &+ scale / 2) >> 24)
            }

            // Quantizing t can change rounding near half-integers. Only use the
            // integer loop if it agrees with Double for every possible byte pair.
            var exact = true
            var table = [UInt8](repeating: 0, count: pairCount)
            for i in table.indices {
                let x = UInt8(i >> 8), y = UInt8(i & 255)
                table[i] = reference(x, y)
                if table[i] != blend(x, y) { exact = false }
            }
            if exact {
                for i in a.indices { out[i] = blend(a[i], b[i]) }
            } else {
                for i in a.indices { out[i] = table[Int(a[i]) << 8 | Int(b[i])] }
            }
        }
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
