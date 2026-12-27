import Metal
import XCTest
@testable import Midframe

final class ChangeDetectorTests: XCTestCase {
    func testNoFlowReusesOnlyTheLastRecycledMask() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Change detection requires Metal") }
        let detector = try ChangeDetector(device: device, pool: nil)
        func compare(_ width: Int, _ height: Int) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                               height: height, mipmapped: false)
            let frame = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let result = detector.compare(frame, frame)
            XCTAssertEqual(result.changedBlocks, 0)
            let mask = try XCTUnwrap(result.mask)
            XCTAssertEqual(mask.width, (width + 7) / 8)
            XCTAssertEqual(mask.height, (height + 7) / 8)
            return mask
        }

        let original = try compare(78, 21)
        detector.recycle(original)
        let sameGrid = try compare(80, 24)
        XCTAssertTrue(sameGrid === original)
        let live = try compare(80, 24)
        XCTAssertFalse(live === sameGrid)
        detector.recycle(sameGrid)
        let taller = try compare(80, 25)
        detector.recycle(taller)
        let wider = try compare(81, 25)
        detector.recycle(wider)
        XCTAssertFalse(try compare(78, 21) === original)
        XCTAssertFalse(try compare(80, 25) === taller)
    }

    func testMasklessComparisonMatchesBlockDetector() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Change detection requires Metal") }
        let detector = try ChangeDetector(device: device, pool: TexturePool(device: device))
        // A partial SIMD group and a clamped last column in the last block.
        let width = 78, height = 21
        func texture(_ format: MTLPixelFormat, _ w: Int) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: height, mipmapped: false)
            desc.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        for (format, pixelBytes) in [(MTLPixelFormat.bgra8Unorm, 4), (.rgba16Float, 8)] {
            let a = try texture(format, width), b = try texture(format, width)
            let rowBytes = (width + 3) * pixelBytes
            let blank = [UInt8](repeating: 0, count: rowBytes * height)
            let region = MTLRegionMake2D(0, 0, width, height)
            a.replace(region: region, mipmapLevel: 0, withBytes: blank, bytesPerRow: rowBytes)
            func check(_ pixels: [UInt8], changed: Bool, line: UInt = #line) throws {
                b.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: rowBytes)
                let result = detector.compare(a, b)
                detector.recycle(try XCTUnwrap(result.mask))
                XCTAssertEqual(result.changedBlocks > 0, changed, line: line)
                XCTAssertEqual(detector.differs(a, b), changed, line: line)
            }
            func singleHit(_ x: Int, _ y: Int) -> [UInt8] {
                var pixels = blank
                let offset = y * rowBytes + x * pixelBytes
                if format == .rgba16Float { pixels[offset + 1] = 0x3c } // half(1.0)
                else { pixels[offset] = 255 }
                return pixels
            }
            try check(blank, changed: false)
            try check(singleHit(1, 1), changed: false)
            for y in stride(from: 0, to: 8, by: 2) {
                for x in stride(from: 0, to: 8, by: 2) {
                    try check(singleHit(x, y), changed: true)
                }
            }
            try check(singleHit(width - 1, height - 1), changed: true)
            try check(blank, changed: false) // reset after a hit
            var ignored = blank
            ignored[pixelBytes - 1] = format == .rgba16Float ? 0x3c : 255 // alpha
            if format == .bgra8Unorm {
                ignored[2] = 2 // exactly at threshold
            } else {
                // Near black the perceptual transform can turn a small raw difference into a hit.
                var dark = blank
                dark[1] = 0x14 // half(1/1024)
                try check(dark, changed: true)
                ignored[1] = 0x01 // half(1/65536)
            }
            try check(ignored, changed: false)
            XCTAssertTrue(detector.differs(a, try texture(format, width - 1)))
        }
        XCTAssertTrue(detector.differs(try texture(.bgra8Unorm, width), try texture(.rgba16Float, width)))
    }
}
