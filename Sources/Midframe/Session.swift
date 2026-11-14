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
    private var maxFPS: Int

    private var pointPixelScale: CGFloat = 2
    private var displayLink: CADisplayLink?
    private var trackTimer: Timer?
    /// When the target window was last seen missing from the window list (nil = present).
    private var missingSince: CFTimeInterval?
    /// Pending stream rebuild after a fullscreen / Space / size change of the target window.
    private var refreshWork: DispatchWorkItem?
    private var refreshing = false
    /// The target window is sliding without a mouse drag (Space switch animation); the overlay
    /// hides until it has stopped moving.
    private var lastAnimatedMove: CFTimeInterval?
    private var hudTimer: Timer?
    private var hudVisible: Bool
    private var debugFlow: Bool
    private var phase: Double = 0
    private var pacerGeneration: UInt64 = 0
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
            // Above the target, which may itself be raised (a Wine game in exclusive fullscreen).
            level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, w.windowLayer + 1))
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
        // Two drawables can block nextDrawable on the display-link thread under game load.
        content.metalView.metalLayer.maximumDrawableCount = 3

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
        var crop: CGRect?
        let frame: NSRect
        switch target {
        case .window(let w):
            // Captures the window's own contents regardless of what covers it, so the overlay on
            // top of it never feeds back into the capture.
            (filter, crop) = Self.windowFilter(w, content: try await Targeting.content(onScreenOnly: false))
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
        capture.crop = crop
        capture.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if case .window(let w) = self.target {
                    // The usual cause: the target window closed or its app quit. If it still
                    // exists (the stream died in a fullscreen transition), start a new stream.
                    if Targeting.liveBounds(of: w.windowID) != nil {
                        self.scheduleRefresh(after: 0.5)
                    } else {
                        await self.end("\(self.targetDescription)'s window is gone")
                    }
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
            MainActor.assumeIsolated {
                self?.updateRefreshRate()
                self?.updateHUD()
            }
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
            scheduleRefresh()
            // Overlay follows the target window to whichever Space shows it now.
            if lastAnimatedMove == nil, let live = Targeting.liveBounds(of: w.windowID), live.onScreen {
                window.orderFrontRegardless()
            }
        }
    }

    /// Rebuild the window stream once the target settles (fullscreen animations take ~0.7 s).
    private func scheduleRefresh(after delay: TimeInterval = 1.0) {
        guard case .window = target, !ended else { return }
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { Task { await self?.refreshCapture() } }
        }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func refreshCapture() async {
        guard case .window(let old) = target, !ended, !refreshing, let capture else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let content = try await Targeting.content(onScreenOnly: false)
            guard let w = content.windows.first(where: { $0.windowID == old.windowID }) else { return }
            let (filter, crop) = Self.windowFilter(w, content: content)
            store.clear()
            lastJob = ""
            let frame = Targeting.liveBounds(of: w.windowID).map { Targeting.cocoaRect(fromCG: $0.rect) } ?? window.frame
            capture.resize(to: CGSize(width: frame.width * pointPixelScale, height: frame.height * pointPixelScale))
            capture.crop = crop
            try await capture.restart(filter: filter)
        } catch {
            fputs("warning: could not restart capture: \(error.localizedDescription)\n", stderr)
            scheduleRefresh(after: 2)
        }
    }

    /// A window's own stream delivers nothing while the window is fullscreen (the window server
    /// presents it directly), so a fullscreen window is captured through its display instead,
    /// limited to that one window (which also keeps the overlay out of the capture).
    /// A fullscreen window may not cover its whole display: on a notched MacBook it sits below the
    /// notch (1728x1084 on a 1728x1117 screen), so the capture is cropped to the window (`crop`,
    /// in display points).
    static func windowFilter(_ w: SCWindow, content: SCShareableContent) -> (filter: SCContentFilter, crop: CGRect?) {
        let live = Targeting.liveBounds(of: w.windowID)?.rect ?? w.frame
        if let d = content.displays.first(where: { d in
            let f = d.frame
            return f.insetBy(dx: -1, dy: -1).contains(live) && live.width >= f.width - 1 && live.height >= f.height * 0.9
        }) {
            let crop = live.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
            return (SCContentFilter(display: d, including: [w]), crop)
        }
        return (SCContentFilter(desktopIndependentWindow: w), nil)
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
        refreshWork?.cancel()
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
                guard renderer.draw(.single(f), to: layer, targetTime: target, stats: stats) else { return }
                lastShownIndex = f.index
            }
            stats.recordPresent(isNew ? .source : .held, glassLatency: isNew ? target - f.displayTime : nil)
            return
        }

        let snapshot = store.snapshot()
        if snapshot.generation != pacerGeneration {
            pacer.reset()
            pacerGeneration = snapshot.generation
        }
        let frames = snapshot.frames
        guard !frames.isEmpty else { return }
        let cadence = store.cadence()
        pacer.updateDelay(interval: options.content.steadyPacing ? cadence.baseInterval : cadence.gameInterval,
                          readyLatency: cadence.readyLatency, now: CACurrentMediaTime(), target: target,
                          refresh: link.targetTimestamp - link.timestamp, times: frames.map(\.displayTime))
        let r = target - pacer.delay
        guard let decision = pacer.decide(times: frames.map(\.displayTime), contentTime: r) else { return }

        let job: Renderer.Job
        let kind: Stats.PresentKind
        var contentTime: Double? = r
        phase = 0
        switch decision {
        case .single(let i, let k):
            job = .single(frames[i]); kind = k
            if k == .held {
                // Starvation only matters while the source is moving; a static app "holds" forever
                // and has no meaningful latency.
                // A real late frame is overdue by less than ~1.5 frame periods; longer gaps are
                // duplicates (static shots, drawings on twos/threes) where holding is correct.
                let period = options.content.steadyPacing ? cadence.baseInterval : cadence.gameInterval
                let limit = options.content.steadyPacing ? 1.5 : 2.0
                if CACurrentMediaTime() - frames[i].arrivalTime < limit * period { pacer.noteStarved() }
                contentTime = nil
            } else {
                pacer.noteFed()
                contentTime = frames[i].displayTime
            }
        case .interpolate(let a, let b, let t):
            phase = t
            contentTime = frames[a].displayTime + t * (frames[b].displayTime - frames[a].displayTime)
            pacer.noteFed()
            if let flow = frames[b].aux?.flowFromPrev, frames[b].aux?.isCut != true {
                job = .interpolate(frames[a], frames[b], flow: flow, t: Float(t)); kind = .generated
            } else {
                // No motion field (first frame / resize) or a scene cut: show the nearer frame.
                let i = t < 0.5 ? a : b
                job = .single(frames[i]); kind = .source
                contentTime = frames[i].displayTime
            }
        }
        // Same frames at the same phase as last vsync (source slower than the output steps, or static):
        // the layer still shows that image, so skip the GPU work entirely.
        let debugMode = options.debugView != 0 ? options.debugView : (debugFlow ? 1 : 0)
        let identity = job.identity + "d\(debugMode)"
        if identity != lastJob {
            guard renderer.draw(job, to: layer, debugMode: debugMode, targetTime: target, stats: stats) else { return }
            lastJob = identity
        }
        stats.recordPresent(kind, glassLatency: contentTime.map { target - $0 })
    }

    // MARK: Window tracking

    private func trackWindow(_ id: CGWindowID) {
        // The window server briefly stops listing a window while it animates into or out of
        // fullscreen (e.g. Firefox), so only treat it as closed once it stays gone for a while.
        guard let live = Targeting.liveBounds(of: id) else {
            let now = CACurrentMediaTime()
            if missingSince == nil {
                missingSince = now
                if window.isVisible { window.orderOut(nil) }
            } else if now - missingSince! > 3 {
                Task { await end("\(targetDescription) closed its window") }
            }
            return
        }
        if missingSince != nil {
            missingSince = nil
            store.clear()
            capture?.reset()
            lastJob = ""
            scheduleRefresh()
        }
        if !live.onScreen {
            if window.isVisible { window.orderOut(nil) }
            return
        }
        let newFrame = Targeting.cocoaRect(fromCG: live.rect)

        // Stay above the target. Wine games raise their window (level 26) only while focused, so the
        // level changes after the session starts (e.g. Start was clicked in Midframe's window).
        let level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, live.layer + 1))
        if window.level != level { window.level = level }

        // During a Space switch the window server reports the target as on screen while it slides
        // a whole screen width sideways (onto a neighbouring monitor). Following it would draw the
        // overlay there, so hide while the window moves on its own (no mouse drag) and come back
        // once it has been still for a moment.
        let now = CACurrentMediaTime()
        if newFrame.origin != window.frame.origin, newFrame.size == window.frame.size, NSEvent.pressedMouseButtons == 0 {
            lastAnimatedMove = now
            if window.isVisible { window.orderOut(nil) }
            window.setFrame(newFrame, display: false)
            return
        }
        if let t = lastAnimatedMove {
            if now - t < 0.25 { return }
            lastAnimatedMove = nil
            store.clear()
            capture?.reset()
            lastJob = ""
        }
        if !window.isVisible { window.orderFrontRegardless() }

        if newFrame != window.frame {
            if newFrame.size != window.frame.size {
                store.clear()
                capture?.reset()
                capture?.resize(to: CGSize(width: newFrame.width * pointPixelScale,
                                           height: newFrame.height * pointPixelScale))
                scheduleRefresh()
            }
            window.setFrame(newFrame, display: false)
        }
    }

    /// Follow refresh-rate changes (System Settings → Displays, or the overlay moving to another
    /// monitor): the display link's range and the capture rate are both set from it.
    private func updateRefreshRate() {
        let screen: NSScreen?
        switch target {
        case .window: screen = window.screen ?? NSScreen.screens.first { $0.frame.intersects(window.frame) }
        case .display(_, let s): screen = NSScreen.screens.first { $0.frame == s.frame } ?? s
        }
        guard let hz = screen?.maximumFramesPerSecond, hz > 0, hz != maxFPS else { return }
        maxFPS = hz
        let f = Float(hz)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, f), maximum: f, preferred: f)
        capture?.setMaxFPS(hz)
    }

    // MARK: HUD

    private func updateHUD() {
        var s = stats.roll()
        s.delayMs = options.multiplier == 1 ? 0 : pacer.delay * 1000
        var line = String(
            format: " src %5.1f fps (raw %5.1f) │ out %5.1f │ gen %5.1f │ hold %4.1f │ glass %5.1f ms │ arrive %4.1f ms",
            s.sourceFPS, s.deliveredFPS, s.presentFPS, s.generatedFPS, s.heldFPS, s.glassLatencyMs, s.captureLatencyMs)
        if options.multiplier != 1 {
            line += String(format: " │ flow %4.2f ms", s.flowMs)
            if engine == .neural { line += String(format: " │ model %4.1f ms %3.0f%%", s.neuralMs, s.neuralCoverage * 100) }
            line += String(format: " │ delay %.1f [src%.1f ready%.1f lead%.1f m%.1f Δ%+.1f] ms t%.2f",
                           pacer.delay * 1000, pacer.intervalPart * 1000, pacer.readyPart * 1000,
                           pacer.leadPart * 1000, pacer.jitterMargin * 1000,
                           (pacer.delay - pacer.intervalPart - pacer.readyPart - pacer.leadPart - pacer.jitterMargin) * 1000, phase)
            line += String(format: " present%+.1f ms wait%.1f miss%d", s.presentOffsetMs, s.drawableWaitMs, s.drawableMisses)
        }
        line += " │ \(options.content.label) · \(options.modeName) · \(engine.label)\(engineNote) "
        if options.logStats { print(line); fflush(stdout) }
        if hudVisible { content.setHUD(line) }
    }
}
