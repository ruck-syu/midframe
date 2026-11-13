import AppKit
import Metal
import QuartzCore
import ScreenCaptureKit

/// Ties together capture → frame store → renderer → overlay, paced by the display link.
@MainActor
final class Session: NSObject {
    private let target: ResolvedTarget
    private let options: Options
    private let device: MTLDevice
    private let store = FrameStore()
    private let stats = Stats()
    private let renderer: Renderer
    private var capture: Capture?
    private let window: OverlayWindow
    private let content: OverlayContentView
    private let maxFPS: Int

    private var pointPixelScale: CGFloat = 2
    private var displayLink: CADisplayLink?
    private var trackTimer: Timer?
    private var hudTimer: Timer?
    private var hudVisible: Bool
    private var debugFlow: Bool
    private var pacer: Pacer
    private var lastShownIndex: UInt64 = 0
    private var lastJob = ""
    private var ended = false
    private var spaceObserver: NSObjectProtocol?
    private var engine: Engine
    private var engineNote = ""

    /// Called once when the session ends on its own (target closed, capture failed). nil = normal.
    var onEnded: ((String?) -> Void)?
    /// Called twice a second with fresh stats.
    var onStats: ((Stats.Snapshot) -> Void)?

    init(target: ResolvedTarget, options: Options) throws {
        self.target = target
        self.options = options
        hudVisible = options.showHUD
        debugFlow = options.debugFlow
        pacer = Pacer(multiplier: options.multiplier, steady: options.content.steadyPacing)
        engine = options.multiplier == 1 ? .classic : options.engine

        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        self.device = device
        renderer = try Renderer(device: device, pixelFormat: .bgra8Unorm)
        renderer.content = options.content

        let frame: NSRect
        let level: NSWindow.Level
        switch target {
        case .window(let w):
            frame = Targeting.cocoaRect(fromCG: w.frame)
            level = .floating
            let screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
            maxFPS = screen?.maximumFramesPerSecond ?? 60
        case .display(_, let screen):
            frame = screen.frame
            level = .screenSaver
            maxFPS = screen.maximumFramesPerSecond
        }

        let allSpaces: Bool
        if case .display = target { allSpaces = true } else { allSpaces = false }
        window = OverlayWindow(frame: frame, level: level, allSpaces: allSpaces)
        content = OverlayContentView(frame: NSRect(origin: .zero, size: frame.size))
        content.hud.isHidden = !options.showHUD
        window.contentView = content
        content.metalView.metalLayer.device = device

        super.init()
    }

    func start() async throws {
        // Display mode: the overlay must exist on screen before it can be excluded from the capture.
        // Window mode: only show it once the target is on the current desktop (it may be on another
        // Space, e.g. a fullscreen game); window tracking brings it in when it appears.
        switch target {
        case .display:
            window.orderFrontRegardless()
        case .window(let w):
            if Targeting.liveBounds(of: w.windowID)?.onScreen == true { window.orderFrontRegardless() }
        }

        let filter: SCContentFilter
        let frame: NSRect
        switch target {
        case .window(let w):
            // Captures the window's own contents regardless of what covers it, so the overlay on
            // top of it never feeds back into the capture.
            filter = SCContentFilter(desktopIndependentWindow: w)
            frame = Targeting.cocoaRect(fromCG: w.frame)
        case .display(let d, let screen):
            // Exclude only the overlay window (not our whole app), so Midframe's own settings
            // window still shows up through the overlay.
            let content = try await Targeting.content(onScreenOnly: false)
            let overlay = content.windows.filter { $0.windowID == CGWindowID(window.windowNumber) }
            filter = SCContentFilter(display: d, excludingWindows: overlay)
            frame = screen.frame
        }
        // Half resolution: capture at e.g. 1x instead of 2x Retina (¼ of the pixels to process);
        // the overlay's layer is scaled up to the window by the compositor.
        pointPixelScale = CGFloat(filter.pointPixelScale) * CGFloat(options.renderScale)

        let pixelSize = CGSize(width: frame.width * pointPixelScale, height: frame.height * pointPixelScale)
        let flow = options.multiplier == 1 ? nil : try FlowEstimator(device: device)
        var neural: NeuralFlow?
        if engine == .neural {
            do {
                let n = try NeuralFlow(device: device, content: options.content)
                renderer.neuralForAnime = n.specialization == "anime"
                if let sp = n.specialization { engineNote = " (\(sp) model)" }
                neural = n
            } catch {
                fputs("warning: neural engine unavailable (\(error)); using classic\n", stderr)
                engine = .classic
                engineNote = " (model unavailable)"
            }
        }
        renderer.engine = engine
        // Capture at the full refresh rate: rate-limiting delays frames by up to one capture interval,
        // which adds timing jitter and drops frames from sources near the cap.
        let capture = try Capture(device: device, filter: filter, pixelSize: pixelSize, maxFPS: maxFPS,
                                  store: store, stats: stats, flow: flow, neural: neural)
        capture.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if case .window = self.target {
                    // The usual cause: the target window closed or its app quit.
                    await self.end("\(self.targetDescription)'s window is gone")
                } else {
                    await self.end("Capture stopped: \(error.localizedDescription)")
                }
            }
        }
        do {
            try await capture.start()
        } catch {
            window.orderOut(nil)
            throw error
        }
        self.capture = capture

        let link = content.metalView.displayLink(target: self, selector: #selector(tick(_:)))
        let maxHz = Float(window.screen?.maximumFramesPerSecond ?? 60)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxHz), maximum: maxHz, preferred: maxHz)
        link.add(to: .main, forMode: .common)
        displayLink = link

        if case .window(let w) = target {
            let id = w.windowID
            trackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.trackWindow(id) }
            }
        }
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHUD() }
        }
        // A Space switch is a discontinuity: drop history so we never interpolate across it.
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
    }

    private func spaceChanged() {
        store.clear()
        capture?.reset()
        lastJob = ""
        if case .window(let w) = target {
            // Overlay follows the target window to whichever Space shows it now.
            if let live = Targeting.liveBounds(of: w.windowID), live.onScreen {
                window.orderFrontRegardless()
            }
        }
    }

    var targetDescription: String {
        switch target {
        case .window(let w):
            return w.owningApplication.map(Targeting.appName) ?? "window \(w.windowID)"
        case .display(_, let screen):
            return screen.localizedName
        }
    }

    func stop() async {
        guard !ended else { return }
        ended = true
        displayLink?.invalidate()
        trackTimer?.invalidate()
        hudTimer?.invalidate()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        await capture?.stop()
        window.orderOut(nil)
        store.clear()
    }

    private func end(_ reason: String?) async {
        guard !ended else { return }
        await stop()
        onEnded?(reason)
    }

    func toggleHUD() { setHUDVisible(!hudVisible) }

    func setHUDVisible(_ visible: Bool) {
        hudVisible = visible
        content.hud.isHidden = !visible
    }

    func setDebugFlow(_ on: Bool) { debugFlow = on; lastJob = "" }

    // MARK: Per-vsync

    @objc private func tick(_ link: CADisplayLink) {
        let layer = content.metalView.metalLayer
        let target = link.targetTimestamp

        if options.multiplier == 1 {
            // Passthrough: newest frame, no added delay. Nothing new → nothing to draw.
            guard let f = store.latest() else { return }
            let isNew = f.index != lastShownIndex
            if isNew {
                guard renderer.draw(.single(f), to: layer) else { return }
                lastShownIndex = f.index
            }
            stats.recordPresent(isNew ? .source : .held, glassLatency: isNew ? target - f.displayTime : nil)
            return
        }

        let frames = store.all()
        guard !frames.isEmpty else { return }
        let cadence = store.cadence()
        pacer.updateDelay(interval: options.content.steadyPacing ? cadence.baseInterval : cadence.interval,
                          readyLatency: cadence.readyLatency, now: CACurrentMediaTime(), target: target)
        let r = target - pacer.delay
        guard let decision = pacer.decide(times: frames.map(\.displayTime), contentTime: r) else { return }

        let job: Renderer.Job
        let kind: Stats.PresentKind
        var contentTime: Double? = r
        switch decision {
        case .single(let i, let k):
            job = .single(frames[i]); kind = k
            if k == .held {
                // Starvation only matters while the source is moving; a static app "holds" forever
                // and has no meaningful latency.
                // A real late frame is overdue by less than ~1.5 frame periods; longer gaps are
                // duplicates (static shots, drawings on twos/threes) where holding is correct.
                let period = options.content.steadyPacing ? cadence.baseInterval : cadence.interval
                let limit = options.content.steadyPacing ? 1.5 : 2.0
                if CACurrentMediaTime() - frames[i].arrivalTime < limit * period { pacer.noteStarved() }
                contentTime = nil
            } else {
                pacer.noteFed()
                contentTime = frames[i].displayTime
            }
        case .interpolate(let a, let b, let t):
            pacer.noteFed()
            if let flow = frames[b].aux?.flowFromPrev, frames[b].aux?.isCut != true {
                job = .interpolate(frames[a], frames[b], flow: flow, t: Float(t)); kind = .generated
            } else {
                // No motion field (first frame / resize) or a scene cut: show the nearer frame.
                let i = t < 0.5 ? a : b
                job = .single(frames[i]); kind = .source
            }
        }
        // Same frames at the same phase as last vsync (source slower than the output steps, or static):
        // the layer still shows that image, so skip the GPU work entirely.
        let identity = job.identity + (debugFlow ? "f" : "")
        if identity != lastJob {
            guard renderer.draw(job, to: layer, debugFlow: debugFlow) else { return }
            lastJob = identity
        }
        stats.recordPresent(kind, glassLatency: contentTime.map { target - $0 })
    }

    // MARK: Window tracking

    private func trackWindow(_ id: CGWindowID) {
        guard let live = Targeting.liveBounds(of: id) else {
            Task { await end("\(targetDescription) closed its window") }
            return
        }
        if !live.onScreen {
            if window.isVisible { window.orderOut(nil) }
            return
        }
        if !window.isVisible { window.orderFrontRegardless() }

        let newFrame = Targeting.cocoaRect(fromCG: live.rect)
        if newFrame != window.frame {
            if newFrame.size != window.frame.size {
                store.clear()
                capture?.reset()
                capture?.resize(to: CGSize(width: newFrame.width * pointPixelScale,
                                           height: newFrame.height * pointPixelScale))
            }
            window.setFrame(newFrame, display: false)
        }
    }

    // MARK: HUD

    private func updateHUD() {
        var s = stats.roll()
        s.delayMs = options.multiplier == 1 ? 0 : pacer.delay * 1000
        var line = String(
            format: " src %5.1f fps (raw %5.1f) │ out %5.1f │ gen %5.1f │ hold %4.1f │ glass %5.1f ms │ capture %4.1f ms",
            s.sourceFPS, s.deliveredFPS, s.presentFPS, s.generatedFPS, s.heldFPS, s.glassLatencyMs, s.captureLatencyMs)
        if options.multiplier != 1 {
            line += String(format: " │ flow %4.2f ms", s.flowMs)
            if engine == .neural { line += String(format: " │ model %4.1f ms %3.0f%%", s.neuralMs, s.neuralCoverage * 100) }
            line += String(format: " │ delay %4.1f ms", pacer.delay * 1000)
        }
        line += " │ \(options.content.label) · \(options.modeName) · \(engine.label)\(engineNote) "
        if options.logStats { print(line); fflush(stdout) }
        if hudVisible { content.setHUD(line) }
    }
}
