import CoreML
import CoreVideo
import XCTest
@testable import Midframe

final class NeuralFlowCompatTests: XCTestCase {
    private func makePixelBuffer() throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, 4, 4, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pixelBuffer)
    }

    func testMakeFeatureDictionaryIncludesTimeOnlyWhenProvided() throws {
        let img0 = MLFeatureValue(pixelBuffer: try makePixelBuffer())
        let img1 = MLFeatureValue(pixelBuffer: try makePixelBuffer())
        let t = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float32)
        t[0] = 0.5

        let withTime = NeuralFlow.makeFeatureDictionary(img0: img0, img1: img1, tInput: t)
        XCTAssertEqual(Set(withTime.keys), Set(["img0", "img1", "t"]))
        XCTAssertTrue(withTime["img0"] === img0)
        XCTAssertTrue(withTime["img1"] === img1)
        XCTAssertTrue(withTime["t"]?.multiArrayValue === t)

        let midpointOnly = NeuralFlow.makeFeatureDictionary(img0: img0, img1: img1, tInput: nil)
        XCTAssertEqual(Set(midpointOnly.keys), Set(["img0", "img1"]))
        XCTAssertNil(midpointOnly["t"])
        XCTAssertTrue(midpointOnly["img0"] === img0)
        XCTAssertTrue(midpointOnly["img1"] === img1)
    }

    func testShouldUseFastShrinkThreshold() {
        // <= 2x downscale uses the 2x2 fast bilinear shrink.
        XCTAssertTrue(NeuralFlow.shouldUseFastShrink(srcWidth: 1920, srcHeight: 1080,
                                                     inputWidth: 960, inputHeight: 544))
        XCTAssertTrue(NeuralFlow.shouldUseFastShrink(srcWidth: 1920, srcHeight: 1088,
                                                     inputWidth: 960, inputHeight: 544))

        // > 2x downscale (e.g. Retina 3456x2168 -> 960x544) uses the 4x4 box filter to avoid aliasing.
        XCTAssertFalse(NeuralFlow.shouldUseFastShrink(srcWidth: 3456, srcHeight: 2168,
                                                      inputWidth: 960, inputHeight: 544))
        XCTAssertFalse(NeuralFlow.shouldUseFastShrink(srcWidth: 1921, srcHeight: 1088,
                                                      inputWidth: 960, inputHeight: 544))
        XCTAssertFalse(NeuralFlow.shouldUseFastShrink(srcWidth: 1920, srcHeight: 1089,
                                                      inputWidth: 960, inputHeight: 544))
    }
}
