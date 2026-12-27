import Metal
import XCTest
@testable import Midframe

final class VideoInterpolationTests: XCTestCase {
    func testCaptureReservesOneRunningAndOneQueuedVideoInference() {
        for (content, admitted) in [(ContentType.video, [true, true, false]),
                                    (.games, [true, false, false]), (.anime, [true, false, false])] {
            XCTAssertEqual((0...2).map { Capture.shouldReserveInference(content: content, inFlight: $0) }, admitted)
        }
    }

    func testCaptureSuppressesClassicWhenMovingNeuralVideoMissesInference() {
        func suppress(_ content: ContentType = .video, available: Bool = true, enabled: Bool = true,
                      cut: Bool = false, changed: Double = 0.015, inferred: Bool = false) -> Bool {
            Capture.shouldSuppressClassicFallback(content: content, neuralAvailable: available, neuralEnabled: enabled,
                                                  isCut: cut, changedFraction: changed, hasNeuralOutput: inferred)
        }
        XCTAssertTrue(suppress())
        XCTAssertTrue(suppress(changed: 0.3))
        XCTAssertFalse(suppress(changed: 0.0149))
        XCTAssertFalse(suppress(available: false))
        XCTAssertFalse(suppress(enabled: false))
        XCTAssertFalse(suppress(cut: true))
        XCTAssertFalse(suppress(inferred: true))
        XCTAssertFalse(suppress(.games))
        XCTAssertFalse(suppress(.anime))
    }

    func testNeuralVideoOnlyUsesTightTwoSidedDominantMatches() throws {
        let fixture = try Fixture()
        // The model samples the centre (40 and 92). The classic vector samples x±8.
        let a = try fixture.gray { x, _ in x == 40 ? 80 : 40 }
        let clean = try fixture.gray { x, _ in x == 56 ? 82 : 92 }
        let loose = try fixture.gray { x, _ in x == 56 ? 96 : 92 }
        let goodModel = try fixture.gray { x, _ in x == 56 ? 82 : 56 }
        let local = SIMD4<Float16>(2, 0, 0, 0) // Two blocks, 16 full-resolution pixels.
        let pan: [SIMD2<Float>] = [SIMD2(16, 0)]

        for (b, globals, backward) in [(clean, [], local), (loose, pan, local), (clean, pan, .zero)] {
            let job = try fixture.job(a, b, classicA: local, classicB: backward, globals: globals)
            XCTAssertEqual(try fixture.sample(job), 66)
            XCTAssertEqual(try fixture.sample(job, debug: .branch), 0) // Model, green.
        }
        let rigid = try fixture.job(a, clean, classicA: local, classicB: local, globals: pan)
        XCTAssertEqual(try fixture.sample(rigid), 81)
        XCTAssertEqual(try fixture.sample(rigid, debug: .branch), 255) // Classic, blue.
        let coherent = try fixture.job(a, goodModel, classicA: local, classicB: local, globals: pan)
        XCTAssertEqual(try fixture.sample(coherent), 48)
        XCTAssertEqual(try fixture.sample(coherent, debug: .branch), 0)

        // The center still differs by 16/255. The moving model now misses a nearby edge.
        let moving: (Int) -> SIMD4<Float16> = { _ in SIMD4(-4, 0, 4, 0) }
        let missedEdge = try fixture.job(a, goodModel, classicA: local, classicB: local, globals: pan, model: moving)
        XCTAssertEqual(try fixture.sample(missedEdge), 81)
        XCTAssertEqual(try fixture.sample(missedEdge, debug: .branch), 255)
        XCTAssertEqual(try fixture.render(missedEdge), try fixture.render(missedEdge, useFastPass: false))
    }

    func testNeuralVideoStaticPixelsNeedSupportAndAnEdgeUnderMotion() throws {
        let fixture = try Fixture()
        let model: (Int) -> SIMD4<Float16> = { _ in SIMD4(-8, 0, 8, 0) }
        let pan: [SIMD2<Float>] = [SIMD2(-24, 0)]
        let edgeA = try fixture.gray { x, y in abs(x - 48) <= 1 && abs(y - 32) <= 1 ? 110 : 65 }
        let isolatedB = try fixture.gray { x, y in
            if x == 48 && y == 32 { return 110 }
            if x == 50 && y == 32 { return 65 }
            return 80
        }
        let isolated = try fixture.job(edgeA, isolatedB, globals: pan, model: model)
        XCTAssertLessThan(try fixture.sample(isolated), 80)
        XCTAssertEqual(try fixture.sample(isolated, debug: .branch), 0)

        let flat = try fixture.gray { x, y in abs(x - 48) <= 3 && abs(y - 32) <= 3 ? 110 : 65 }
        let smooth = try fixture.job(flat, flat, globals: pan, model: model)
        XCTAssertEqual(try fixture.sample(smooth), 65)
        XCTAssertEqual(try fixture.sample(smooth, debug: .branch), 0)

        let overlay = try fixture.job(edgeA, edgeA, globals: pan, model: model)
        XCTAssertEqual(try fixture.sample(overlay), 110)
        XCTAssertEqual(try fixture.sample(overlay, debug: .branch), 77) // Static, gray.
    }

    func testNeuralVideoRecoversScrollingCreditsWithDominantMotion() throws {
        let fixture = try Fixture()
        func credits(x: Int, y: Int) -> UInt8 {
            (22..<35).contains(y) && x % 8 < 5 ? 230 : 20
        }
        let a = try fixture.gray { credits(x: $0, y: $1) }
        let b = try fixture.gray { credits(x: $0, y: $1 - 16) }
        let field = SIMD4<Float16>(0, 2, 0, 0)
        let job = try fixture.job(a, b, classicA: field, classicB: field, globals: [SIMD2(0, 16)])
        XCTAssertEqual(try fixture.sample(job), 230)
        XCTAssertEqual(try fixture.sample(job, debug: .branch), 255)
        XCTAssertEqual(try fixture.render(job), try fixture.render(job, useFastPass: false))
    }

    func testNeuralVideoFallsBackOnInconsistentFlowButKeepsCoherentVisibility() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { _, _ in 60 }
        let b = try fixture.gray { _, _ in 160 }
        for (t, nearest) in [(Float(0.2), UInt8(60)), (0.5, 160)] {
            let broken = try fixture.job(a, b, t: t, model: { _ in SIMD4(5, 0, 5, 0) })
            XCTAssertEqual(try fixture.sample(broken), nearest)
            XCTAssertEqual(try fixture.sample(broken, debug: .branch), 191) // Fallback, pink.
        }
        let coherent = try fixture.job(a, b, t: 0.2, model: { _ in SIMD4(-4, 0, 4, 0) }, visibility: 0)
        XCTAssertEqual(try fixture.sample(coherent), 160)
        XCTAssertEqual(try fixture.sample(coherent, debug: .branch), 0)
    }

    func testNeuralVideoHandlesFixedPointFailureAtEarlyPhase() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { _, _ in 60 }
        let b = try fixture.gray { _, _ in 81 }
        // At x=46, tracing to the midpoint alternates between two opposing trajectories.
        let flow: (Int) -> SIMD4<Float16> = { x in x < 12 ? SIMD4(-12, 0, 12, 0) : SIMD4(12, 0, -12, 0) }
        let early = try fixture.job(a, b, t: 0.2, model: flow)
        XCTAssertEqual(try fixture.sample(early, x: 46), 60)
        XCTAssertEqual(try fixture.sample(early, x: 46, debug: .branch), 191)
        let midpoint = try fixture.job(a, b, t: 0.5, model: flow)
        XCTAssertEqual(try fixture.sample(midpoint, x: 46), 70)
        XCTAssertEqual(try fixture.sample(midpoint, x: 46, debug: .branch), 0)
    }

    func testNeuralVideoKeepsBilinearFlowAcrossAMotionBoundary() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { x, _ in UInt8(clamping: 30 + 3 * x) }
        let b = try fixture.gray { x, _ in UInt8(clamping: 30 + 3 * x - 46) }
        let consistent: (Int) -> SIMD4<Float16> = { x in x < 12 ? SIMD4(-8, 0, 8, 0) : .zero }
        let job = try fixture.job(a, b, model: consistent, visibility: 255)
        let output = try fixture.render(job)
        let samples = (46...49).map { output[(32 * fixture.width + $0) * 4] }
        // The bilinear trajectory moves the sample in A by -7, -5, -3, then -1 pixels.
        XCTAssertEqual(samples, [147, 156, 165, 174])
        XCTAssertEqual(output, try fixture.render(job, useFastPass: false))
    }

    func testNeuralVideoSmoothlyRejectsModerateAndStrongTrajectoryErrors() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { _, _ in 60 }
        for (level, partialRange) in [(UInt8(111), 91...96), (137, 110...115)] {
            let b = try fixture.gray { _, _ in level }
            func sample(error: Float16) throws -> UInt8 {
                try fixture.sample(fixture.job(a, b, model: { _ in SIMD4(0, 0, error, 0) }))
            }
            XCTAssertTrue(partialRange.contains(Int(try sample(error: 2.5))))
            let stronger = try sample(error: 3.25)
            XCTAssertGreaterThan(Int(stronger), partialRange.upperBound)
            XCTAssertLessThan(stronger, level)
            let strongest = try sample(error: 4)
            XCTAssertGreaterThan(strongest, stronger)
            if level == 137 { XCTAssertEqual(strongest, level) }
        }
    }

    func testNeuralVideoPreservesOpposingMotionWhenNearestWouldReplaceTheSurface() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { _, _ in 60 }
        let b = try fixture.gray { x, _ in x == 48 ? 220 : 137 }
        let opposing = try fixture.job(a, b, model: { _ in SIMD4(-6, 0, 10, 0) })
        let sameDirection = try fixture.job(a, b, model: { _ in SIMD4(6, 0, 10, 0) })
        XCTAssertEqual(try fixture.sample(opposing), 98)
        XCTAssertEqual(try fixture.sample(sameDirection), 220)
    }

    func testNeuralVideoMeasuresFlowShearInModelPixels() throws {
        let edge: (Int) -> SIMD4<Float16> = { x in x < 12 ? SIMD4(-1.5, 0, 1.5, 0) : SIMD4(1.5, 0, -1.5, 0) }
        var samples: [UInt8] = []
        for scale in [1, 3] {
            let fixture = try Fixture(width: 96 * scale, height: 64 * scale)
            let a = try fixture.gray { _, _ in 60 }
            let b = try fixture.gray { _, _ in 130 }
            let x = (97 * scale - 1) / 2
            let sheared = try fixture.job(a, b, model: edge)
            let stable = try fixture.job(a, b)
            let sample = try fixture.sample(sheared, x: x)
            XCTAssertGreaterThan(sample, try fixture.sample(stable, x: x))
            samples.append(sample)
        }
        XCTAssertEqual(samples[0], samples[1])
    }

    func testClassicVideoFallsBackOnlyOnStrongTwoSidedColorMismatch() throws {
        let fixture = try Fixture()
        fixture.renderer.engine = .classic
        let a = try fixture.gray { _, _ in 40 }
        let moderate = try fixture.gray { _, _ in 120 }
        XCTAssertEqual(try fixture.sample(fixture.job(a, moderate)), 80)
        let strong = try fixture.gray { _, _ in 240 }
        XCTAssertEqual(try fixture.sample(fixture.job(a, strong)), 240)
    }

    func testClassicVideoPreservesHighContrastWatermarkEdgeOnOneSidedMatch() throws {
        let fixture = try Fixture()
        fixture.renderer.engine = .classic
        let a = try fixture.gray { x, _ in x == 40 ? 230 : 50 }
        let b = try fixture.gray { x, _ in x == 56 ? 20 : (x == 40 ? 45 : 90) }
        // At x=48, the forward vector sees the bright edge in A and is validated
        // only by A. The opposing vector's dark samples have a smaller color error.
        let local = SIMD4<Float16>(2, 0, 0, 0)
        let job = try fixture.job(a, b, classicA: local, classicB: -local)
        let diagnostic = try fixture.render(job, debug: .branch)
        let offset = (32 * fixture.width + 48) * 4
        XCTAssertEqual(Array(diagnostic[offset..<(offset + 4)]), [255, 0, 255, 255]) // A only, magenta.
        XCTAssertEqual(try fixture.sample(job), 230)
        XCTAssertEqual(try fixture.render(job), try fixture.render(job, useFastPass: false))
    }

    func testVideoHUDLocksTranslucentWatermarkAndReleasesForeground() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { x, _ in x == 48 ? 100 : (x == 49 ? 80 : 40) }
        // The marked pixels straddle the Video HUD threshold of 0.15.
        let b = try fixture.gray { x, _ in x == 48 ? 138 : (x == 49 ? 120 : 170) }
        let hud = try fixture.texture(.r8Unorm, fixture.width, fixture.height) { x, _ in
            UInt8(x == 48 || x == 49 ? 255 : 0)
        }
        let model: (Int) -> SIMD4<Float16> = { _ in SIMD4(-8, 0, 8, 0) }
        let field = SIMD4<Float16>(2, 0, 0, 0)
        let marked = try fixture.job(a, b, classicA: field, classicB: field, model: model, hud: hud)
        let unmarked = try fixture.job(a, b, classicA: field, classicB: field, model: model)
        for engine in [Engine.classic, .neural] {
            fixture.renderer.engine = engine
            XCTAssertEqual(try fixture.sample(marked), 119)
            XCTAssertNotEqual(try fixture.sample(unmarked), 119)
            XCTAssertEqual(try fixture.sample(marked, x: 49), try fixture.sample(unmarked, x: 49))
            XCTAssertNotEqual(try fixture.sample(marked, x: 49), 100)
            XCTAssertEqual(try fixture.render(marked), try fixture.render(marked, useFastPass: false))
        }
    }

    func testNeuralVideoLearnedConfidenceCanRejectACleanMatch() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { _, _ in 90 }
        let b = try fixture.gray { _, _ in 98 }
        let confident = try fixture.job(a, b, learnedConfidence: 1)
        let uncertain = try fixture.job(a, b, learnedConfidence: 0.05)
        XCTAssertEqual(try fixture.sample(confident), 94)
        XCTAssertEqual(try fixture.sample(uncertain), 98)
        XCTAssertEqual(try fixture.sample(uncertain, debug: .branch), 191)
        XCTAssertEqual(try fixture.render(uncertain), try fixture.render(uncertain, useFastPass: false))
    }

    func testVideoFastPassMatchesFullShadersAtAndAroundMidpoint() throws {
        let fixture = try Fixture()
        let a = try fixture.gray { x, _ in UInt8(20 + 2 * x) }
        let b = try fixture.gray { x, _ in UInt8(21 + 2 * max(0, x - 16)) }
        let field = SIMD4<Float16>(2, 0, 0, 0)
        let coherent: (Int) -> SIMD4<Float16> = { _ in SIMD4(-4, 0, 4, 0) }
        let divergent: (Int) -> SIMD4<Float16> = { _ in SIMD4(-2, 0, 2, 0) }
        let pan: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(16, 0), SIMD2(16, 0)]
        let global = try fixture.job(a, b, classicA: field, classicB: field, globals: pan, model: divergent)
        let local = try fixture.job(a, b, classicA: field, classicB: field, globals: pan, model: coherent)
        XCTAssertEqual(try fixture.sample(global, debug: .branch), 255) // Global match.
        XCTAssertEqual(try fixture.sample(local, debug: .branch), 0) // Model blend.
        for (engine, model) in [(Engine.classic, coherent), (.neural, coherent), (.neural, divergent)] {
            fixture.renderer.engine = engine
            for t: Float in [0.2, 0.491, 0.5, 0.509, 0.8] {
                for globals in [[], pan] {
                    let job = try fixture.job(a, b, t: t, classicA: field, classicB: field,
                                              globals: globals, model: model)
                    let fast = try fixture.render(job)
                    let full = try fixture.render(job, useFastPass: false)
                    let differing = zip(fast, full).enumerated().filter { $0.element.0 != $0.element.1 }
                    XCTAssertTrue(differing.isEmpty, "\(engine) t=\(t) globals=\(globals.count): "
                        + "\(differing.count) bytes differ, starting at \(differing.prefix(6))")
                }
            }
        }
    }

    func testVideoQualityGateUsesBoxAveragedLumaTolerance() throws {
        let fixture = try Fixture()
        let w = 8, h = 8
        let gate = try QualityGate(device: fixture.device)
        let a = try fixture.texture(.r16Float, w, h) { _, _ in Float16(0.4) }
        let fa = try fixture.texture(.rgba16Float, w, h) { _, _ in SIMD4<Float16>.zero }
        let fb = try fixture.texture(.rgba16Float, w, h) { _, _ in SIMD4<Float16>(8, 0, 0, 0) }

        for (content, mismatch, shouldGate) in [(ContentType.games, 0.09, true), (.video, 0.09, false),
                                                (.video, 0.11, true), (.anime, 0.11, false)] {
            // Alternating signs keep mean luma constant and exercise the motion confidence gate.
            let b = try fixture.texture(.r16Float, w, h) { x, _ in Float16(0.4 + (x.isMultiple(of: 2) ? mismatch : -mismatch)) }
            gate.reset()
            let result = gate.evaluate(prevLuma: a, curLuma: b, flowA: fa, flowB: fb,
                                       neuralFlow: nil, changeMask: nil, changedFraction: 1,
                                       hasDominantMotion: false, content: content)
            XCTAssertEqual(result.shouldGate, shouldGate)
            XCTAssertFalse(result.isFadeOrFlash)
            XCTAssertEqual(result.lowConfidenceFraction, shouldGate ? 1 : 0)
        }
    }

    func testVideoQualityGateCountsPartialThreadgroupsAtBothEdges() throws {
        let fixture = try Fixture()
        let gate = try QualityGate(device: fixture.device)
        for (w, h) in [(1, 1), (31, 1), (32, 1), (33, 17), (65, 33), (480, 270)] {
            gate.reset()
            let a = try fixture.texture(.r16Float, w, h) { _, _ in Float16(0.25) }
            let b = try fixture.texture(.r16Float, w, h) { _, _ in Float16(0.375) }
            let fa = try fixture.texture(.rgba16Float, w, h) { _, _ in SIMD4<Float16>.zero }
            // Only the last row and column move. Only the last row fails the confidence check.
            let fb = try fixture.texture(.rgba16Float, w, h) { _, y in
                SIMD4<Float16>(y == h - 1 ? 8 : 0, 0, 0, 0)
            }
            let mask = try fixture.texture(.r8Unorm, w, h) { x, y in
                x == w - 1 || y == h - 1 ? UInt8(255) : 0
            }
            let moving = w + h - 1
            let result = gate.evaluate(prevLuma: a, curLuma: b, flowA: fa, flowB: fb, neuralFlow: nil,
                                       changeMask: mask, changedFraction: Double(moving) / Double(w * h),
                                       hasDominantMotion: false, content: .video)
            XCTAssertEqual(result.meanLumaDelta, 0.125)
            XCTAssertEqual(result.lowConfidenceFraction, Float(w) / Float(moving))
            XCTAssertFalse(result.isFadeOrFlash)
            XCTAssertEqual(result.shouldGate, moving >= 32)
        }
    }

    func testVideoChangeMaskCoversTheGapBetweenFastMovingObjects() throws {
        let fixture = try Fixture()
        let flow = try FlowEstimator(device: fixture.device)
        let detector = try ChangeDetector(device: fixture.device, pool: flow.pool, queue: flow.queue)
        let a = try fixture.gray { x, y in (16..<24).contains(x) && (32..<40).contains(y) ? 220 : 40 }
        let b = try fixture.gray { x, y in (64..<72).contains(x) && (32..<40).contains(y) ? 220 : 40 }
        let prev = flow.process(frame: a, prev: nil, skipGlobalMotion: true).0

        for (content, expected) in [(ContentType.games, UInt8(0)), (.anime, 0), (.video, 255)] {
            let raw = try XCTUnwrap(detector.compare(a, b).mask)
            let aux = flow.process(frame: b, prev: prev, changeMask: raw, content: content, skipGlobalMotion: true).0
            let mask = try XCTUnwrap(aux.changeMask)
            let center = try fixture.texture(.r8Unorm, 1, 1) { _, _ in UInt8(0) }
            let cmd = try XCTUnwrap(flow.queue.makeCommandBuffer())
            let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
            blit.copy(from: mask, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 5, y: 4, z: 0),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: center, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
            blit.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertEqual(cmd.status, .completed)
            var pixel: UInt8 = 0
            center.getBytes(&pixel, bytesPerRow: 1, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            XCTAssertEqual(pixel, expected, content.rawValue)
        }
    }
}

private struct Fixture {
    let device: MTLDevice
    let renderer: Renderer
    let pool: TexturePool
    let width: Int
    let height: Int
    let modelWidth = 24, modelHeight = 16

    init(width: Int = 96, height: Int = 64) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Video interpolation requires Metal") }
        self.device = device
        self.width = width
        self.height = height
        renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.content = .video
        renderer.engine = .neural
        pool = TexturePool(device: device)
    }

    func texture<Pixel>(_ format: MTLPixelFormat, _ w: Int, _ h: Int,
                        pixel: (Int, Int) -> Pixel) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let pixels = (0..<h).flatMap { y in (0..<w).map { x in pixel(x, y) } }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: w * MemoryLayout<Pixel>.stride)
        }
        return texture
    }

    func gray(_ pixel: (Int, Int) -> UInt8) throws -> MTLTexture {
        try texture(.bgra8Unorm, width, height) { x, y in
            let value = pixel(x, y)
            return SIMD4<UInt8>(value, value, value, 255)
        }
    }

    func job(_ a: MTLTexture, _ b: MTLTexture, t: Float = 0.5, classicA: SIMD4<Float16> = .zero,
             classicB: SIMD4<Float16> = .zero, globals: [SIMD2<Float>] = [],
             model: (Int) -> SIMD4<Float16> = { _ in .zero }, visibility: UInt8 = 128,
             hud: MTLTexture? = nil, learnedConfidence: Float16? = nil) throws -> Renderer.Job {
        let block = FlowEstimator.baseDownscale
        let fa = try texture(.rgba16Float, width / block, height / block) { _, _ in classicA }
        let fb = try texture(.rgba16Float, width / block, height / block) { _, _ in classicB }
        let n = try texture(.rgba16Float, modelWidth, modelHeight) { x, _ in model(x) }
        let k: MTLTexture
        if let learnedConfidence {
            k = try texture(.rg16Float, modelWidth, modelHeight) { _, _ in
                SIMD2(Float16(visibility) / 255, learnedConfidence)
            }
        } else {
            k = try texture(.r8Unorm, modelWidth, modelHeight) { _, _ in visibility }
        }
        let aux = FrameAux(pyramid: [], flowFromPrev: nil, tiles: nil, tileCount: 0, tileSetID: 0,
                           globalMotion: globals, pool: pool)
        aux.neural = (n, k)
        aux.hudMask = hud
        let prev = CapturedFrame(index: 0, texture: a, displayTime: 0, arrivalTime: 0, aux: nil)
        let next = CapturedFrame(index: 1, texture: b, displayTime: 1, arrivalTime: 0, aux: aux)
        return .interpolate(prev, next, flow: (fa, fb), t: t)
    }

    // Sample the blue channel, which distinguishes the branch diagnostics used by the tests.
    func sample(_ job: Renderer.Job, x: Int = 48, debug: DebugView = .off) throws -> UInt8 {
        let pixels = try render(job, debug: debug)
        return pixels[(32 * width + x) * 4]
    }

    func render(_ job: Renderer.Job, debug: DebugView = .off, useFastPass: Bool = true) throws -> [UInt8] {
        try Eval.render(device, renderer, job, width, height, debugMode: debug.mode, useFastPass: useFastPass)
    }
}
