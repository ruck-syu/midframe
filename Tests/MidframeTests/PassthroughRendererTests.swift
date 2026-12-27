import Metal
import XCTest
@testable import Midframe

final class PassthroughRendererTests: XCTestCase {
    func testConcurrentSDRAndHDRBlitsMatchFullRenderer() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Renderer requires Metal") }
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            do {
                try autoreleasepool {
                    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
                    let format: MTLPixelFormat = index.isMultiple(of: 2) ? .bgra8Unorm : .rgba16Float
                    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 3, height: 2,
                                                                       mipmapped: false)
                    desc.storageMode = .shared
                    desc.usage = [.shaderRead, .renderTarget]
                    let source = try XCTUnwrap(device.makeTexture(descriptor: desc))
                    let region = MTLRegionMake2D(0, 0, 3, 2)
                    let rowBytes = format == .bgra8Unorm ? 12 : 24
                    let pixels: [SIMD4<Float16>] = (0..<6).map {
                        SIMD4(Float16($0) / 2, Float16(index) / 4, 0.5, 0.25)
                    }
                    let bytes = format == .bgra8Unorm ? (0..<24).map { UInt8($0 * 10 + index) }
                        : pixels.withUnsafeBytes { Array($0) }
                    bytes.withUnsafeBytes {
                        source.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: rowBytes)
                    }
                    let frame = CapturedFrame(index: 1, texture: source, displayTime: 0, arrivalTime: 0, aux: nil)
                    func render(_ passthrough: Bool) throws -> [UInt8] {
                        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
                        let renderer = try Renderer(device: device, pixelFormat: format, passthroughOnly: passthrough)
                        let cmd = try XCTUnwrap(renderer.makeCommandBuffer())
                        if passthrough {
                            // A misrouted interpolation must fail without leaving an open encoder.
                            let job = Renderer.Job.interpolate(frame, frame, flow: (source, source), t: 0.5)
                            XCTAssertFalse(renderer.encode(job, into: target, cmd: cmd))
                        }
                        XCTAssertTrue(renderer.encode(.single(frame), into: target, cmd: cmd))
                        cmd.commit()
                        cmd.waitUntilCompleted()
                        XCTAssertEqual(cmd.status, .completed)
                        var result = [UInt8](repeating: 0, count: rowBytes * 2)
                        target.getBytes(&result, bytesPerRow: rowBytes, from: region, mipmapLevel: 0)
                        return result
                    }
                    XCTAssertEqual(try render(true), try render(false))
                }
            } catch {
                XCTFail("Offscreen render failed: \(error)")
            }
        }
    }
}
