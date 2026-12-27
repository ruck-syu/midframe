import Metal
import XCTest
@testable import Midframe

final class TexturePoolTests: XCTestCase {
    private func makePool() throws -> TexturePool {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Texture pool requires Metal") }
        return TexturePool(device: device)
    }

    func testLongPauseKeepsOneCurrentCopyAndDropsOtherFreeResources() throws {
        let pool = try makePool()
        let bgra = try XCTUnwrap(pool.make(64, 64, .bgra8Unorm, frameCopy: true))
        func converted() throws -> MTLTexture {
            try XCTUnwrap(pool.make(64, 64, .bgra8Unorm, renderTarget: true, frameCopy: true))
        }
        let first = try converted()
        let second = try converted()
        let live = try converted()
        let mask = try XCTUnwrap(pool.make(8, 8, .r8Unorm))
        let tiles = try XCTUnwrap(pool.makeBuffer(length: 4096))
        pool.recycle(bgra, frameCopy: true)
        pool.recycle(first, frameCopy: true)
        pool.recycle(mask)
        pool.recycle(tiles)
        let trim = try XCTUnwrap(pool.updateCapturePause(true))
        pool.recycle(second, frameCopy: true) // Returned while the pause timer was running.
        trim.perform()
        XCTAssertNil(pool.updateCapturePause(false))

        let reused = try converted()
        XCTAssertTrue(reused === second)
        let next = try converted()
        XCTAssertFalse(next === first || next === live || next === reused)
        XCTAssertFalse(try XCTUnwrap(pool.make(64, 64, .bgra8Unorm, frameCopy: true)) === bgra)
        XCTAssertFalse(try XCTUnwrap(pool.make(8, 8, .r8Unorm)) === mask)
        XCTAssertFalse(try XCTUnwrap(pool.makeBuffer(length: 4096)) === tiles)

        pool.recycle(live, frameCopy: true)
        XCTAssertTrue(try converted() === live)
    }

    func testShortPauseLeavesPoolWarm() throws {
        let pool = try makePool()
        let tiles = try XCTUnwrap(pool.makeBuffer(length: 4096))
        pool.recycle(tiles)
        let trim = try XCTUnwrap(pool.updateCapturePause(true))
        XCTAssertNil(pool.updateCapturePause(false))
        trim.perform()
        XCTAssertTrue(try XCTUnwrap(pool.makeBuffer(length: 4096)) === tiles)
    }

    func testRepeatedHDRTrimsKeepOnlyTheMostRecentPair() throws {
        let pool = try makePool()
        func hdr() throws -> MTLTexture {
            try XCTUnwrap(pool.make(64, 64, .rgba16Float, frameCopy: true))
        }
        let live = try hdr()
        for _ in 0..<3 {
            let copies = try (0..<4).map { _ in try hdr() }
            let trim = try XCTUnwrap(pool.updateCapturePause(true))
            for copy in copies { pool.recycle(copy, frameCopy: true) }
            trim.perform()
            XCTAssertNil(pool.updateCapturePause(false))
            let first = try hdr()
            let second = try hdr()
            let third = try hdr()
            XCTAssertTrue(first === copies[3])
            XCTAssertTrue(second === copies[2])
            XCTAssertFalse(copies.contains { $0 === third })
            XCTAssertFalse(third === live)
            for copy in [first, second, third] { pool.recycle(copy, frameCopy: true) }
        }
    }

    func testTrimRacingResumeCannotDiscardResourcesReturnedAfterResume() throws {
        let pool = try makePool()
        let tiles = try XCTUnwrap(pool.makeBuffer(length: 4096))
        for _ in 0..<100 {
            let trim = try XCTUnwrap(pool.updateCapturePause(true))
            DispatchQueue.global(qos: .utility).async(execute: trim)
            XCTAssertNil(pool.updateCapturePause(false))
            pool.recycle(tiles)
            XCTAssertEqual(trim.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(try XCTUnwrap(pool.makeBuffer(length: 4096)) === tiles)
        }
    }

    func testResumeInvalidatesTrimEvenIfPausedAgain() throws {
        let pool = try makePool()
        let mask = try XCTUnwrap(pool.make(8, 8, .r8Unorm))
        pool.recycle(mask)
        let oldTrim = try XCTUnwrap(pool.updateCapturePause(true))
        XCTAssertNil(pool.updateCapturePause(false))
        let newTrim = try XCTUnwrap(pool.updateCapturePause(true))
        oldTrim.perform()
        XCTAssertTrue(try XCTUnwrap(pool.make(8, 8, .r8Unorm)) === mask)
        pool.recycle(mask)
        newTrim.perform()
        XCTAssertFalse(try XCTUnwrap(pool.make(8, 8, .r8Unorm)) === mask)
    }

    func testPendingTrimDoesNotKeepPoolAlive() throws {
        weak var weakPool: TexturePool?
        let trim: DispatchWorkItem
        do {
            let pool = try makePool()
            weakPool = pool
            trim = try XCTUnwrap(pool.updateCapturePause(true))
        }
        XCTAssertNil(weakPool)
        trim.perform()
    }
}
