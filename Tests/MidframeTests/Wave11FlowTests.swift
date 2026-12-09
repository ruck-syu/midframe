import Metal
import XCTest
@testable import Midframe

final class Wave11FlowTests: XCTestCase {
    func testLightweightFlowRequiresReservedGamesInferenceOutsideRelief() {
        for content in ContentType.allCases {
            XCTAssertEqual(Capture.shouldUseLightweightFlow(content: content, reservedInference: true, relief: false),
                           content == .games)
            // Classic mode, a busy model, and deadline skips all leave the pair unreserved.
            XCTAssertFalse(Capture.shouldUseLightweightFlow(content: content, reservedInference: false, relief: false))
            XCTAssertFalse(Capture.shouldUseLightweightFlow(content: content, reservedInference: true, relief: true))
            XCTAssertFalse(Capture.shouldUseLightweightFlow(content: content, reservedInference: false, relief: true))
        }
    }

    func testClassicFlowRecoveryRequiresMissingNeuralOutputOnCurrentFrameOutsideRelief() {
        XCTAssertTrue(Capture.shouldRecoverClassicFlow(hasNeuralOutput: false, isCurrent: true, reliefActive: false))
        XCTAssertFalse(Capture.shouldRecoverClassicFlow(hasNeuralOutput: true, isCurrent: true, reliefActive: false))
        XCTAssertFalse(Capture.shouldRecoverClassicFlow(hasNeuralOutput: false, isCurrent: false, reliefActive: false))
        XCTAssertFalse(Capture.shouldRecoverClassicFlow(hasNeuralOutput: false, isCurrent: true, reliefActive: true))
    }

    func testLightweightFlowProvidesBidirectionalFieldsAndDominantPan() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Flow estimation requires Metal") }
        let flow = try FlowEstimator(device: device)
        let detector = try ChangeDetector(device: device, pool: flow.pool, queue: flow.queue)
        let size = GlobalMotion.tileSize * 2
        let block = FlowEstimator.baseDownscale
        let grid = size / block
        let pan = block * 2
        var seed: UInt32 = 42
        let luma = (0..<(grid * grid)).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return seed >> 24
        }
        let frameA = try makeFrame(device, size: size, block: block, luma: luma, pan: 0)
        let frameB = try makeFrame(device, size: size, block: block, luma: luma, pan: pan)
        let prev = flow.process(frame: frameA, prev: nil).0
        let referenceMask = try XCTUnwrap(detector.compare(frameA, frameB).mask)
        let reference = flow.process(frame: frameB, prev: prev, changeMask: referenceMask).0
        let changes = detector.compare(frameA, frameB)
        let mask = try XCTUnwrap(changes.mask)
        let (aux, pending) = flow.processPipelined(frame: .bgra(frameB), prev: prev, changeMask: mask,
                                                 neural: nil, lightweightFlow: true, onFlowComplete: { _ in })
        let restoreClassic = try XCTUnwrap(flow.makeClassicFlowFallback(for: aux, prev: prev))
        let group = try XCTUnwrap(pending)
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        let fields = try XCTUnwrap(aux.flowFromPrev)
        let prevLuma = try XCTUnwrap(prev.retainLumaLevel0())
        let curLuma = try XCTUnwrap(aux.retainLumaLevel0())
        XCTAssertEqual(curLuma.texture.pixelFormat, .r16Float)
        XCTAssertEqual(curLuma.texture.width, grid)
        XCTAssertEqual(curLuma.texture.height, grid)
        XCTAssertEqual(aux.copy?.storageMode, .private)
        XCTAssertEqual(aux.changeMask?.pixelFormat, .r8Unorm)
        let dominant = try XCTUnwrap(aux.globalMotion.first)
        XCTAssertEqual(dominant.x, Float(pan), accuracy: 0.5)
        XCTAssertEqual(dominant.y, 0, accuracy: 0.5)

        for field in [fields.a, fields.b] {
            XCTAssertEqual(field.pixelFormat, .rgba16Float)
            XCTAssertEqual(field.width, curLuma.texture.width)
            XCTAssertEqual(field.height, curLuma.texture.height)
            let bits = try readField(field, on: flow.queue)
            let center = ((grid / 2) * grid + grid / 2) * 4
            XCTAssertEqual(Float(Float16(bitPattern: bits[center])), Float(pan / block), accuracy: 0.125)
            XCTAssertEqual(Float(Float16(bitPattern: bits[center + 1])), 0, accuracy: 0.125)
        }

        let gate = try QualityGate(device: device, queue: flow.queue)
        let tracker = try HUDMaskTracker(device: device, pool: flow.pool, queue: flow.queue)
        let result = gate.evaluateAndTrackHUD(hudTracker: tracker, prevLuma: prevLuma.texture,
                                              curLuma: curLuma.texture, flowA: fields.a, flowB: fields.b,
                                              neuralFlow: nil, changeMask: aux.changeMask,
                                              changedFraction: Double(changes.changedBlocks) / Double(grid * grid),
                                              hasDominantMotion: true, content: .games, evaluateGate: true)
        XCTAssertEqual(result.assessment?.shouldGate, false)
        aux.hudMask = try XCTUnwrap(result.hudMask)

        // Capture can release its analysis inputs before learning that inference failed.
        prev.releaseAnalysisInputs()
        aux.releaseAnalysisInputs()
        _ = restoreClassic()
        let recovered = try XCTUnwrap(aux.flowFromPrev)
        let expected = try XCTUnwrap(reference.flowFromPrev)
        XCTAssertEqual(try readField(recovered.a, on: flow.queue), try readField(expected.a, on: flow.queue))
        XCTAssertEqual(try readField(recovered.b, on: flow.queue), try readField(expected.b, on: flow.queue))
    }

    private func makeFrame(_ device: MTLDevice, size: Int, block: Int, luma: [UInt32], pan: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                            width: size, height: size, mipmapped: false)
        desc.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let stride = size / block
        var pixels = [UInt32](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let value = luma[(y / block) * stride + max(0, x - pan) / block]
                pixels[y * size + x] = 0xff000000 | (value * 0x010101)
            }
        }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: size * MemoryLayout<UInt32>.stride)
        }
        return texture
    }

    private func readField(_ field: MTLTexture, on queue: MTLCommandQueue) throws -> [UInt16] {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: field.pixelFormat,
                                                            width: field.width, height: field.height, mipmapped: false)
        desc.storageMode = .shared
        let readable = try XCTUnwrap(field.device.makeTexture(descriptor: desc))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.copy(from: field, to: readable)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var bits = [UInt16](repeating: 0, count: field.width * field.height * 4)
        bits.withUnsafeMutableBytes {
            readable.getBytes($0.baseAddress!, bytesPerRow: field.width * 8,
                              from: MTLRegionMake2D(0, 0, field.width, field.height), mipmapLevel: 0)
        }
        return bits
    }
}
