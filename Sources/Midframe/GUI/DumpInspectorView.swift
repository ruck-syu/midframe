import AppKit
import Darwin
import ImageIO
import SwiftUI

struct FrameDumpEntry: Identifiable, Equatable, Sendable {
    let id: URL
    let folderName: String
    let createdAt: Date
    let content: String?
    let engine: String?
    let t: Double?
    let statsLine: String?
    let globalMotionCount: Int
    let generatedURL: URL?
    let aURL: URL?
    let bURL: URL?
    let branchURL: URL?
    let flowURL: URL?
    let kindURL: URL?

    static func loadDumps(in directory: URL) -> [FrameDumpEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)
        )) ?? []

        return folders.compactMap { folder -> FrameDumpEntry? in
            guard let values = try? folder.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }

            func imageURL(_ name: String) -> URL? {
                // Avoid a directory probe when building the URL. Check the file type
                // once without following symlinks, including for optional images.
                let url = folder.appendingPathComponent(name, isDirectory: false)
                return url.withUnsafeFileSystemRepresentation { path in
                    var info = stat()
                    guard let path, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
                    return url
                }
            }

            guard let generated = imageURL("generated.png") else { return nil }

            let metadataURL = folder.appendingPathComponent("meta.json", isDirectory: false)
            let metadata = (try? Data(contentsOf: metadataURL))
                .flatMap { try? JSONDecoder().decode(Metadata.self, from: $0) }
            return FrameDumpEntry(
                id: folder.resolvingSymlinksInPath(), folderName: folder.lastPathComponent,
                createdAt: values.creationDate ?? .distantPast,
                content: metadata?.content, engine: metadata?.engine, t: metadata?.t,
                statsLine: metadata?.stats, globalMotionCount: metadata?.globalMotionCount ?? 0,
                generatedURL: generated, aURL: imageURL("A.png"), bURL: imageURL("B.png"),
                branchURL: imageURL("branch.png"), flowURL: imageURL("flow.png"), kindURL: imageURL("kind.png")
            )
        }.sorted { lhs, rhs in
            let lhsIsPair = lhs.folderName.hasPrefix("pair_")
            let rhsIsPair = rhs.folderName.hasPrefix("pair_")
            if lhsIsPair != rhsIsPair { return lhsIsPair }
            if lhsIsPair { return lhs.folderName > rhs.folderName }
            return (lhs.createdAt, lhs.folderName) > (rhs.createdAt, rhs.folderName)
        }
    }

    private struct Metadata: Decodable {
        let content: String?
        let engine: String?
        let t: Double?
        let stats: String?
        let globalMotionCount: Int

        private enum CodingKeys: String, CodingKey { case content, engine, t, stats, globalMotion }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            content = try? values.decode(String.self, forKey: .content)
            engine = try? values.decode(String.self, forKey: .engine)
            t = try? values.decode(Double.self, forKey: .t)
            stats = try? values.decode(String.self, forKey: .stats)
            globalMotionCount = (try? values.decode([[Double]].self, forKey: .globalMotion))?.count ?? 0
        }
    }
}

struct DumpInspectorView: View {
    struct SelectionRequest: Equatable {
        let url: URL?
        // Reopening with the same URL still refreshes the list and selects that dump.
        private let id = UUID()
    }

    private enum Mode: String, CaseIterable {
        case generated = "Generated"
        case splitA = "Split A / Gen"
        case splitB = "Split B / Gen"
        case frameA = "Frame A"
        case frameB = "Frame B"
        case branch = "Branch Map"
        case flow = "Motion Tint"
        case kind = "Classic Kind"

        var referenceLabel: String? {
            switch self {
            case .splitA: "Frame A"
            case .splitB: "Frame B"
            default: nil
            }
        }

        func imageURLs(for dump: FrameDumpEntry) -> [URL] {
            let requested: [URL?] = switch self {
            case .generated: [dump.generatedURL]
            case .splitA: [dump.generatedURL, dump.aURL]
            case .splitB: [dump.generatedURL, dump.bURL]
            case .frameA: [dump.aURL]
            case .frameB: [dump.bURL]
            case .branch: [dump.branchURL]
            case .flow: [dump.flowURL]
            case .kind: [dump.kindURL]
            }
            let available = requested.compactMap { $0 }
            return available.count == requested.count ? available : []
        }
    }

    fileprivate enum Zoom: String, CaseIterable {
        case fit = "Fit"
        case actual = "100%"
        case double = "200%"
    }

    private struct PreviewRequest: Equatable {
        let dumpID: URL
        let urls: [URL]
        let fullResolution: Bool
    }

    @ObservedObject var model: AppModel
    let directory: URL
    let selectionRequest: SelectionRequest
    let onDelete: (URL) -> Void

    @State private var dumps: [FrameDumpEntry] = []
    @State private var selection: URL?
    @State private var mode: Mode = .generated
    @State private var zoom: Zoom = .fit
    @State private var split: CGFloat = 0.5
    @State private var refreshGeneration: UInt64 = 0
    @State private var cachedDumpID: URL?
    @State private var imageCache: [URL: NSImage] = [:]
    @State private var fullResLoaded: Set<URL> = []
    @State private var imageLoadTask: Task<Void, Never>?
    @State private var failedPreview: PreviewRequest?
    @State private var confirmsDeletion = false
    @State private var deletionError: String?

    private var selectedDump: FrameDumpEntry? { dumps.first { $0.id == selection } }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 200, idealWidth: 236, maxWidth: 300)
            detail.frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: selectionRequest, initial: true) { _, request in refresh(selecting: request.url) }
        .onChange(of: model.lastDumpURL) { _, url in
            if let url { refresh(selecting: url) }
        }
        .onChange(of: selection) {
            if let dump = selectedDump, mode.imageURLs(for: dump).isEmpty {
                mode = .generated
            }
        }
        .onChange(of: selectedDump.map(previewRequest(for:)), initial: true) { _, request in
            loadPreview(request)
        }
        .onDisappear {
            refreshGeneration += 1
            imageLoadTask?.cancel()
            imageLoadTask = nil
            cachedDumpID = nil
            imageCache.removeAll()
            fullResLoaded.removeAll()
            failedPreview = nil
        }
        .confirmationDialog("Delete Frame Dump?", isPresented: $confirmsDeletion, presenting: selectedDump) { dump in
            Button("Move to Trash", role: .destructive) { delete(dump) }
        } message: { dump in
            Text("Move \(dump.folderName) to the Trash?")
        }
        .alert("Couldn’t Delete Frame Dump", isPresented: Binding(
            get: { deletionError != nil },
            set: { if !$0 { deletionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deletionError ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Frame Dumps").font(.headline)
                Spacer()
                Button {
                    refresh(selecting: selection)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .inspectorButtonStyle()
                .help("Refresh frame dumps")
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            if dumps.isEmpty {
                Text("No dumps yet")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                Spacer()
            } else {
                List(selection: $selection) {
                    ForEach(dumps) { dump in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(dump.folderName)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                            metadataBadges(dump)
                        }
                        .padding(.vertical, 4)
                        .help(dump.folderName)
                        .tag(dump.id)
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .background(.bar)
    }

    @ViewBuilder
    private var detail: some View {
        if let dump = selectedDump {
            let request = previewRequest(for: dump)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Picker("View", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { candidate in
                            Text(candidate.rawValue)
                                .tag(candidate)
                                .disabled(candidate.imageURLs(for: dump).isEmpty)
                        }
                    }
                    .fixedSize()

                    Spacer()

                    Picker("Zoom", selection: $zoom) {
                        ForEach(Zoom.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 160)
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(.bar)

                DumpPreview(images: previewImages(for: request),
                            unavailable: request.urls.isEmpty || failedPreview == request,
                            referenceLabel: mode.referenceLabel,
                            zoom: zoom, split: $split)
                    .id(request.urls)

                metadataStrip(dump)
            }
        } else if dumps.isEmpty {
            ContentUnavailableView {
                Label("Capture a Frame Dump", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Frame dumps captured while frame generation is running appear here.")
            }
        } else {
            ContentUnavailableView("Select a Frame Dump", systemImage: "photo.on.rectangle.angled")
        }
    }

    private func metadataStrip(_ dump: FrameDumpEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                metadataBadges(dump)
                Spacer(minLength: 0)
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([dump.id]) }
                    .inspectorButtonStyle()
                    .fixedSize()
                Button("Delete", role: .destructive) { confirmsDeletion = true }
                    .inspectorButtonStyle()
            }
            if let stats = dump.statsLine, !stats.isEmpty {
                Text(stats)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .help(stats)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func metadataBadges(_ dump: FrameDumpEntry) -> some View {
        HStack(spacing: 4) {
            if let engine = dump.engine { badge(engine) }
            if let content = dump.content { badge(content) }
            if let t = dump.t { badge("t \(t.formatted(.number.precision(.fractionLength(0...3))))") }
        }
        .lineLimit(1)
    }

    private func badge(_ title: String) -> some View {
        Text(title)
            .font(.caption2.monospaced())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.primary.opacity(0.07), in: Capsule())
    }

    private func previewRequest(for dump: FrameDumpEntry) -> PreviewRequest {
        PreviewRequest(dumpID: dump.id, urls: mode.imageURLs(for: dump), fullResolution: zoom != .fit)
    }

    private func previewImages(for request: PreviewRequest) -> [NSImage] {
        guard cachedDumpID == request.dumpID else { return [] }
        let images = request.urls.compactMap { url -> NSImage? in
            guard !request.fullResolution || fullResLoaded.contains(url) else { return nil }
            return imageCache[url]
        }
        return images.count == request.urls.count ? images : []
    }

    private func loadPreview(_ request: PreviewRequest?) {
        imageLoadTask?.cancel()
        imageLoadTask = nil
        failedPreview = nil
        if cachedDumpID != request?.dumpID {
            cachedDumpID = request?.dumpID
            imageCache.removeAll()
            fullResLoaded.removeAll()
        }

        guard let request else { return }
        let missing = request.urls.filter { url in
            imageCache[url] == nil || (request.fullResolution && !fullResLoaded.contains(url))
        }
        guard !missing.isEmpty else { return }

        let fullResolution = request.fullResolution
        imageLoadTask = Task { @MainActor in
            // Let rapid row and zoom changes supersede the request before ImageIO starts.
            try? await Task.sleep(nanoseconds: 75_000_000)
            guard !Task.isCancelled else { return }
            let decode = Task.detached(priority: .userInitiated) {
                Self.decodeImages(missing, fullResolution: fullResolution)
            }
            let images = await withTaskCancellationHandler(operation: { await decode.value },
                                                           onCancel: { decode.cancel() })
            guard !Task.isCancelled else { return }
            for (url, image) in images {
                let size = CGSize(width: image.width, height: image.height)
                imageCache[url] = NSImage(cgImage: image, size: size)
                if fullResolution { fullResLoaded.insert(url) }
            }
            if images.count != missing.count { failedPreview = request }
            imageLoadTask = nil
        }
    }

    nonisolated private static func decodeImages(_ urls: [URL], fullResolution: Bool) -> [URL: CGImage] {
        let fullSizeOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        let thumbnailOptions = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary

        var images: [URL: CGImage] = [:]
        for url in urls {
            guard !Task.isCancelled else { break }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { continue }
            images[url] = fullResolution
                ? CGImageSourceCreateImageAtIndex(source, 0, fullSizeOptions)
                : CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
        }
        return images
    }

    @MainActor
    private func refresh(selecting url: URL?) {
        refreshGeneration += 1
        let generation = refreshGeneration
        let scan = Task.detached(priority: .userInitiated) { [directory] in
            (FrameDumpEntry.loadDumps(in: directory), url?.resolvingSymlinksInPath().path)
        }
        Task { @MainActor in
            let (entries, selectedPath) = await scan.value
            guard generation == refreshGeneration else { return }
            dumps = entries
            selection = entries.first { $0.id.path == selectedPath }?.id ?? entries.first?.id
            if let failedPreview, selectedDump.map(previewRequest(for:)) == failedPreview {
                loadPreview(failedPreview)
            }
        }
    }

    private func delete(_ dump: FrameDumpEntry) {
        let url = dump.id
        let neighbor = dumps.firstIndex { $0.id == url }.flatMap { index in
            let next = index + 1
            if dumps.indices.contains(next) { return dumps[next].id }
            return index > 0 ? dumps[index - 1].id : nil
        }
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }.value
                onDelete(url)
                refresh(selecting: neighbor)
            } catch {
                deletionError = error.localizedDescription
                refresh(selecting: selection)
            }
        }
    }
}

private struct DumpPreview: View {
    let images: [NSImage]
    let unavailable: Bool
    let referenceLabel: String?
    let zoom: DumpInspectorView.Zoom
    @Binding var split: CGFloat

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { proxy in
            if let primary = images.first {
                let reference = images.dropFirst().first
                let size = imageSize(primary, in: proxy.size)
                if zoom == .fit {
                    canvas(primary, reference: reference, size: size)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        canvas(primary, reference: reference, size: size)
                            .padding(16)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                    }
                }
            } else if unavailable {
                ContentUnavailableView("Preview Unavailable", systemImage: "photo")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.black.opacity(0.88))
        .environment(\.colorScheme, .dark)
        .overlay(alignment: .top) {
            if let referenceLabel, images.count == 2 {
                HStack {
                    pill(referenceLabel)
                    Spacer()
                    pill("Generated")
                }
                .padding(12)
                .allowsHitTesting(false)
            }
        }
    }

    private func imageSize(_ image: NSImage, in viewport: CGSize) -> CGSize {
        let width = image.size.width
        let height = image.size.height
        let scale: CGFloat
        switch zoom {
        case .fit:
            scale = max(0, min((viewport.width - 32) / width, (viewport.height - 32) / height))
        case .actual:
            scale = 1 / displayScale
        case .double:
            scale = 2 / displayScale
        }
        return CGSize(width: width * scale, height: height * scale)
    }

    private func canvas(_ primary: NSImage, reference: NSImage?, size: CGSize) -> some View {
        ZStack {
            image(primary, size: size)
            if let reference {
                image(reference, size: size)
                    .mask(alignment: .leading) { Rectangle().frame(width: size.width * split) }
                wipeHandle(in: size)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func image(_ picture: NSImage, size: CGSize) -> some View {
        Image(nsImage: picture)
            .resizable()
            .interpolation(zoom == .fit ? .high : .none)
            .frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
    }

    private func wipeHandle(in size: CGSize) -> some View {
        let x = size.width * split
        let inset = min(size.width / 2, 14)
        return ZStack {
            Rectangle()
                .fill(.white)
                .frame(width: 2, height: size.height)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .position(x: x, y: size.height / 2)
            Image(systemName: "arrow.left.and.right")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.75), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.65)) }
                .position(x: min(max(x, inset), size.width - inset), y: size.height / 2)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            guard size.width > 0 else { return }
            split = min(1, max(0, value.location.x / size.width))
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Split wipe")
        .accessibilityValue(Double(split).formatted(.percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: split = min(1, split + 0.05)
            case .decrement: split = max(0, split - 0.05)
            @unknown default: break
            }
        }
    }

    private func pill(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.75), in: Capsule())
    }
}

private extension View {
    @ViewBuilder
    func inspectorButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }
}
