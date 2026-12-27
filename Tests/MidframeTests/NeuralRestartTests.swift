import CoreML
import Metal
import XCTest
@testable import Midframe

final class NeuralRestartTests: XCTestCase {
    func testRestartKeyTracksResourcesAndComputeUnits() throws {
        guard ProcessInfo.processInfo.environment["MIDFRAME_MODEL"] == nil else { throw XCTSkip("Custom model") }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mlmodelc")
        let weights = dir.appendingPathComponent("weights/weight.bin")
        try fm.createDirectory(at: weights.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try Data([1]).write(to: weights)
        let key = try XCTUnwrap(NeuralFlow.RestartKey(dir, units: .cpuOnly))
        XCTAssertEqual(NeuralFlow.RestartKey(dir, units: .cpuOnly), key)
        XCTAssertNotEqual(NeuralFlow.RestartKey(dir, units: .all), key)
        try Data([2]).write(to: weights, options: .atomic)
        XCTAssertNotEqual(NeuralFlow.RestartKey(dir, units: .cpuOnly), key)
        try fm.removeItem(at: weights)
        try fm.createSymbolicLink(at: weights, withDestinationURL: dir)
        XCTAssertNil(NeuralFlow.RestartKey(dir, units: .cpuOnly))
    }

    func testExclusiveHandoffPreservesOutputsAndRejectsFailedModel() throws {
        guard ProcessInfo.processInfo.environment["MIDFRAME_MODEL"] == nil,
              let url = NeuralFlow.locateModel(content: .games), url.pathExtension == "mlpackage",
              let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal and the Games package") }
        let compiled = try MLModel.compileModel(at: url)
        defer { try? FileManager.default.removeItem(at: compiled) }
        func make(_ previous: NeuralFlow.RestartModel? = nil) throws -> NeuralFlow {
            try NeuralFlow(device: device, modelURL: compiled, computeUnits: .cpuOnly, restartingWith: previous)
        }
        func buffer(_ width: Int, _ height: Int, _ fill: Int32) throws -> CVPixelBuffer {
            var result: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &result), kCVReturnSuccess)
            let buffer = try XCTUnwrap(result)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)), fill, CVPixelBufferGetDataSize(buffer))
            return buffer
        }
        let old = try make()
        let a = try buffer(old.inputWidth, old.inputHeight, 23)
        let b = try buffer(old.inputWidth, old.inputHeight, 157)
        func outputs(_ flow: NeuralFlow) throws -> [Data] {
            let result = try flow.infer(a, b)
            defer { flow.recycle(result) }
            return [result.flow, result.mask].map { texture in
                let stride = texture.width * (texture.pixelFormat == .rgba16Float ? 8 : flow.hasConfidenceChannel ? 4 : 2)
                var data = Data(count: stride * texture.height)
                data.withUnsafeMutableBytes { bytes in
                    texture.getBytes(bytes.baseAddress!, bytesPerRow: stride,
                                     from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
                }
                return data
            }
        }
        let expected = try outputs(old)
        let lock = NSLock()
        var tokens = [NeuralFlow.RestartModel]()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            if let token = old.takeRestartModel() { lock.withLock { tokens.append(token) } }
        }
        XCTAssertEqual(tokens.count, 1)
        XCTAssertFalse(old.warmUp())
        XCTAssertThrowsError(try old.infer(a, b))
        let next = try make(XCTUnwrap(tokens.first))
        XCTAssertEqual(try outputs(next), expected)
        let invalid = try buffer(16, 16, 0)
        XCTAssertThrowsError(try next.infer(invalid, b))
        XCTAssertNil(next.takeRestartModel())
        XCTAssertEqual(try outputs(make()), expected)
    }
}
