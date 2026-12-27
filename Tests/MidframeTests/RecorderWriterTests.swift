import ImageIO
import Metal
import XCTest
@testable import Midframe

final class RecorderWriterTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var frames: URL { directory.appendingPathComponent("frames") }
    private var train: URL { directory.appendingPathComponent("train") }

    override func setUpWithError() throws {
        for url in [frames, train] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func frame(index: Int, time: Double, width: Int, height: Int) throws -> (CapturedFrame, [UInt32]) {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal required") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                 height: height, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pixels = (0..<(width * height)).map { UInt32(truncatingIfNeeded: ($0 + index) * 71971) | 0xff000000 }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: width * 4)
        }
        return (CapturedFrame(index: UInt64(index), texture: texture, displayTime: time, arrivalTime: 0, aux: nil), pixels)
    }

    private func decode(_ url: URL) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testNativePixelsAndTrainingDimensionsFollowSourceOrderAcrossGaps() async throws {
        let writer = Recorder.FrameWriter(framesDir: frames, trainDir: train, completion: AsyncStream<Void>.makeStream().continuation)
        let a = try frame(index: 8, time: 13.125, width: 1001, height: 53)
        let b = try frame(index: 11, time: 13.19, width: 71, height: 33)
        writer.enqueue(a.0)
        writer.enqueue(b.0)
        writer.stopAccepting()
        writer.enqueue(a.0)
        let result = await writer.drain()
        XCTAssertNil(result.error)
        XCTAssertEqual(result.droppedFrames, 0)
        XCTAssertEqual(result.frames.map(\.stem), ["000001", "000002"])
        XCTAssertEqual(result.frames.map(\.sourceIndex), [8, 11])
        XCTAssertEqual(result.frames.map(\.displayTime), [13.125, 13.19])

        for (saved, input) in zip(result.frames, [a, b]) {
            let image = try decode(frames.appendingPathComponent(saved.stem + ".png"))
            let width = input.0.texture.width, height = input.0.texture.height
            XCTAssertEqual(image.width, width)
            XCTAssertEqual(image.height, height)
            let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: bitmap))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let decoded = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt32.self)
            XCTAssertTrue(UnsafeBufferPointer(start: decoded, count: input.1.count).elementsEqual(input.1))
            let jpeg = try decode(train.appendingPathComponent(saved.stem + ".jpg"))
            XCTAssertEqual(jpeg.width, min(width, 960))
            XCTAssertEqual(jpeg.height, width > 960 ? 50 : height)
        }
    }

    func testTrainingWriteFailureRemovesNativeFileAndStopsAdmission() async throws {
        try FileManager.default.removeItem(at: train)
        let writer = Recorder.FrameWriter(framesDir: frames, trainDir: train, completion: AsyncStream<Void>.makeStream().continuation)
        let input = try frame(index: 9, time: 1.25, width: 24, height: 16).0
        writer.enqueue(input)
        let failed = await writer.drain()
        XCTAssertNotNil(failed.error)
        XCTAssertEqual(failed.droppedFrames, 1)
        XCTAssertTrue(failed.frames.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: frames.path).isEmpty)

        try FileManager.default.createDirectory(at: train, withIntermediateDirectories: false)
        writer.enqueue(input)
        let stopped = await writer.drain()
        XCTAssertTrue(stopped.frames.isEmpty)
        XCTAssertEqual(stopped.droppedFrames, 1)
    }
}
