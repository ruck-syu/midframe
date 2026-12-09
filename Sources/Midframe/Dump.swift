import Foundation
import Metal
import os

enum FrameDump {
    private static let bgraRenderers = OSAllocatedUnfairLock(uncheckedState: [ObjectIdentifier: Renderer]())

    struct Metadata: Codable {
        let width: Int
        let height: Int
        let t: Float
        let content: String
        let engine: String
        let globalMotion: [[Float]]
        let isCut: Bool
        let stats: String
        let timestamp: String
    }

    /// Synchronous entry point for the self-test's offscreen renderer.
    static func write(device: MTLDevice, renderer: Renderer, a: CapturedFrame, b: CapturedFrame,
                      flow: (a: MTLTexture, b: MTLTexture), t: Float, content: ContentType,
                      engine: Engine, statsLine: String, to directory: URL) throws -> URL {
        try write(device: device, a: a, b: b, flow: flow, t: t, content: content, engine: engine,
                  neuralForAnime: renderer.neuralForAnime, statsLine: statsLine, to: directory)
    }

    static func write(device: MTLDevice, a: CapturedFrame, b: CapturedFrame,
                      flow: (a: MTLTexture, b: MTLTexture), t: Float, content: ContentType,
                      engine: Engine, neuralForAnime: Bool, statsLine: String, to directory: URL) throws -> URL {
        let sourceA = a.aux?.copy ?? a.texture
        let sourceB = b.aux?.copy ?? b.texture
        let (width, height) = (sourceA.width, sourceA.height)
        guard sourceB.width == width, sourceB.height == height else { throw FGError("frame pair sizes differ") }

        let now = Date()
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let meta = Metadata(width: width, height: height, t: t, content: content.rawValue,
                            engine: engine.rawValue, globalMotion: b.aux?.globalMotion.map { [$0.x, $0.y] } ?? [],
                            isCut: b.aux?.isCut ?? false, stats: statsLine, timestamp: timestamp.string(from: now))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let metadata = try encoder.encode(meta)
        let pair = try makePairDirectory(in: directory, at: now)

        func saveImages(using offscreen: Renderer) throws {
            func save(_ job: Renderer.Job, mode: Int32 = 0, as name: String) throws {
                let pixels = try Eval.render(device, offscreen, job, width, height, debugMode: mode)
                try Eval.writePNG(pixels, width: width, height: height, to: pair.appendingPathComponent(name))
            }

            // .single samples the tiled copy when present. Rendering into BGRA8 also converts
            // float inputs to the PNG's 8-bit range, without CPU access to the source.
            try save(.single(a), as: "A.png")
            try save(.single(b), as: "B.png")
            let job = Renderer.Job.interpolate(a, b, flow: flow, t: t)
            try save(job, as: "generated.png")
            try save(job, mode: 1, as: "flow.png")
            try save(job, mode: 2, as: "branch.png")
            try save(job, mode: 3, as: "kind.png")
        }

        do {
            // Keep the cached renderer's settings stable while it renders the pair.
            try bgraRenderers.withLockUnchecked { cache in
                let key = ObjectIdentifier(device)
                let offscreen = try cache[key] ?? Renderer(device: device, pixelFormat: .bgra8Unorm)
                cache[key] = offscreen
                offscreen.content = content
                offscreen.engine = engine
                offscreen.neuralForAnime = neuralForAnime
                try saveImages(using: offscreen)
            }
            try metadata.write(to: pair.appendingPathComponent("meta.json"), options: .atomic)
            return pair
        } catch {
            try? FileManager.default.removeItem(at: pair)
            throw error
        }
    }

    private static func makePairDirectory(in directory: URL, at date: Date) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd_HHmmss_SSS"

        var candidate = date
        while true {
            let name = "pair_\(formatter.string(from: candidate))"
            let pair = directory.appendingPathComponent(name, isDirectory: true)
            do {
                try fm.createDirectory(at: pair, withIntermediateDirectories: false)
                return pair
            } catch let error as NSError where error.domain == NSCocoaErrorDomain
                && error.code == CocoaError.fileWriteFileExists.rawValue {
                // Another dump may have claimed this millisecond.
                candidate.addTimeInterval(0.001)
            }
        }
    }
}
