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
    private let store: FrameStore
    private let stats = Stats()
    private var renderer: Renderer
    private var sdrRenderer: Renderer?
    private var hdrRenderer: Renderer?
    private var pendingHDRRendererTask: Task<Void, Never>?
    private var useHDR: Bool
    private var currentScreenID: CGDirectDisplayID?
    private var pendingHDRToggle: (target: Bool, count: Int)?
    private var failedHDRAutoTarget: (displayID: CGDirectDisplayID, targetHDR: Bool)?
    private var dumpDir: URL?
    private var dumpPlaybackStartedAt: CFTimeInterval?
    private struct DumpRequest: Sendable {
        let id: UInt64
        let directory: URL
        let completion: (@Sendable (Result<URL, Error>) -> Void)?
    }
    private var dumpRequestID: UInt64 = 0
    private var dumpRequests: [DumpRequest] = []
    private var dumpTimeouts: [UInt64: DispatchWorkItem] = [:]
    private var capture: Capture?
    private var displayFilter: SCContentFilter?
    private let window: OverlayWindow
    private let hudWindow: HUDWindow
    private var maxFPS: Int
    private var effectiveCaptureFPS: Int
    private var steadyCaptureWindows = 0
    private var effectiveDisplayFPS: Int
    private var steadyDisplayWindows = 0
    private var unevenDisplayWindows = 0

    struct GPUContentionRelief {
        private(set) var isActive = false
        private var cleanWindows = 0

        mutating func update(drawableWaitMs: Double, drawableMisses: Int = 0, flowMs: Double,
                             captureLatencyMs: Double, sourceFPS: Double, maxFPS: Int) -> Bool {
            // Low-FPS (<=40 fps) games have a >=25 ms frame budget, so only treat flow as
            // overloaded above 8 ms unless drawables are already waiting or missing.
            let lowFPS = sourceFPS > 0 && sourceFPS <= 40.0
            let flowOverload = lowFPS ? 8.0 : 5.0
            let flowClean = lowFPS ? 5.5 : 3.5
            let highFPSOverload = max(78.0, Double(maxFPS) * 0.65)
            let highFPSClean = max(69.6, Double(maxFPS) * 0.58)
            let refreshMs = maxFPS > 0 ? 1000.0 / Double(maxFPS) : 16.67
            let captureOverload = max(12.0, refreshMs * 1.1)
            let captureClean = max(6.0, refreshMs * 0.6)
            let overloaded = drawableWaitMs > 3.5
                || drawableMisses > 0
                || flowMs > flowOverload
                || captureLatencyMs > captureOverload
                || sourceFPS > highFPSOverload
            if overloaded {
                isActive = true
                cleanWindows = 0
                return true
            }
            if isActive {
                let clean = drawableWaitMs < 2.0
                    && drawableMisses == 0
                    && flowMs < flowClean
                    && captureLatencyMs < captureClean
                    && sourceFPS <= highFPSClean
                if clean {
                    cleanWindows += 1
                    if cleanWindows >= 6 {
                        isActive = false
                        cleanWindows = 0
                    }
                } else {
                    cleanWindows = 0
                }
            }
            return isActive
        }

        mutating func reset() { self = GPUContentionRelief() }
    }
    private var gpuRelief = GPUContentionRelief()

    private var pointPixelScale: CGFloat = 2
    private var displayLink: CADisplayLink?
    private var displayLinkScreenID: CGDirectDisplayID?
    private final class DisplayLinkTarget: NSObject {
        private weak var session: Session?

        init(session: Session) { self.session = session }

        @MainActor @objc func tick(_ link: CADisplayLink) { session?.tick(link) }
    }
    private struct LateLatch {
        let id: UInt64
        let target: CFTimeInterval
        let contentTime: Double
        let generation: UInt64
        let fallback: CapturedFrame
        let period: Double
        let timeout: DispatchSourceTimer
    }
    private static let renderBudget: CFTimeInterval = 0.0038
    private var lateLatch: LateLatch?
    private var lateLatchID: UInt64 = 0
    private var displayLinkIdle = false
    private var emptyStoreSince: CFTimeInterval?
    private var pipelinePaused = false
    private var awaitingFreshFrame = false
    private var suppressInterpolationUntil: CFTimeInterval = 0
    private var displaySpaceSettling = false
    private var displaySpaceRefresh: Task<Void, Never>?
    private var trackTimer: Timer?
    /// When the target window was last seen missing from the window list (nil = present).
    private var missingSince: CFTimeInterval?
    /// Pending stream rebuild after a fullscreen / Space / size change of the target window.
    private var refreshWork: DispatchWorkItem?
    private var refreshIsResumeFallback = false
    private var refreshing = false
    /// The target window is sliding without a mouse drag (Space switch animation); the overlay
    /// hides until it has stopped moving.
    private var lastAnimatedMove: CFTimeInterval?
    private var lastObservedSlideOrigin: NSPoint?
    private var hudTimer: Timer?
    private var hudVisible: Bool
    private var hudStyle: HUDStyle
    private var hudCorner: HUDCorner
    private var latestHUD: (snapshot: Stats.Snapshot, summary: String, details: String)?
    private var hasSeenFrame = false
    private var debugView: DebugView
    private var phase: Double = 0
    private var pacerGeneration: UInt64 = 0
    private var pacer: Pacer
    private var nativePassthrough = false
    private var lastShownIndex: UInt64 = 0
    private var lastJob: Renderer.Job.Identity?
    private var ended = false
    private var isSleeping = false
    private var spaceObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var engine: Engine
    private var engineNote = ""
    private var powerMonitor: PowerMonitor?
    private var keepANEWarmRequested: Bool

    /// Called once when the session ends on its own (target closed, capture failed). nil = normal.
    var onEnded: ((String?) -> Void)?
    /// Called twice a second with fresh stats.
    var onStats: ((Stats.Snapshot) -> Void)?

    init(target: ResolvedTarget, options: Options) throws {
        self.target = target
        self.options = options
        store = FrameStore(sessionMultiplier: options.multiplier)
        dumpDir = options.dumpDir
        hudVisible = options.showHUD
        hudStyle = options.hudStyle
        hudCorner = options.hudCorner
        debugView = options.debugView
        keepANEWarmRequested = options.keepANEWarm
        pacer = Pacer(multiplier: options.multiplier, steady: options.content.steadyPacing)
        engine = options.multiplier == 1 ? .classic : options.engine

        guard let device = MTLCreateSystemDefaultDevice() else { throw FGError("no Metal device") }
        self.device = device
        let frame: NSRect
        let level: NSWindow.Level
        let screen: NSScreen?
        switch target {
        case .window(let w):
            frame = Targeting.cocoaRect(fromCG: w.frame)
            // Above the target, which may itself be raised (a Wine game in exclusive fullscreen).
            level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, w.windowLayer + 1))
            screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
        case .display(_, let targetScreen):
            screen = targetScreen
            frame = targetScreen.frame
            level = .screenSaver
        }
        currentScreenID = Self.screenID(for: screen)
        maxFPS = screen?.maximumFramesPerSecond ?? 60
        effectiveCaptureFPS = maxFPS
        effectiveDisplayFPS = maxFPS

        let useHDR: Bool
        switch options.hdrMode {
        case .on: useHDR = true
        case .off: useHDR = false
        case .auto: useHDR = OverlayWindow.screenSupportsHDR(screen)
        }
        self.useHDR = useHDR
        renderer = try Renderer(device: device, pixelFormat: useHDR ? .rgba16Float : .bgra8Unorm,
                                passthroughOnly: options.multiplier == 1)
        renderer.content = options.content
        renderer.lowOverheadGamesWarp = options.content == .games
        renderer.maxInFlightRenders = options.content == .games ? 2 : 3
        if useHDR {
            hdrRenderer = renderer
        } else {
            sdrRenderer = renderer
        }

        let allSpaces: Bool
        if case .display = target { allSpaces = true } else { allSpaces = false }
        let overlay = OverlayWindow(frame: frame, level: level, allSpaces: allSpaces, hdr: useHDR)
        window = overlay
        hudWindow = HUDWindow(overlay: overlay, corner: options.hudCorner)
        overlay.metalView.metalLayer.device = device

        super.init()
    }

    deinit {
        pendingHDRRendererTask?.cancel()
        powerMonitor?.stop()
        lateLatch?.timeout.cancel()
        refreshWork?.cancel()
        displaySpaceRefresh?.cancel()
        for timeout in dumpTimeouts.values { timeout.cancel() }
        displayLink?.invalidate()
        trackTimer?.invalidate()
        hudTimer?.invalidate()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    func takeRestartModel() -> NeuralFlow.RestartModel? {
        ended ? capture?.takeRestartModel() : nil
    }

    func start(restartingWith previous: NeuralFlow.RestartModel? = nil) async throws {
        guard !ended else { return }
        defer { if self.capture == nil { hideOverlay() } }
        // Display mode: the overlay must exist on screen before it can be excluded from the capture.
        // Window mode: only show it once the target is on the current desktop (it may be on another
        // Space, e.g. a fullscreen game); window tracking brings it in when it appears.
        switch target {
        case .display:
            showOverlay()
        case .window(let w):
            if Targeting.liveBounds(of: w.windowID)?.onScreen == true { showOverlay() }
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
            // Register a hidden HUD with the window server so it can be excluded before it is shown.
            var excludedWindows: [SCWindow] = []
            do {
                let registerHUD = !hudVisible
                if registerHUD {
                    hudWindow.alphaValue = 0
                    hudWindow.orderFrontRegardless()
                }
                defer {
                    if registerHUD {
                        hudWindow.orderOut(nil)
                        hudWindow.alphaValue = 1
                        updateHUDVisibility()
                    }
                }
                let content = try await Targeting.content(onScreenOnly: false)
                guard !ended else { return }
                let captureWindows: [(window: NSWindow, name: String)] = [(window, "overlay"), (hudWindow, "HUD")]
                for (captureWindow, name) in captureWindows {
                    if let id = CGWindowID(exactly: captureWindow.windowNumber), id > 0,
                       let match = content.windows.first(where: { $0.windowID == id }) {
                        excludedWindows.append(match)
                    } else if captureWindow.sharingType == .none {
                        fputs("warning: the non-shareable \(name) was omitted from the display capture window list\n", stderr)
                    } else {
                        throw FGError("could not exclude the \(name) from display capture")
                    }
                }
            }
            filter = SCContentFilter(display: d, excludingWindows: excludedWindows)
            self.displayFilter = filter
            frame = screen.frame
        }
        guard !ended else { return }
        // At reduced resolution, the compositor scales the overlay layer up to the window.
        pointPixelScale = CGFloat(filter.pointPixelScale) * CGFloat(options.renderScale)

        let pixelSize = CGSize(width: frame.width * pointPixelScale, height: frame.height * pointPixelScale)
        let flow = options.multiplier == 1 ? nil : try FlowEstimator(device: device)
        var neural: NeuralFlow?
        if engine == .neural, options.content == .anime,
           NeuralFlow.locateModel(content: .anime)?.deletingPathExtension().lastPathComponent != "MidNet-anime" {
            // Anime rendering only uses neural fields from the anime model.
            renderer.neuralForAnime = false
            engine = .classic
            engineNote = " (no anime model)"
        }
        if engine == .neural {
            do {
                let n = try NeuralFlow(device: device, content: options.content, restartingWith: previous)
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
        // Start at the full refresh rate to measure source cadence before considering a lower cap.
        let capture = try Capture(device: device, filter: filter, pixelSize: pixelSize, maxFPS: effectiveCaptureFPS,
                                  store: store, stats: stats, flow: flow, neural: neural,
                                  useNV12: shouldUseNV12(hdr: useHDR),
                                  useHDR: useHDR, content: options.content)
        capture.crop = crop
        if case .window(let w) = target, Targeting.liveBounds(of: w.windowID)?.onScreen != true {
            pipelinePaused = true
            capture.setPaused(true)
            hideOverlay()
        }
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
        capture.onFormatUpdateFailed = { [weak self, weak capture] appliedHDR, appliedNV12 in
            Task { @MainActor in
                guard let self, let capture, !self.ended, self.capture === capture,
                      self.useHDR != appliedHDR,
                      capture.hasDesiredPixelFormats(useNV12: appliedNV12, useHDR: appliedHDR),
                      let renderer = appliedHDR ? self.hdrRenderer : self.sdrRenderer else { return }
                let failedTarget = self.useHDR
                if let screenID = self.currentScreenID {
                    self.failedHDRAutoTarget = (displayID: screenID, targetHDR: failedTarget)
                }
                self.cancelPendingHDRSwitch()
                self.applyHDRRenderer(appliedHDR, renderer: renderer)
                self.resetPresentation()
            }
        }
        let powerMonitor = PowerMonitor()
        self.powerMonitor = powerMonitor
        self.capture = capture
        powerMonitor.onChange = { [weak self] state in
            MainActor.assumeIsolated { self?.applyPowerState(state) }
        }
        applyPowerState(powerMonitor.current)
        do {
            try await capture.start()
        } catch {
            powerMonitor.stop()
            self.powerMonitor = nil
            self.capture = nil
            throw error
        }
        guard !ended else {
            await capture.stop()
            hideOverlay()
            return
        }
        capture.onNewFrame = { [weak self] in
            Task { @MainActor in
                guard let self, !self.ended, !self.pipelinePaused else { return }
                if self.lateLatch != nil {
                    self.finishLateLatch(arrivedEarly: true)
                } else if self.displayLinkIdle {
                    self.setDisplayLinkIdle(false)
                }
            }
        }

        installDisplayLink()
        if case .window(let w) = target {
            trackWindow(w.windowID)
            updateTrackingRate()
        }
        updateRefreshRate()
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
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillSleep() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidWake() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDisplayConfiguration() }
        }
    }

    private func handleWillSleep() {
        guard !ended else { return }
        isSleeping = true
        cancelLateLatch()
        displayLink?.isPaused = true
        refreshWork?.cancel()
        refreshWork = nil
        refreshIsResumeFallback = false
        displaySpaceRefresh?.cancel()
        displaySpaceRefresh = nil
        capture?.setPaused(true)
        resetPresentation()
    }

    private func handleDidWake() {
        guard !ended else { return }
        isSleeping = false
        switch target {
        case .window(let w):
            if !pipelinePaused {
                awaitingFreshFrame = true
                capture?.setPaused(false)
                resetTimeline()
                installDisplayLink(on: currentScreen())
                scheduleRefresh(after: 0.5)
            }
            trackWindow(w.windowID)
        case .display(let display, _):
            guard let screen = Targeting.screen(for: display) else {
                Task { await self.end("Target display was disconnected") }
                return
            }
            capture?.setPaused(false)
            awaitingFreshFrame = true
            displaySpaceSettling = true
            suppressInterpolationUntil = CACurrentMediaTime() + 0.50
            resetTimeline()
            updateDisplayConfiguration()
            installDisplayLink(on: screen)
            scheduleDisplaySpaceRefresh(after: 0.5)
        }
    }

    private func spaceChanged() {
        switch target {
        case .window(let w):
            // A Space change on another display can leave both windows in place.
            if window.isVisible && window.isOnActiveSpace,
               let live = Targeting.liveBounds(of: w.windowID), live.onScreen,
               Targeting.cocoaRect(fromCG: live.rect) == window.frame {
                return
            }
            // Pausing clears the capture history and orders both windows out. Tracking resumes
            // the pipeline on screen, with the windows hidden until a fresh frame is drawn.
            awaitingFreshFrame = true
            setPipelinePaused(true)
            scheduleRefresh()
            trackWindow(w.windowID)
        case .display(let display, _):
            guard let screen = Targeting.screen(for: display) else {
                Task { await self.end("Target display was disconnected") }
                return
            }
            hideOverlay()
            awaitingFreshFrame = true
            displaySpaceSettling = true
            suppressInterpolationUntil = CACurrentMediaTime() + 0.50
            resetTimeline()
            // The view's display link can stop ticking while the overlay is ordered out.
            installDisplayLink(on: screen)
            scheduleDisplaySpaceRefresh(after: 0.25)
        }
    }

    private func scheduleDisplaySpaceRefresh(after delay: TimeInterval) {
        let previous = displaySpaceRefresh
        previous?.cancel()
        displaySpaceRefresh = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            // A cancelled task may already be restarting the stream. Let it finish first.
            await previous?.value
            guard !Task.isCancelled, let self, !self.ended,
                  let capture = self.capture, let filter = self.displayFilter else { return }

            // Discard frames from the transition. A new stream captures even a static desktop.
            self.resetTimeline()
            do {
                try await capture.restart(filter: filter)
                guard !Task.isCancelled, !self.ended else { return }
                self.displaySpaceSettling = false
                self.displaySpaceRefresh = nil
            } catch {
                guard !Task.isCancelled, !self.ended else { return }
                await self.end("Could not restart display capture: \(error.localizedDescription)")
            }
        }
    }

    private func resetTimeline() {
        capture?.reset()
        resetCaptureFPS()
        resetPresentation()
    }

    private func resetPresentation() {
        cancelLateLatch()
        lastJob = nil
        lastShownIndex = 0
        phase = 0
        emptyStoreSince = nil
        resetPacer()
        capture?.setNeuralDeadlineBudget(nil)
        resetGPUContentionRelief()
        setDisplayLinkIdle(false)
    }

    private func resetPacer() {
        pacer.reset()
        setNativePassthrough(false)
    }

    private func setNativePassthrough(_ active: Bool) {
        guard nativePassthrough != active else { return }
        nativePassthrough = active
        capture?.setNativePassthrough(active)
    }

    private func resetGPUContentionRelief() {
        gpuRelief.reset()
        capture?.setGPUContentionRelief(false)
    }

    private func setPipelinePaused(_ paused: Bool) {
        guard case .window = target, pipelinePaused != paused else { return }
        pipelinePaused = paused
        if paused { cancelLateLatch() }
        // Capture clears the store and invalidates in-flight frames under the same lock.
        capture?.setPaused(paused)
        if paused {
            resetGPUContentionRelief()
            hideOverlay()
            resetCaptureFPS()
            cancelResumeFallback()
        } else {
            awaitingFreshFrame = true
            resetPresentation()
            // A view's display link can stop ticking while its window is ordered out.
            let screen = NSScreen.screens.first { $0.frame.intersects(window.frame) } ?? NSScreen.main
            installDisplayLink(on: screen)
            if refreshWork == nil { scheduleRefresh(after: 0.08, resumeFallback: true) }
        }
        updatePipelineScheduling()
    }

    /// Rebuild the window stream once the target settles (fullscreen animations take ~0.7 s).
    private func scheduleRefresh(after delay: TimeInterval = 1.0, resumeFallback: Bool = false) {
        guard case .window = target, !ended else { return }
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshWork = nil
                self.refreshIsResumeFallback = false
                Task { await self.refreshCapture(resumeFallback: resumeFallback) }
            }
        }
        refreshWork = work
        refreshIsResumeFallback = resumeFallback
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelResumeFallback() {
        guard refreshIsResumeFallback else { return }
        refreshWork?.cancel()
        refreshWork = nil
        refreshIsResumeFallback = false
    }

    private func showOverlayAfterFreshDraw() {
        guard awaitingFreshFrame, !displaySpaceSettling, !pipelinePaused, !ended else { return }
        awaitingFreshFrame = false
        cancelResumeFallback()
        showOverlay()
        installDisplayLink()
    }

    private func refreshCapture(resumeFallback: Bool) async {
        guard case .window(let old) = target, !ended, !refreshing, let capture else { return }
        if resumeFallback && (pipelinePaused || !awaitingFreshFrame) { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let content = try await Targeting.content(onScreenOnly: false)
            guard !ended, let w = content.windows.first(where: { $0.windowID == old.windowID }) else { return }
            if resumeFallback && (pipelinePaused || !awaitingFreshFrame) { return }
            let (filter, crop) = Self.windowFilter(w, content: content)
            let newScale = CGFloat(filter.pointPixelScale) * CGFloat(options.renderScale)
            if abs(newScale - pointPixelScale) > 1e-3 { pointPixelScale = newScale }
            resetTimeline()
            let frame = Targeting.liveBounds(of: w.windowID).map { Targeting.cocoaRect(fromCG: $0.rect) } ?? window.frame
            capture.resize(to: CGSize(width: frame.width * pointPixelScale, height: frame.height * pointPixelScale))
            capture.crop = crop
            try await capture.restart(filter: filter)
        } catch let error as FGError where error.isPermission {
            await end(error.localizedDescription)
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
        cancelPendingHDRSwitch()
        powerMonitor?.stop()
        powerMonitor = nil
        let pendingDumps = dumpRequests
        dumpRequests.removeAll()
        for timeout in dumpTimeouts.values { timeout.cancel() }
        dumpTimeouts.removeAll()
        for request in pendingDumps {
            request.completion?(.failure(FGError("session stopped before an interpolated frame was available")))
        }
        cancelLateLatch()
        displayLink?.invalidate()
        displayLink = nil
        capture?.onNewFrame = nil
        capture?.onError = nil
        capture?.onFormatUpdateFailed = nil
        trackTimer?.invalidate()
        refreshWork?.cancel()
        refreshWork = nil
        refreshIsResumeFallback = false
        displaySpaceRefresh?.cancel()
        displaySpaceRefresh = nil
        hudTimer?.invalidate()
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        hideOverlay()
        await capture?.stop()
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
        if visible { renderHUD() }
        updateHUDVisibility()
    }

    func setHUDStyle(_ style: HUDStyle) {
        hudStyle = style
        renderHUD()
    }

    func setHUDCorner(_ corner: HUDCorner) {
        hudCorner = corner
        hudWindow.position(relativeTo: window.frame, corner: corner)
    }

    private func showOverlay() {
        guard !ended, !pipelinePaused, !awaitingFreshFrame else { return }
        window.orderFrontRegardless()
        hudWindow.position(relativeTo: window.frame, corner: hudCorner)
        updateHUDVisibility()
    }

    private func hideOverlay() {
        hudWindow.orderOut(nil)
        window.orderOut(nil)
    }

    private func updateHUDVisibility() {
        if hudVisible && !pipelinePaused && !awaitingFreshFrame && !ended && window.isVisible && window.isOnActiveSpace {
            if !hudWindow.isVisible || !hudWindow.isOnActiveSpace {
                if hudWindow.isVisible { hudWindow.orderOut(nil) }
                hudWindow.orderFrontRegardless()
            }
        } else if hudWindow.isVisible {
            hudWindow.orderOut(nil)
        }
    }

    func setDebugView(_ view: DebugView) {
        guard debugView != view else { return }
        debugView = view
        lastJob = nil
        setDisplayLinkIdle(false)
    }

    func setDebugFlow(_ on: Bool) { setDebugView(on ? .flow : .off) }

    func setKeepANEWarm(_ on: Bool) {
        keepANEWarmRequested = on
        if let powerMonitor { applyPowerState(powerMonitor.current) }
    }

    private func applyPowerState(_ state: PowerState) {
        stats.setPowerThrottle(state.statusBadge)
        guard let capture else { return }
        if engine == .neural {
            capture.neuralEnabled = !state.preferClassicForEfficiency
        }
        capture.setKeepANEWarm(keepANEWarmRequested && state.allowANEKeepWarm)
    }

    func requestDump(to directory: URL, completion: (@Sendable (Result<URL, Error>) -> Void)? = nil) {
        guard !ended, options.multiplier != 1 else {
            completion?(.failure(FGError("an active interpolation session is required to dump a frame pair")))
            return
        }
        dumpRequestID &+= 1
        let id = dumpRequestID
        dumpRequests.append(DumpRequest(id: id, directory: directory, completion: completion))
        setDisplayLinkIdle(false)
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let index = self.dumpRequests.firstIndex(where: { $0.id == id }) else { return }
                let request = self.dumpRequests.remove(at: index)
                self.dumpTimeouts.removeValue(forKey: id)
                request.completion?(.failure(FGError("no interpolated frame within 3 s")))
            }
        }
        dumpTimeouts[id] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: timeout)
    }

    // MARK: Per-vsync

    nonisolated static func neuralDeadlineBudget(period: Double, maxFPS: Int) -> Double {
        let displayFloor = maxFPS > 0 ? min(0.0165, 0.95 / Double(maxFPS)) : 0.006
        if period >= 1.0 / 35 {
            return min(0.022, max(displayFloor, period * 0.65))
        }
        return max(0.006, displayFloor, period * 0.50)
    }

    private func tick(_ link: CADisplayLink) {
        guard link === displayLink else { return }
        if let pending = lateLatch {
            cancelLateLatch()
            recordUndrawnHold(frame: pending.fallback, period: pending.period)
        }
        guard !isSleeping, !pipelinePaused, !displayLinkIdle, !displaySpaceSettling, !ended else { return }
        let target = link.targetTimestamp

        let awaitingDisplayFrame = awaitingFreshFrame && displayFilter != nil
        if options.multiplier == 1 || awaitingDisplayFrame || CACurrentMediaTime() < suppressInterpolationUntil {
            // Passthrough: newest frame, no added delay. Nothing new → nothing to draw.
            guard let f = store.latest() else {
                idleIfStatic(since: nil)
                return
            }
            emptyStoreSince = nil
            let isNew = f.index != lastShownIndex
            if isNew {
                guard renderer.draw(.single(f), to: window.metalView.metalLayer, targetTime: target, stats: stats)
                else { return }
                lastShownIndex = f.index
                showOverlayAfterFreshDraw()
            } else {
                idleIfStatic(since: f)
            }
            stats.recordPresent(isNew ? .source : .held, drew: isNew, glassLatency: isNew ? target - f.displayTime : nil)
            return
        }

        let snapshot = store.snapshot()
        if snapshot.generation != pacerGeneration {
            resetPacer()
            pacerGeneration = snapshot.generation
        }
        let frames = snapshot.frames
        guard !frames.isEmpty else {
            idleIfStatic(since: nil)
            return
        }
        emptyStoreSince = nil
        let cadence = store.cadence()
        let period = options.content.steadyPacing ? cadence.baseInterval : cadence.gameInterval
        let times = frames.map(\.displayTime)
        pacer.updateDelay(interval: period,
                          readyLatency: cadence.readyLatency, now: CACurrentMediaTime(), target: target,
                          refresh: target - link.timestamp, times: times)
        setNativePassthrough(options.multiplier != 1 && pacer.isNativePassthrough)
        if engine == .neural, options.content == .games {
            // Uneven low-FPS games can have short gaps within a much slower source cadence.
            let budgetPeriod = max(period, cadence.interval)
            capture?.setNeuralDeadlineBudget(Self.neuralDeadlineBudget(period: budgetPeriod, maxFPS: effectiveDisplayFPS))
        }
        let r = target - pacer.delay
        guard let decision = pacer.decide(times: times, contentTime: r) else { return }
        if !options.content.steadyPacing, case .single(let i, .held) = decision,
           scheduleLateLatch(target: target, contentTime: r, generation: snapshot.generation,
                             fallback: frames[i], period: period) {
            return
        }
        present(decision, frames: frames, target: target, period: period)
    }

    private func scheduleLateLatch(target: CFTimeInterval, contentTime: Double, generation: UInt64,
                                   fallback: CapturedFrame, period: Double) -> Bool {
        let waitBudget = target - CACurrentMediaTime() - Self.renderBudget
        guard waitBudget > 0.001, lateLatch == nil else { return false }

        lateLatchID &+= 1
        let id = lateLatchID
        let deadline = DispatchTime.now() + min(waitBudget, 0.0045)
        let timeout = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timeout.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.lateLatch?.id == id else { return }
                self.finishLateLatch(arrivedEarly: false)
            }
        }
        lateLatch = LateLatch(id: id, target: target, contentTime: contentTime, generation: generation,
                              fallback: fallback, period: period, timeout: timeout)
        timeout.schedule(deadline: deadline, leeway: .microseconds(250))
        timeout.activate()
        // A frame may have arrived after the tick's snapshot.
        if store.latest()?.index != fallback.index {
            finishLateLatch(arrivedEarly: true)
        }
        return true
    }

    private func cancelLateLatch() {
        guard let lateLatch else { return }
        lateLatch.timeout.cancel()
        self.lateLatch = nil
    }

    private func finishLateLatch(arrivedEarly: Bool) {
        guard let pending = lateLatch else { return }
        guard !ended, !pipelinePaused, !displayLinkIdle, !displaySpaceSettling else {
            cancelLateLatch()
            return
        }
        guard CACurrentMediaTime() < pending.target else {
            cancelLateLatch()
            recordUndrawnHold(frame: pending.fallback, period: pending.period)
            return
        }
        let snapshot = store.snapshot()
        if snapshot.generation != pacerGeneration {
            resetPacer()
            pacerGeneration = snapshot.generation
        }
        let canDrawFallback = snapshot.generation == pending.generation
        let cutoff = pending.target - Self.renderBudget
        guard CACurrentMediaTime() <= cutoff else {
            finishLateLatchWithFallback(pending, canDraw: canDrawFallback)
            return
        }
        let frames = snapshot.frames
        guard let decision = pacer.decide(times: frames.map(\.displayTime), contentTime: pending.contentTime) else {
            cancelLateLatch()
            return
        }
        guard CACurrentMediaTime() <= cutoff else {
            finishLateLatchWithFallback(pending, canDraw: canDrawFallback)
            return
        }
        if case .single(_, .held) = decision {
            guard !arrivedEarly else { return }
            cancelLateLatch()
            present(decision, frames: frames, target: pending.target, period: pending.period)
        } else {
            cancelLateLatch()
            if present(decision, frames: frames, target: pending.target, period: pending.period) {
                stats.recordLateLatchSave()
            }
        }
    }

    private func finishLateLatchWithFallback(_ pending: LateLatch, canDraw: Bool) {
        cancelLateLatch()
        if canDraw, CACurrentMediaTime() < pending.target {
            if !present(.single(index: 0, kind: .held), frames: [pending.fallback],
                        target: pending.target, period: pending.period) {
                stats.recordPresent(.held, drew: false, glassLatency: nil)
            }
        } else {
            recordUndrawnHold(frame: pending.fallback, period: pending.period)
        }
    }

    private func recordUndrawnHold(frame: CapturedFrame, period: Double) {
        noteStarvationIfOverdue(frame: frame, period: period)
        stats.recordPresent(.held, drew: false, glassLatency: nil)
    }

    private func noteStarvationIfOverdue(frame: CapturedFrame, period: Double) {
        // Long gaps usually come from duplicate content, where holding is correct.
        let limit = options.content.steadyPacing ? 1.5 : 2.0
        let phaseOffset = options.multiplier >= 2 ? period / Double(options.multiplier) : 0
        if CACurrentMediaTime() - frame.arrivalTime - phaseOffset < limit * period { pacer.noteStarved() }
    }

    @discardableResult
    private func present(_ decision: Pacer.Decision, frames: [CapturedFrame], target: CFTimeInterval,
                         period: Double) -> Bool {
        let job: Renderer.Job
        let kind: Stats.PresentKind
        var contentTime: Double?
        phase = 0
        switch decision {
        case .single(let i, let k):
            job = .single(frames[i]); kind = k
            if k == .held {
                noteStarvationIfOverdue(frame: frames[i], period: period)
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
        let debugMode = debugView.mode
        let identity = job.identity(debugMode: debugMode)
        let drew = identity != lastJob
        if drew {
            guard renderer.draw(job, to: window.metalView.metalLayer, debugMode: debugMode, targetTime: target, stats: stats)
            else { return false }
            lastJob = identity
            showOverlayAfterFreshDraw()
        } else {
            idleIfStatic(since: frames.last)
        }
        dumpPairIfRequested(job, drew: drew)
        stats.recordPresent(kind, drew: drew, glassLatency: contentTime.map { target - $0 })
        return true
    }

    // Published frames keep their render textures alive and read-only for the dump queue.
    private struct DumpPair: @unchecked Sendable {
        let a: CapturedFrame
        let b: CapturedFrame
        let flow: (a: MTLTexture, b: MTLTexture)
        let t: Float
    }

    private func dumpPairIfRequested(_ job: Renderer.Job, drew: Bool) {
        var cliDirectory: URL?
        if drew, let dumpDir {
            let now = CACurrentMediaTime()
            let started = dumpPlaybackStartedAt ?? now
            dumpPlaybackStartedAt = started
            if hasSeenFrame, now - started >= 0.5, let snapshot = latestHUD?.snapshot, snapshot.presentFPS > 0 {
                cliDirectory = dumpDir
            }
        }
        guard cliDirectory != nil || !dumpRequests.isEmpty,
              case .interpolate(let a, let b, let flow, let t) = job else { return }
        var requests = dumpRequests
        dumpRequests.removeAll()
        for request in requests {
            dumpTimeouts.removeValue(forKey: request.id)?.cancel()
        }
        if let cliDirectory {
            dumpDir = nil
            requests.append(DumpRequest(id: 0, directory: cliDirectory, completion: nil))
        }
        var snapshot = latestHUD?.snapshot ?? Stats.Snapshot()
        snapshot.delayMs = pacer.delay * 1000
        let line = statsLine(snapshot, summary: statsSummary(snapshot))
        let content = options.content
        let engine = engine
        let neuralForAnime = renderer.neuralForAnime
        let pair = DumpPair(a: a, b: b, flow: flow, t: t)
        DispatchQueue.global(qos: .utility).async { [device, requests] in
            for request in requests {
                let result = Result {
                    try FrameDump.write(device: device, a: pair.a, b: pair.b, flow: pair.flow, t: pair.t,
                                        content: content, engine: engine, neuralForAnime: neuralForAnime,
                                        statsLine: line, to: request.directory)
                }
                switch result {
                case .success(let path): fputs("dumped frame pair to \(path.path)\n", stderr)
                case .failure(let error): fputs("error: could not dump frame pair: \(error)\n", stderr)
                }
                if let completion = request.completion {
                    DispatchQueue.main.async { completion(result) }
                }
            }
        }
    }

    private func idleIfStatic(since frame: CapturedFrame?) {
        guard !awaitingFreshFrame else { return }
        let now = CACurrentMediaTime()
        if frame == nil && emptyStoreSince == nil { emptyStoreSince = now }
        let lastActivity = frame?.arrivalTime ?? emptyStoreSince ?? now
        guard now - lastActivity > 1 else { return }
        setDisplayLinkIdle(true)
        // A frame may have been published between the tick's snapshot and pausing the link.
        if store.latest()?.index != frame?.index { setDisplayLinkIdle(false) }
    }

    private func setDisplayLinkIdle(_ idle: Bool) {
        guard displayLinkIdle != idle else { return }
        displayLinkIdle = idle
        if !idle, options.content == .games, effectiveCaptureFPS < min(60, maxFPS) {
            setCaptureFPS(maxFPS)
        }
        updatePipelineScheduling()
    }

    private func updatePipelineScheduling() {
        displayLink?.isPaused = isSleeping || pipelinePaused || displayLinkIdle
        updateTrackingRate()
    }

    private func installDisplayLink(on screen: NSScreen? = nil) {
        cancelLateLatch()
        displayLink?.invalidate()
        let target = DisplayLinkTarget(session: self)
        let selector = #selector(DisplayLinkTarget.tick(_:))
        let resolvedScreen = screen ?? currentScreen()
        displayLinkScreenID = Self.screenID(for: resolvedScreen)
        let link = resolvedScreen?.displayLink(target: target, selector: selector)
            ?? window.metalView.displayLink(target: target, selector: selector)
        displayLink = link
        link.isPaused = isSleeping || pipelinePaused || displayLinkIdle
        updateDisplayLinkRate()
        link.add(to: .main, forMode: .common)
    }

    private func updateDisplayLinkRate() {
        let targetHz = Float(min(effectiveDisplayFPS, maxFPS))
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, targetHz), maximum: targetHz,
                                                               preferred: targetHz)
    }

    // MARK: Window tracking

    private func updateTrackingRate() {
        guard case .window(let w) = target, !ended else { return }
        let id = w.windowID
        let interval = pipelinePaused && lastObservedSlideOrigin == nil ? 0.25 : 1.0 / 30.0
        guard trackTimer?.timeInterval != interval else { return }
        trackTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackWindow(id) }
        }
        trackTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func trackWindow(_ id: CGWindowID) {
        guard !ended else { return }
        let now = CACurrentMediaTime()
        // The window server briefly stops listing a window while it animates into or out of
        // fullscreen (e.g. Firefox), so only treat it as closed once it stays gone for a while.
        guard let live = Targeting.liveBounds(of: id) else {
            setPipelinePaused(true)
            if missingSince == nil {
                missingSince = now
            } else if now - missingSince! > 3 {
                Task { await end("\(targetDescription) closed its window") }
            }
            return
        }
        if missingSince != nil {
            missingSince = nil
            scheduleRefresh()
        }
        let newFrame = Targeting.cocoaRect(fromCG: live.rect)

        // Follow the observed origin while the overlay stays at its last settled position.
        // WindowServer can report the target as on screen while it slides onto a neighboring display.
        let previousOrigin = lastObservedSlideOrigin ?? window.frame.origin
        let stillMoving = newFrame.origin != previousOrigin
        if stillMoving, lastObservedSlideOrigin != nil || (live.onScreen && NSEvent.pressedMouseButtons == 0) {
            lastAnimatedMove = now
            lastObservedSlideOrigin = newFrame.origin
            setPipelinePaused(true)
            updateTrackingRate()
        }
        let intersectsAnyScreen = NSScreen.screens.contains { $0.frame.intersects(newFrame) }
        if let t = lastAnimatedMove {
            guard Self.canSettleAnimatedMove(elapsed: now - t, onScreen: live.onScreen,
                                            intersectsAnyScreen: intersectsAnyScreen, stillMoving: stillMoving)
            else { return }
            lastAnimatedMove = nil
            lastObservedSlideOrigin = nil
        } else if !live.onScreen || !intersectsAnyScreen {
            setPipelinePaused(true)
            return
        }

        // Stay above the target. Wine games raise their window (level 26) only while focused, so the
        // level changes after the session starts (e.g. Start was clicked in Midframe's window).
        let level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, live.layer + 1))
        if window.level != level {
            window.level = level
            hudWindow.level = NSWindow.Level(rawValue: level.rawValue + 1)
        }

        let sizeChanged = newFrame.size != window.frame.size
        if newFrame != window.frame { setOverlayFrame(newFrame) }
        let screen = currentScreen()
        let expectedScale = screen.map { $0.backingScaleFactor * CGFloat(options.renderScale) } ?? pointPixelScale
        let scaleChanged = abs(expectedScale - pointPixelScale) > 1e-3
        if scaleChanged { pointPixelScale = expectedScale }
        if sizeChanged || scaleChanged {
            capture?.resize(to: CGSize(width: newFrame.width * pointPixelScale,
                                       height: newFrame.height * pointPixelScale))
            resetTimeline()
            if sizeChanged { scheduleRefresh() }
        }
        if let screenID = Self.screenID(for: screen), screenID != currentScreenID {
            updateDisplayConfiguration()
        }
        setPipelinePaused(false)
        if window.isVisible {
            updateHUDVisibility()
        } else if !awaitingFreshFrame {
            showOverlay()
        }
    }

    nonisolated static func canSettleAnimatedMove(elapsed: CFTimeInterval, onScreen: Bool,
                                                 intersectsAnyScreen: Bool, stillMoving: Bool) -> Bool {
        !stillMoving && elapsed >= 0.25 && onScreen && intersectsAnyScreen
    }

    private func setOverlayFrame(_ frame: NSRect) {
        window.setFrame(frame, display: false)
        hudWindow.position(relativeTo: window.frame, corner: hudCorner)
    }

    private func currentScreen() -> NSScreen? {
        switch target {
        case .window: return window.screen ?? NSScreen.screens.first { $0.frame.intersects(window.frame) }
        case .display(let display, _): return Targeting.screen(for: display)
        }
    }

    private static func screenID(for screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    nonisolated static func nextHDRState(current: Bool, desired: Bool, screenChanged: Bool,
                                        pending: inout (target: Bool, count: Int)?) -> Bool {
        guard !screenChanged, desired != current else {
            pending = nil
            return desired
        }
        let previousCount = pending?.target == desired ? pending?.count : nil
        let count = (previousCount ?? 0) + 1
        if count >= 6 {
            pending = nil
            return desired
        }
        pending = (target: desired, count: count)
        return current
    }

    private func updateDisplayConfiguration(pollHDR: Bool = false) {
        guard !ended else { return }
        guard let screen = currentScreen(), let screenID = Self.screenID(for: screen) else {
            cancelPendingHDRSwitch()
            if case .display = target {
                Task { await self.end("Target display was disconnected") }
            }
            return
        }
        let screenChanged = currentScreenID != nil && currentScreenID != screenID
        currentScreenID = screenID
        if screenChanged { failedHDRAutoTarget = nil }
        if case .display = target {
            let frame = screen.frame
            let sizeChanged = frame.size != window.frame.size
            if frame != window.frame {
                setOverlayFrame(frame)
            }
            let expectedScale = screen.backingScaleFactor * CGFloat(options.renderScale)
            let scaleChanged = abs(expectedScale - pointPixelScale) > 1e-3
            if scaleChanged { pointPixelScale = expectedScale }
            if sizeChanged || scaleChanged {
                capture?.resize(to: CGSize(width: frame.width * pointPixelScale,
                                           height: frame.height * pointPixelScale))
                resetTimeline()
            }
            if screenChanged || sizeChanged || displayLinkScreenID != screenID {
                installDisplayLink(on: screen)
            }
        } else if case .window = target {
            let hz = screen.maximumFramesPerSecond
            let rateChanged = hz > 0 && hz != maxFPS
            if screenChanged || rateChanged || displayLinkScreenID != screenID {
                if rateChanged {
                    maxFPS = hz
                    resetCaptureFPS()
                }
                installDisplayLink(on: screen)
            }
        }
        guard options.hdrMode == .auto else { return }
        let desired = OverlayWindow.screenSupportsHDR(screen, currentlyHDR: useHDR)
        guard desired != useHDR else {
            failedHDRAutoTarget = nil
            cancelPendingHDRSwitch()
            return
        }
        if let failed = failedHDRAutoTarget, failed.displayID == screenID, failed.targetHDR == desired {
            return
        }
        // Only timed polls advance same-display hysteresis. Screen changes can switch immediately.
        guard pendingHDRRendererTask == nil, screenChanged || pollHDR else { return }
        let newHDR = Self.nextHDRState(current: useHDR, desired: desired, screenChanged: screenChanged,
                                      pending: &pendingHDRToggle)
        guard newHDR != useHDR else { return }
        if let cached = newHDR ? hdrRenderer : sdrRenderer {
            applyHDRSwitch(newHDR, renderer: cached)
            return
        }

        let device = self.device
        let passthroughOnly = options.multiplier == 1
        pendingHDRRendererTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let result = Result {
                try Renderer(device: device, pixelFormat: newHDR ? .rgba16Float : .bgra8Unorm,
                             passthroughOnly: passthroughOnly)
            }
            await self?.finishHDRRendererCompilation(result, hdr: newHDR)
        }
    }

    private func cancelPendingHDRSwitch() {
        pendingHDRToggle = nil
        pendingHDRRendererTask?.cancel()
        pendingHDRRendererTask = nil
    }

    private func finishHDRRendererCompilation(_ result: sending Result<Renderer, Error>, hdr: Bool) {
        guard !Task.isCancelled, !ended else { return }
        pendingHDRRendererTask = nil
        guard useHDR != hdr, let screen = currentScreen(),
              OverlayWindow.screenSupportsHDR(screen, currentlyHDR: useHDR) == hdr else { return }
        switch result {
        case .success(let compiled):
            if hdr {
                hdrRenderer = compiled
            } else {
                sdrRenderer = compiled
            }
            applyHDRSwitch(hdr, renderer: compiled)
        case .failure(let error):
            fputs("warning: could not switch the overlay to \(hdr ? "HDR" : "SDR"): \(error)\n", stderr)
        }
    }

    private func shouldUseNV12(hdr: Bool) -> Bool {
        !hdr && !options.forceBGRA && options.multiplier != 1
    }

    private func applyHDRSwitch(_ hdr: Bool, renderer newRenderer: Renderer) {
        applyHDRRenderer(hdr, renderer: newRenderer)
        capture?.setPixelFormats(useNV12: shouldUseNV12(hdr: hdr), useHDR: hdr)
        resetTimeline()
    }

    private func applyHDRRenderer(_ hdr: Bool, renderer newRenderer: Renderer) {
        newRenderer.content = renderer.content
        newRenderer.engine = renderer.engine
        newRenderer.neuralForAnime = renderer.neuralForAnime
        newRenderer.lowOverheadGamesWarp = renderer.lowOverheadGamesWarp
        newRenderer.maxInFlightRenders = renderer.maxInFlightRenders

        useHDR = hdr
        renderer = newRenderer
        window.configureHDR(hdr)
    }

    /// Follow refresh-rate changes (System Settings → Displays, or the overlay moving to another
    /// monitor): the display link's range and the capture rate are both set from it.
    private func updateRefreshRate() {
        guard !ended else { return }
        if let screen = currentScreen(), screen.maximumFramesPerSecond > 0, screen.maximumFramesPerSecond != maxFPS {
            maxFPS = screen.maximumFramesPerSecond
            resetCaptureFPS()
            if case .window = target {
                installDisplayLink(on: screen)
            }
        }
        updateDisplayConfiguration(pollHDR: true)
    }

    private func setCaptureFPS(_ fps: Int) {
        guard effectiveCaptureFPS != fps else { return }
        effectiveCaptureFPS = fps
        capture?.setMaxFPS(fps)
    }

    private func resetCaptureFPS() {
        steadyCaptureWindows = 0
        setCaptureFPS(maxFPS)
        steadyDisplayWindows = 0
        unevenDisplayWindows = 0
        setDisplayFPS(maxFPS)
    }

    nonisolated static func nextGameCaptureFPS(current: Int, maxFPS: Int, sourceFPS: Double,
                                             idle: Bool, steadyWindows: inout Int) -> Int {
        if idle, maxFPS >= 60 {
            steadyWindows = 0
            return 30
        }
        guard maxFPS > 60 else {
            steadyWindows = 0
            return maxFPS
        }
        if sourceFPS > 38.0 {
            steadyWindows = 0
            return maxFPS
        }
        if sourceFPS > 1.0 && sourceFPS <= 34.0 {
            if current == 60 { return 60 }
            steadyWindows += 1
            if steadyWindows >= 3 { return 60 }
            return maxFPS
        }
        steadyWindows = 0
        return current == 30 ? maxFPS : current
    }

    nonisolated static func nextGameDisplayFPS(current: Int, maxFPS: Int, multiplier: Int,
                                             sourceFPS: Double, evenCadence: Bool, reliefActive: Bool,
                                             steadyWindows: inout Int, unevenWindows: inout Int) -> Int {
        guard maxFPS > 60, maxFPS % 60 == 0 else {
            steadyWindows = 0
            unevenWindows = 0
            return maxFPS
        }
        switch multiplier {
        case 2:
            guard sourceFPS <= 38.0 else {
                steadyWindows = 0
                unevenWindows = 0
                return maxFPS
            }
            if current == 60 {
                if evenCadence {
                    unevenWindows = 0
                    return 60
                }
                steadyWindows = 0
                unevenWindows += 1
                if unevenWindows < 2 { return 60 }
                unevenWindows = 0
                return maxFPS
            }
            unevenWindows = 0
            guard evenCadence else {
                steadyWindows = 0
                return maxFPS
            }
            if sourceFPS > 1.0 && sourceFPS <= 33.5 {
                steadyWindows += 1
                if steadyWindows >= 3 { return 60 }
                return maxFPS
            }
            steadyWindows = 0
            return current
        case 0:
            steadyWindows = 0
            unevenWindows = 0
            // Prevent Auto mode from blasting 120 warps/sec and starving a heavy game that has
            // already fallen below 24 fps under GPU contention.
            if reliefActive && sourceFPS > 1.0 && sourceFPS < 24.0 {
                return 60
            }
            if current == 60 && (reliefActive || (sourceFPS > 1.0 && sourceFPS < 28.0)) {
                return 60
            }
            return maxFPS
        default:
            steadyWindows = 0
            unevenWindows = 0
            return maxFPS
        }
    }

    private func updateCaptureFPS(sourceFPS: Double, baseInterval: Double) {
        if !options.content.steadyPacing {
            let next = Self.nextGameCaptureFPS(current: effectiveCaptureFPS, maxFPS: maxFPS,
                                               sourceFPS: sourceFPS, idle: displayLinkIdle,
                                               steadyWindows: &steadyCaptureWindows)
            setCaptureFPS(next)
            return
        }
        let ratio = 60.0 * baseInterval
        let nearInteger = ratio >= 1.85 && abs(ratio - ratio.rounded()) < 0.06
        if !nearInteger || sourceFPS > 34.0 {
            steadyCaptureWindows = 0
            setCaptureFPS(maxFPS)
        } else if effectiveCaptureFPS == maxFPS {
            if baseInterval >= 1.0 / 32.0, sourceFPS > 1.0, sourceFPS <= 32.5 {
                steadyCaptureWindows += 1
                if steadyCaptureWindows >= 3 { setCaptureFPS(60) }
            } else {
                steadyCaptureWindows = 0
            }
        }
    }

    private func setDisplayFPS(_ fps: Int) {
        guard effectiveDisplayFPS != fps else { return }
        effectiveDisplayFPS = fps
        resetPacer()
        updateDisplayLinkRate()
    }

    private func updateDisplayFPS(sourceFPS: Double, baseInterval: Double) {
        let ratio = 60.0 * baseInterval
        let ticksPerSourceFrame = ratio.rounded()
        let nearInteger60 = ratio >= 0.94 && abs(ratio - ticksPerSourceFrame) < 0.06
        switch options.multiplier {
        case 1:
            var steady = nearInteger60
            if steady, !options.content.steadyPacing {
                // A game can vary its frame rate while all frame timestamps stay on the display grid.
                let times = store.displayTimes()
                steady = times.count >= 4 && zip(times, times.dropFirst()).allSatisfy {
                    abs(60.0 * ($1 - $0) - ticksPerSourceFrame) < 0.06
                }
            }
            if !steady || sourceFPS > 62.0 {
                steadyDisplayWindows = 0
                setDisplayFPS(maxFPS)
            } else if effectiveDisplayFPS == maxFPS {
                if sourceFPS > 1.0, sourceFPS <= 60.5 {
                    steadyDisplayWindows += 1
                    if steadyDisplayWindows >= 3 { setDisplayFPS(60) }
                } else {
                    steadyDisplayWindows = 0
                }
            }
        case 0 where !options.content.steadyPacing, 2:
            // Each source interval needs an even number of 60 Hz ticks for equally spaced 2× phases.
            // Check every recent gap so 3:2 pulldown (2/3 ticks) or odd duplicate skips stay at maxFPS.
            var evenCadence = false
            if options.multiplier == 2, nearInteger60, ticksPerSourceFrame.truncatingRemainder(dividingBy: 2) == 0 {
                let times = store.all().map(\.displayTime)
                evenCadence = times.count >= 4 && zip(times, times.dropFirst()).allSatisfy {
                    let ticks = 60.0 * ($1 - $0)
                    let rounded = ticks.rounded()
                    return rounded >= 2 && abs(ticks - rounded) < 0.06 && Int(rounded) % 2 == 0
                }
            }
            if options.content.steadyPacing {
                setDisplayFPS(effectiveCaptureFPS == 60 && sourceFPS <= 32.5 && evenCadence ? 60 : maxFPS)
            } else {
                let next = Self.nextGameDisplayFPS(current: effectiveDisplayFPS, maxFPS: maxFPS,
                                                   multiplier: options.multiplier, sourceFPS: sourceFPS,
                                                   evenCadence: evenCadence, reliefActive: gpuRelief.isActive,
                                                   steadyWindows: &steadyDisplayWindows,
                                                   unevenWindows: &unevenDisplayWindows)
                setDisplayFPS(next)
            }
        default:
            setDisplayFPS(maxFPS)
        }
    }

    // MARK: HUD

    private func updateHUD() {
        var s = stats.roll()
        hasSeenFrame = hasSeenFrame || s.sourceFPS > 0
        if options.content == .games, !pipelinePaused, s.sourceFPS > 0 {
            let relief = gpuRelief.update(drawableWaitMs: s.drawableWaitMs, drawableMisses: s.drawableMisses,
                                          flowMs: s.flowMs, captureLatencyMs: s.captureLatencyMs,
                                          sourceFPS: s.sourceFPS, maxFPS: maxFPS)
            capture?.setGPUContentionRelief(relief)
        }
        if !pipelinePaused, maxFPS > 60 || options.content == .games {
            let baseInterval = store.cadence().baseInterval
            updateCaptureFPS(sourceFPS: s.sourceFPS, baseInterval: baseInterval)
            if maxFPS > 60, maxFPS % 60 == 0 {
                updateDisplayFPS(sourceFPS: s.sourceFPS, baseInterval: baseInterval)
            }
        }
        s.delayMs = options.multiplier == 1 ? 0 : pacer.delay * 1000
        onStats?(s)

        let summary = statsSummary(s)
        latestHUD = (s, summary, detailedHUDTiming(s))
        if options.logStats {
            print(statsLine(s, summary: summary)); fflush(stdout)
        }
        if hudVisible { renderHUD() }
    }

    private func statsSummary(_ s: Stats.Snapshot) -> String {
        String(format: "src %5.1f fps (raw %5.1f) │ out %5.1f │ gen %5.1f │ hold %4.1f │ glass %5.1f ms │ arrive %4.1f ms",
               s.sourceFPS, s.deliveredFPS, s.presentFPS, s.generatedFPS, s.heldFPS, s.glassLatencyMs, s.captureLatencyMs)
    }

    private func renderHUD() {
        guard let latestHUD else { return }
        hudWindow.setHUD(latestHUD.snapshot, hasSeenFrame: hasSeenFrame, style: hudStyle, passthrough: options.multiplier == 1,
                         engine: engine, summary: latestHUD.summary, details: latestHUD.details)
    }

    private func delayTiming(_ s: Stats.Snapshot, format: String) -> String {
        String(format: format, s.delayMs, pacer.intervalPart * 1000, pacer.readyPart * 1000,
               pacer.leadPart * 1000, pacer.jitterMargin * 1000,
               (pacer.delay - pacer.intervalPart - pacer.readyPart - pacer.leadPart - pacer.jitterMargin) * 1000, phase)
    }

    private func detailedHUDTiming(_ s: Stats.Snapshot) -> String {
        var mode = "\(options.content.label)·\(options.modeName)·\(engine.label)\(engineNote)"
        if let throttle = s.powerThrottle { mode += " │ throttle \(throttle)" }
        if gpuRelief.isActive { mode += " · gpu relief" }
        let present = String(format: "present%+5.1f wait%5.1f miss%2d", s.presentOffsetMs, s.drawableWaitMs, s.drawableMisses)
        guard options.multiplier != 1 else { return "\(present) │ \(mode)" }

        var compute = String(format: "flow %5.2f", s.flowMs)
        if engine == .neural { compute += String(format: " │ model %5.1f/%3.0f%%", s.neuralMs, s.neuralCoverage * 100) }
        compute += String(format: " │ gate %.0f%%", s.gateFraction * 100)
        if !options.content.steadyPacing { compute += " · latch \(s.lateLatchSaves)" }
        if s.neuralDeadlineSkips > 0 { compute += " · skip \(s.neuralDeadlineSkips)" }
        let delay = delayTiming(s, format: "delay %5.1f [src%5.1f ready%5.1f lead%5.1f m%5.1f Δ%+5.1f] ms t%4.2f")
        return "\(compute) │ \(delay) │ \(present) │ \(mode)"
    }

    func statsLine(_ s: Stats.Snapshot, summary: String) -> String {
        let delay = delayTiming(s, format: "delay %.1f [src%.1f ready%.1f lead%.1f m%.1f Δ%+.1f] ms t%.2f")
        return Self.statsLine(s, summary: summary, options: options, engine: engine,
                              engineNote: engineNote, delayBreakdown: delay)
    }

    static func statsLine(_ s: Stats.Snapshot, summary: String, options: Options, engine: Engine,
                          engineNote: String, delayBreakdown: String) -> String {
        var line = " \(summary)"
        if options.multiplier != 1 {
            line += String(format: " │ flow %4.2f ms", s.flowMs)
            if engine == .neural { line += String(format: " │ model %4.1f ms %3.0f%%", s.neuralMs, s.neuralCoverage * 100) }
            line += " │ \(delayBreakdown)"
            line += String(format: " present%+.1f ms wait%.1f miss%d", s.presentOffsetMs, s.drawableWaitMs, s.drawableMisses)
        }
        line += " │ \(options.content.label) · \(options.modeName) · \(engine.label)\(engineNote) "
        return line
    }
}
