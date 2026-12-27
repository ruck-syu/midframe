import Metal
import XCTest
@testable import Midframe

final class DilationTests: XCTestCase {
    func testBinaryDilationMatchesReferenceOnEachAxis() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Dilation requires Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: FlowEstimator.shaderSource, options: nil)
        let function = try XCTUnwrap(library.makeFunction(name: "fg_dilate"))
        let pipeline = try device.makeComputePipelineState(function: function)
        let group = MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)

        let width = 97, height = 89
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let output = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let region = MTLRegionMake2D(0, 0, width, height)
        var isolated = [UInt8](repeating: 0, count: width * height)
        for index in [0, width - 1, isolated.count / 2, isolated.count - width, isolated.count - 1] {
            isolated[index] = 255
        }
        var seed: UInt32 = 42
        let random: [UInt8] = isolated.indices.map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return seed >> 27 == 0 ? 255 : 0
        }

        for mask in [isolated, random] {
            input.replace(region: region, mipmapLevel: 0, withBytes: mask, bytesPerRow: width)
            for radius in [0, 1, 2, 3, 4, 5, 24, 42, 100] {
                for vertical in [false, true] {
                    let command = try XCTUnwrap(queue.makeCommandBuffer())
                    let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
                    var r = Int32(radius), axis: Int32 = vertical ? 1 : 0
                    encoder.setComputePipelineState(pipeline)
                    encoder.setTexture(input, index: 0)
                    encoder.setTexture(output, index: 1)
                    encoder.setBytes(&r, length: MemoryLayout<Int32>.stride, index: 0)
                    encoder.setBytes(&axis, length: MemoryLayout<Int32>.stride, index: 1)
                    encoder.dispatchThreads(region.size, threadsPerThreadgroup: group)
                    encoder.endEncoding()
                    command.commit()
                    command.waitUntilCompleted()
                    XCTAssertEqual(command.status, .completed)

                    var actual = [UInt8](repeating: 0, count: mask.count)
                    output.getBytes(&actual, bytesPerRow: width, from: region, mipmapLevel: 0)
                    // Expand each set bit independently, clipping at the row or column ends.
                    var expected = [UInt8](repeating: 0, count: mask.count)
                    let length = vertical ? height : width
                    let step = vertical ? width : 1
                    for index in mask.indices where mask[index] != 0 {
                        let position = vertical ? index / width : index % width
                        for offset in max(-radius, -position)...min(radius, length - 1 - position) {
                            expected[index + offset * step] = 255
                        }
                    }
                    if let index = mask.indices.first(where: { actual[$0] != expected[$0] }) {
                        XCTFail("Mismatch at index \(index), radius \(radius), vertical \(vertical)")
                        return
                    }
                }
            }
        }
    }
}
