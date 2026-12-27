import AppKit
import ImageIO
import Metal
import QuartzCore
import ScreenCaptureKit
import UniformTypeIdentifiers

enum Recorder {
    struct Options {
        let target: TargetSpec
        var seconds = 10
        let out: URL
    }

    static let usage = """
    midframe record <target> [--seconds N] --out <dir>
      app <name>, window <id>, display [index]
      --app <name>, --window <id>, --display <index>
      Records native PNGs, training JPEGs, and gap-1 and gap-2 triplet manifests.
    """

    /// Arguments after `record`, with the same target forms as live capture.
    static func parse(_ args: [String]) -> Options? {
        var args = args.makeIterator()
        var target: [String] = []
        var seconds = 10
        var out: URL?
        while let arg = args.next() {
            switch arg {
            case "--seconds":
                guard let value = args.next().flatMap(Int.init) else { return nil }
                seconds = min(max(value, 1), 300)
            case "--out":
                guard let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else { return nil }
                out = URL(fileURLWithPath: path, isDirectory: true)
            case "--app", "--window", "--display":
                guard target.isEmpty, let value = args.next(), !value.isEmpty, !value.hasPrefix("-") else { return nil }
                target = [String(arg.dropFirst(2)), value]
            default:
                guard !arg.isEmpty, !arg.hasPrefix("-") else { return nil }
                target.append(arg)
            }
        }
        guard let out, let kind = target.first else { return nil }
        let spec: TargetSpec
        switch kind {
        case "window":
            guard target.count == 2, let id = CGWindowID(target[1]) else { return nil }
            spec = .window(id)
        case "display":
            guard target.count <= 2, let index = Int(target.dropFirst().first ?? "0"), index >= 0 else { return nil }
            spec = .display(index)
        case "app":
            guard target.count > 1 else { return nil }
            spec = .app(target.dropFirst().joined(separator: " "))
        default:
            spec = .app(target.joined(separator: " "))
        }
        return Options(target: spec, seconds: seconds, out: out)
    }

    struct Triplet: Equatable {
        let a: String
        let b: String
        let c: String
        let t: Double
        let gap: Int

        var frames: [String] { [a, b, c] }
    }

    struct RecordedFrame {
        let path: String
        let displayTime: Double
        let sourceIndex: Int
    }

    static func buildTriplets(frames: [(path: String, displayTime: Double)], gaps: [Int]) -> [Triplet] {
        let indexedFrames = frames.enumerated().map { index, frame in
            RecordedFrame(path: frame.path, displayTime: frame.displayTime, sourceIndex: index)
        }
        return buildTriplets(frames: indexedFrames, gaps: gaps)
    }

    /// Build every complete triplet at each stride in the source frame sequence.
    static func buildTriplets(frames: [RecordedFrame], gaps: [Int]) -> [Triplet] {
        let framesByIndex = Dictionary(uniqueKeysWithValues: frames.map { ($0.sourceIndex, $0) })
        let gaps = gaps.filter { $0 > 0 }
        var triplets: [Triplet] = []
        for a in frames {
            for gap in gaps {
                let (bIndex, bOverflow) = a.sourceIndex.addingReportingOverflow(gap)
                let (cIndex, cOverflow) = bIndex.addingReportingOverflow(gap)
                guard !bOverflow, !cOverflow, let b = framesByIndex[bIndex], let c = framesByIndex[cIndex] else { continue }
                let span = c.displayTime - a.displayTime
                guard a.displayTime < b.displayTime, b.displayTime < c.displayTime, span.isFinite else { continue }
                triplets.append(Triplet(a: a.path, b: b.path, c: c.path,
                                        t: (b.displayTime - a.displayTime) / span, gap: gap))
            }
        }
        return triplets
    }

    static func assignTrainValSplits(_ triplets: [Triplet], valFraction: Double = 0.1)
        -> [(triplet: Triplet, split: String)] {
        guard !triplets.isEmpty, valFraction > 0 else { return triplets.map { ($0, "train") } }
        guard valFraction < 1 else { return triplets.map { ($0, "val") } }

        let valCount = Int((Double(triplets.count) * valFraction).rounded(.up))
        let valStart = triplets.count - valCount
        let val = triplets[valStart...]
        let valFrames = Set(val.flatMap(\.frames))
        let train = triplets[..<valStart].filter { valFrames.isDisjoint(with: $0.frames) }
        if !train.isEmpty { return train.map { ($0, "train") } + val.map { ($0, "val") } }

        // For short recordings, hold out the latest single triplet that leaves some training data.
        for i in triplets.indices.reversed() {
            let frames = Set(triplets[i].frames)
            let train = triplets[..<i].filter { frames.isDisjoint(with: $0.frames) }
            if !train.isEmpty { return train.map { ($0, "train") } + [(triplets[i], "val")] }
        }
        return triplets.map { ($0, "train") }
    }

    static func encodeJSONL(_ triplets: [Triplet], video: String = "recording", content: String = "games",
                            split: String = "val", fps: Double = 0) throws -> Data {
        try encodeJSONL(assignments: triplets.map { ($0, split) }, video: video, content: content, fps: fps)
    }

    private struct ManifestRow: Encodable {
        let video: String
        let content: String
        let split: String
        let fps: Double
        let frames: [String]
        let a: String
        let b: String
        let c: String
        let gap: Int
        let t: Double
    }

    static func encodeJSONL(assignments: [(triplet: Triplet, split: String)], video: String,
                            content: String = "games", fps: Double) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var jsonl = Data()
        for (triplet, split) in assignments {
            let row = ManifestRow(video: video, content: content, split: split, fps: fps,
                                  frames: triplet.frames, a: triplet.a, b: triplet.b, c: triplet.c,
                                  gap: triplet.gap, t: triplet.t)
            jsonl.append(try encoder.encode(row))
            jsonl.append(0x0A)
        }
        return jsonl
    }

    private struct Metadata: Encodable {
        let target: String
        let width: Int
        let height: Int
        let recordedFrames: Int
        let droppedFrames: Int
        let durationSeconds: Double
        let avgSourceFPS: Double
        let startedAt: Date
        let endedAt: Date
        let timestamps: [Double]
    }

    @MainActor
    @discardableResult
    static func run(_ options: Options) async throws -> Bool {
        let target = try await Targeting.resolve(options.target)
        let filter: SCContentFilter
        let crop: CGRect?
        let screen: NSScreen?
        let description: String
        switch target {
        case .window(let window):
            let content = try await Targeting.content(onScreenOnly: false)
            (filter, crop) = Session.windowFilter(window, content: content)
            let bounds = Targeting.cocoaRect(fromCG: window.frame)
            screen = NSScreen.screens.first { $0.frame.intersects(bounds) } ?? NSScreen.main
            let name = window.owningApplication.map(Targeting.appName) ?? "Window"
            let label = window.title.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
            description = "\(name)\(label) (window \(window.windowID))"
        case .display(let display, let displayScreen):
            filter = SCContentFilter(display: display, excludingWindows: [])
            crop = nil
            screen = displayScreen
            description = "\(displayScreen.localizedName) (display \(display.displayID))"
        }
        let scale = CGFloat(filter.pointPixelScale)
        let size = crop?.size ?? filter.contentRect.size
        let width = max(2, Int((size.width * scale).rounded()))
        let height = max(2, Int((size.height * scale).rounded()))
        let pixelSize = CGSize(width: width, height: height)
        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        let store = FrameStore(capacity: 1)
        let capture = try Capture(device: device, filter: filter, pixelSize: pixelSize,
                                  maxFPS: screen?.maximumFramesPerSecond ?? 60, store: store, stats: Stats(),
                                  flow: nil, neural: nil, useNV12: false, useHDR: false)
        capture.crop = crop

        let out = options.out
        let files = FileManager.default
        let framesDir = out.appendingPathComponent("frames", isDirectory: true)
        let trainDir = out.appendingPathComponent("train", isDirectory: true)
        let manifest = out.appendingPathComponent("manifest.jsonl")
        let trainManifest = out.appendingPathComponent("train_manifest.jsonl")
        let metadata = out.appendingPathComponent("recording.json")
        guard ![framesDir, trainDir, manifest, trainManifest, metadata].contains(where: { files.fileExists(atPath: $0.path) }) else {
            throw FGError("recording output already exists in \(out.path)")
        }
        try files.createDirectory(at: out, withIntermediateDirectories: true)
        try files.createDirectory(at: framesDir, withIntermediateDirectories: false)
        try files.createDirectory(at: trainDir, withIntermediateDirectories: false)

        let completion = AsyncStream<Void>.makeStream()
        let writer = FrameWriter(framesDir: framesDir, trainDir: trainDir, completion: completion.continuation)
        capture.onNewFrame = {
            if let frame = store.latest() { writer.enqueue(frame) }
        }
        capture.onError = writer.fail
        let startedAt = Date()
        let startTime = CACurrentMediaTime()
        do { try await capture.start() } catch { writer.fail(error) }
        let seconds = min(max(options.seconds, 1), 300)
        let deadline = Task {
            do {
                try await Task.sleep(for: .seconds(seconds))
                completion.continuation.finish()
            } catch {}  // An early stream stop cancels the timeout.
        }
        var iterator = completion.stream.makeAsyncIterator()
        _ = await iterator.next()
        deadline.cancel()
        writer.stopAccepting()
        let endedAt = Date()
        let duration = max(CACurrentMediaTime() - startTime, 1e-6)
        await capture.stop()
        let result = await writer.drain()

        let fps = Double(result.frames.count + result.droppedFrames) / duration
        let video = out.standardizedFileURL.lastPathComponent
        let nativeFrames = result.frames.map {
            RecordedFrame(path: "frames/\($0.stem).png", displayTime: $0.displayTime, sourceIndex: $0.sourceIndex)
        }
        let trainingFrames = result.frames.map {
            RecordedFrame(path: "train/\($0.stem).jpg", displayTime: $0.displayTime, sourceIndex: $0.sourceIndex)
        }
        try encodeJSONL(buildTriplets(frames: nativeFrames, gaps: [1, 2]), video: video, fps: fps)
            .write(to: manifest, options: .atomic)
        let trainingTriplets = buildTriplets(frames: trainingFrames, gaps: [1, 2])
        try encodeJSONL(assignments: assignTrainValSplits(trainingTriplets), video: video, fps: fps)
            .write(to: trainManifest, options: .atomic)
        let summary = Metadata(target: description, width: width, height: height, recordedFrames: result.frames.count,
                               droppedFrames: result.droppedFrames, durationSeconds: duration, avgSourceFPS: fps,
                               startedAt: startedAt, endedAt: endedAt, timestamps: result.frames.map(\.displayTime))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(summary).write(to: metadata, options: .atomic)
        if let error = result.error { throw error }
        try Task.checkCancellation()
        guard !result.frames.isEmpty else { throw FGError("no frames captured from \(description)") }
        print("recorded \(result.frames.count) frames (\(width)×\(height), \(result.droppedFrames) dropped) in \(out.path)")
        return true
    }

    final class FrameWriter {
        struct SavedFrame {
            let stem: String
            let displayTime: Double
            let sourceIndex: Int
        }

        private let framesDir: URL
        private let trainDir: URL
        private let completion: AsyncStream<Void>.Continuation
        private let readbackQueue = DispatchQueue(label: "midframe.record.readback", qos: .userInitiated)
        private let diskQueue = DispatchQueue(label: "midframe.record.write", qos: .utility)
        private let pending = DispatchGroup()
        private let lock = NSLock()
        private var accepting = true
        private var readbacks = 0
        private var inFlight = 0
        private var droppedFrames = 0
        private var error: Error?
        private var frames: [SavedFrame] = []  // diskQueue only

        init(framesDir: URL, trainDir: URL, completion: AsyncStream<Void>.Continuation) {
            self.framesDir = framesDir
            self.trainDir = trainDir
            self.completion = completion
        }

        func enqueue(_ frame: CapturedFrame) {
            // Capture assigns an index to every distinct frame before the writer can drop it.
            let sourceIndex = Int(frame.index)
            let admitted = lock.withLock {
                guard accepting else { return false }
                // Keep the slow disk stage from retaining ScreenCaptureKit's pool of IOSurfaces.
                guard inFlight < 8, readbacks < 2 else { droppedFrames += 1; return false }
                inFlight += 1
                readbacks += 1
                pending.enter()
                return true
            }
            guard admitted else { return }
            readbackQueue.async { [self] in
                let texture = frame.texture
                let width = texture.width, height = texture.height
                let timestamp = frame.displayTime
                var pixels = Data(count: width * height * 4)
                pixels.withUnsafeMutableBytes { buffer in
                    texture.getBytes(buffer.baseAddress!, bytesPerRow: width * 4,
                                     from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                }
                let bgra = pixels
                diskQueue.async { [self] in
                    defer {
                        lock.withLock { inFlight -= 1 }
                        pending.leave()
                    }
                    do {
                        try autoreleasepool {
                            try write(bgra, width: width, height: height, timestamp: timestamp, sourceIndex: sourceIndex)
                        }
                    } catch {
                        lock.withLock { droppedFrames += 1 }
                        fail(error)
                    }
                }
                lock.withLock { readbacks -= 1 }
            }
        }

        func fail(_ error: Error) {
            lock.withLock {
                if self.error == nil { self.error = error }
                accepting = false
            }
            completion.finish()
        }

        func stopAccepting() {
            lock.withLock { accepting = false }
        }

        func drain() async -> (frames: [SavedFrame], droppedFrames: Int, error: Error?) {
            await withCheckedContinuation { continuation in
                pending.notify(queue: diskQueue) { [self] in
                    let result = lock.withLock { (frames, droppedFrames, error) }
                    continuation.resume(returning: result)
                }
            }
        }

        private func write(_ pixels: Data, width: Int, height: Int, timestamp: Double, sourceIndex: Int) throws {
            let stem = String(format: "%06d", frames.count + 1)
            let nativeURL = framesDir.appendingPathComponent(stem + ".png")
            let trainURL = trainDir.appendingPathComponent(stem + ".jpg")
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let bitmap = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: bitmap, provider: provider,
                                      decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
                throw FGError("cannot create image for \(nativeURL.path)")
            }

            let trainingImage: CGImage
            if width > 960 {
                let scaledHeight = max(2, 2 * Int((480 * Double(height) / Double(width)).rounded()))
                guard let context = CGContext(data: nil, width: 960, height: scaledHeight, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: space, bitmapInfo: bitmap.rawValue) else {
                    throw FGError("cannot resize image for \(trainURL.path)")
                }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: 960, height: scaledHeight))
                guard let resized = context.makeImage() else { throw FGError("cannot create image for \(trainURL.path)") }
                trainingImage = resized
            } else {
                trainingImage = image
            }

            // Use the previous row as the lossless predictor so ImageIO needn't try
            // multiple PNG filters on every scanline while capture is running.
            let png = [kCGImagePropertyPNGCompressionFilter: IMAGEIO_PNG_FILTER_UP]
            try save(image, as: .png, to: nativeURL, properties: [kCGImagePropertyPNGDictionary: png] as CFDictionary)
            do {
                try save(trainingImage, as: .jpeg, to: trainURL,
                         properties: [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
            } catch {
                try? FileManager.default.removeItem(at: nativeURL)
                throw error
            }
            frames.append(SavedFrame(stem: stem, displayTime: timestamp, sourceIndex: sourceIndex))
        }

        private func save(_ image: CGImage, as type: UTType, to url: URL, properties: CFDictionary? = nil) throws {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
                throw FGError("cannot create \(url.path)")
            }
            CGImageDestinationAddImage(destination, image, properties)
            guard CGImageDestinationFinalize(destination) else { throw FGError("cannot encode \(url.path)") }
            try (data as Data).write(to: url, options: .atomic)
        }
    }
}
