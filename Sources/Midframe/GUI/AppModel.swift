import AppKit
import ScreenCaptureKit
import SwiftUI

extension ContentType: Codable {}
extension Engine: Codable {}

struct AppProfile: Codable, Equatable {
    var content: ContentType
    var mode: AppModel.Mode
    var engine: Engine
    var halfResolution: Bool
}

private struct LossyAppProfile: Decodable {
    let profile: AppProfile?

    init(from decoder: Decoder) {
        profile = try? AppProfile(from: decoder)
    }
}

@MainActor
final class TelemetryModel: ObservableObject {
    @Published fileprivate(set) var stats: Stats.Snapshot?
    @Published fileprivate(set) var recentOutputFPS: [Double] = []
    @Published fileprivate(set) var recentSourceFPS: [Double] = []
    @Published fileprivate(set) var copiedAudioDelay = false
}

/// State behind the settings window and menu bar item. Settings persist in UserDefaults.
@MainActor
final class AppModel: ObservableObject {
    enum TargetKind: String, CaseIterable, Identifiable {
        case app, display
        var id: String { rawValue }
    }

    enum StatusKind { case idle, starting, running, permission, error }

    enum Mode: Int, CaseIterable, Codable, Identifiable {
        case off = 1, x2 = 2, x3 = 3, auto = 0
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .off: return "Off (1×)"
            case .x2: return "2×"
            case .x3: return "3×"
            case .auto: return "Auto"
            }
        }
    }

    struct TargetWindow: Identifiable, Hashable {
        let windowID: CGWindowID
        let title: String
        let size: CGSize
        let onScreen: Bool
        var id: CGWindowID { windowID }
    }

    struct TargetApp: Identifiable, Hashable {
        /// Bundle id, or "name:<app name>" for processes without one (mpv, Wine games).
        let key: String
        let name: String
        let pid: pid_t
        let windows: [TargetWindow]
        let icon: NSImage?
        var id: String { key }
        var onCurrentDesktop: Bool { windows.contains { $0.onScreen } }
    }

    struct TargetDisplay: Identifiable, Hashable {
        let displayID: CGDirectDisplayID
        let name: String
        let size: CGSize
        let hz: Int
        var id: CGDirectDisplayID { displayID }
    }

    private let defaults = UserDefaults.standard
    private var defaultProfile: AppProfile
    private var appProfiles: [String: AppProfile]
    private var applyingProfile = false
    private var restartScheduled = false
    private var pendingRestart = false
    private var sessionGeneration: UInt64 = 0
    private var sessionOperations = 0
    private var runningProfileKey: String?
    private var runningTarget: TargetSpec?
    private var latestStats: Stats.Snapshot?
    private var fpsHistory: [(source: Double, output: Double)] = []
    private var lastTelemetryPublish: ContinuousClock.Instant?
    private var copyFeedbackTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var isRefreshingTargets = false
    private var targetRefreshWaiters: [CheckedContinuation<Void, Never>] = []

    @Published var targetKind: TargetKind {
        didSet {
            guard oldValue != targetKind else { return }
            defaults.set(targetKind.rawValue, forKey: "targetKind")
            loadCurrentProfile()
        }
    }
    @Published var selectedApp: String {
        didSet {
            guard oldValue != selectedApp else { return }
            defaults.set(selectedApp, forKey: "selectedApp")
            selectedWindow = 0
            if targetKind == .app { loadCurrentProfile() }
        }
    }
    /// A specific window of the selected app, or 0 for "best window" (not persisted: ids change).
    @Published var selectedWindow: CGWindowID = 0
    @Published var selectedDisplay: CGDirectDisplayID {
        didSet {
            guard oldValue != selectedDisplay else { return }
            defaults.set(Int(selectedDisplay), forKey: "selectedDisplay")
            if targetKind == .display { loadCurrentProfile() }
        }
    }
    @Published var mode: Mode {
        didSet { if oldValue != mode { profileSettingsDidChange() } }
    }
    @Published var content: ContentType {
        didSet { if oldValue != content { profileSettingsDidChange() } }
    }
    @Published var engine: Engine {
        didSet { if oldValue != engine { profileSettingsDidChange() } }
    }
    @Published var halfResolution: Bool {
        didSet { if oldValue != halfResolution { profileSettingsDidChange() } }
    }
    @Published var perAppProfilesEnabled: Bool {
        didSet {
            guard oldValue != perAppProfilesEnabled else { return }
            defaults.set(perAppProfilesEnabled, forKey: "perAppProfilesEnabled")
            loadCurrentProfile()
        }
    }
    @Published private(set) var hasSavedProfileForCurrentTarget = false
    @Published var showHUD: Bool {
        didSet { defaults.set(showHUD, forKey: "showHUD"); session?.setHUDVisible(showHUD) }
    }
    @Published var hudStyle: HUDStyle {
        didSet {
            defaults.set(hudStyle.rawValue, forKey: "hudStyle")
            session?.setHUDStyle(hudStyle)
        }
    }
    @Published var hudCorner: HUDCorner {
        didSet {
            defaults.set(hudCorner.rawValue, forKey: "hudCorner")
            session?.setHUDCorner(hudCorner)
        }
    }
    @Published var showFlow: Bool {
        didSet { defaults.set(showFlow, forKey: "showFlow"); session?.setDebugFlow(showFlow) }
    }
    @Published private(set) var startStopShortcut: KeyShortcut {
        didSet { defaults.set(try? JSONEncoder().encode(startStopShortcut), forKey: "startStopShortcut") }
    }
    @Published private(set) var toggleHUDShortcut: KeyShortcut? {
        // JSON null records that the user cleared the shortcut.
        didSet { defaults.set(try? JSONEncoder().encode(toggleHUDShortcut), forKey: "toggleHUDShortcut") }
    }
    @Published var hotkeyWarning: String?
    @Published var shortcutConflictMessage: String?
    @Published var isRecordingShortcut = false {
        didSet {
            if !isRecordingShortcut { shortcutConflictMessage = nil }
        }
    }
    let telemetry = TelemetryModel()

    @Published private(set) var apps: [TargetApp] = []
    @Published private(set) var displays: [TargetDisplay] = []
    @Published private(set) var running = false {
        didSet { updateTargetPolling() }
    }
    var settingsVisible = false {
        didSet {
            if !oldValue && settingsVisible { publishTelemetry(immediately: true) }
            updateTargetPolling()
        }
    }
    var popoverVisible = false {
        didSet {
            if !oldValue && popoverVisible { publishTelemetry(immediately: true) }
            updateTargetPolling()
        }
    }
    @Published private(set) var busy = false
    @Published private(set) var status = "Idle"
    @Published private(set) var statusKind: StatusKind = .idle
    @Published private(set) var needsPermission = false

    private var session: Session?

    init() {
        targetKind = TargetKind(rawValue: defaults.string(forKey: "targetKind") ?? "") ?? .app
        selectedApp = defaults.string(forKey: "selectedApp") ?? ""
        selectedDisplay = CGDirectDisplayID(defaults.integer(forKey: "selectedDisplay"))
        let defaultProfile = AppProfile(
            content: ContentType(rawValue: defaults.string(forKey: "content") ?? "") ?? .games,
            mode: Mode(rawValue: defaults.integer(forKey: "mode")) ?? .auto,
            engine: Engine(rawValue: defaults.string(forKey: "engine") ?? "") ?? .neural,
            halfResolution: defaults.bool(forKey: "halfResolution")
        )
        self.defaultProfile = defaultProfile
        mode = defaultProfile.mode
        content = defaultProfile.content
        engine = defaultProfile.engine
        halfResolution = defaultProfile.halfResolution

        let decoder = JSONDecoder()
        appProfiles = defaults.data(forKey: "appProfiles")
            .flatMap { try? decoder.decode([String: LossyAppProfile].self, from: $0) }?
            .compactMapValues(\.profile) ?? [:]
        perAppProfilesEnabled = defaults.object(forKey: "perAppProfilesEnabled") as? Bool ?? true
        startStopShortcut = defaults.data(forKey: "startStopShortcut")
            .flatMap { try? decoder.decode(KeyShortcut.self, from: $0) } ?? .defaultStartStop
        if let shortcutData = defaults.data(forKey: "toggleHUDShortcut") {
            do {
                toggleHUDShortcut = try decoder.decode(KeyShortcut?.self, from: shortcutData)
            } catch {
                toggleHUDShortcut = .defaultToggleHUD
            }
        } else {
            toggleHUDShortcut = .defaultToggleHUD
        }

        showHUD = defaults.object(forKey: "showHUD") as? Bool ?? true
        hudStyle = HUDStyle(rawValue: defaults.string(forKey: "hudStyle") ?? "") ?? .compact
        hudCorner = HUDCorner(rawValue: defaults.string(forKey: "hudCorner") ?? "") ?? .topLeft
        showFlow = defaults.bool(forKey: "showFlow")
        if startStopShortcut == toggleHUDShortcut {
            toggleHUDShortcut = nil
            defaults.set(try? JSONEncoder().encode(toggleHUDShortcut), forKey: "toggleHUDShortcut")
        }
        loadCurrentProfile()

        // Refresh rates and arrangement shown in the display list change with System Settings.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = Task { await self?.refreshTargets() }
            }
        }
    }

    var canStart: Bool {
        !busy && !needsPermission && (targetKind == .display ? !displays.isEmpty : !selectedApp.isEmpty)
    }

    // MARK: Profiles

    var currentProfileKey: String? {
        switch targetKind {
        case .app: return selectedApp.isEmpty ? nil : selectedApp
        case .display:
            guard selectedDisplay != 0 else { return nil }
            let vendor = CGDisplayVendorNumber(selectedDisplay)
            let model = CGDisplayModelNumber(selectedDisplay)
            let serial = CGDisplaySerialNumber(selectedDisplay)
            return vendor != 0 && model != 0
                ? "display:\(vendor)-\(model)-\(serial)"
                : "display:\(selectedDisplay)"
        }
    }

    private var currentProfile: AppProfile {
        AppProfile(content: content, mode: mode, engine: engine, halfResolution: halfResolution)
    }

    func resetCurrentProfile() {
        guard perAppProfilesEnabled, let key = currentProfileKey,
              appProfiles.removeValue(forKey: key) != nil else { return }
        saveProfiles()
        loadCurrentProfile()
    }

    private func saveProfiles() {
        defaults.set(try? JSONEncoder().encode(appProfiles), forKey: "appProfiles")
    }

    private func loadCurrentProfile() {
        let key = currentProfileKey
        if targetKind == .display, let key {
            let legacyKey = "display:\(selectedDisplay)"
            if key != legacyKey, let legacyProfile = appProfiles.removeValue(forKey: legacyKey) {
                if appProfiles[key] == nil { appProfiles[key] = legacyProfile }
                saveProfiles()
            }
        }
        let savedProfile = key.flatMap { appProfiles[$0] }
        hasSavedProfileForCurrentTarget = perAppProfilesEnabled && savedProfile != nil
        guard runningTarget == nil || key == runningProfileKey else { return }
        let profile = (perAppProfilesEnabled ? savedProfile : nil) ?? defaultProfile
        guard profile != currentProfile else { return }

        applyingProfile = true
        if content != profile.content { content = profile.content }
        if mode != profile.mode { mode = profile.mode }
        if engine != profile.engine { engine = profile.engine }
        if halfResolution != profile.halfResolution { halfResolution = profile.halfResolution }
        applyingProfile = false
        if running && key == runningProfileKey {
            scheduleRestart()
        } else if runningTarget != nil && busy {
            pendingRestart = true
        }
    }

    private func profileSettingsDidChange() {
        guard !applyingProfile else { return }
        let profile = currentProfile
        let key = runningTarget == nil ? currentProfileKey : runningProfileKey
        if perAppProfilesEnabled, let key {
            appProfiles[key] = profile
            saveProfiles()
        }
        hasSavedProfileForCurrentTarget = perAppProfilesEnabled && currentProfileKey.flatMap { appProfiles[$0] } != nil
        defaultProfile = profile
        defaults.set(profile.content.rawValue, forKey: "content")
        defaults.set(profile.mode.rawValue, forKey: "mode")
        defaults.set(profile.engine.rawValue, forKey: "engine")
        defaults.set(profile.halfResolution, forKey: "halfResolution")
        scheduleRestart()
    }

    // MARK: HUD and shortcuts

    func toggleHUD() { showHUD.toggle() }

    @discardableResult
    func setStartStopShortcut(_ shortcut: KeyShortcut) -> Bool {
        guard shortcut != toggleHUDShortcut else {
            shortcutConflictMessage = "That shortcut is already assigned to Toggle HUD."
            return false
        }
        shortcutConflictMessage = nil
        if startStopShortcut != shortcut { startStopShortcut = shortcut }
        return true
    }

    @discardableResult
    func setToggleHUDShortcut(_ shortcut: KeyShortcut?) -> Bool {
        guard shortcut != startStopShortcut else {
            shortcutConflictMessage = "That shortcut is already assigned to Start / Stop."
            return false
        }
        shortcutConflictMessage = nil
        if toggleHUDShortcut != shortcut { toggleHUDShortcut = shortcut }
        return true
    }

    func resetShortcuts() {
        hotkeyWarning = nil
        if toggleHUDShortcut == .defaultStartStop { toggleHUDShortcut = nil }
        setStartStopShortcut(.defaultStartStop)
        setToggleHUDShortcut(.defaultToggleHUD)
    }

    func copyAudioDelay() {
        guard let delay = telemetry.stats?.delayMs ?? latestStats?.delayMs, delay.isFinite else { return }
        let formattedDelay = String(format: "%.0f", delay)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(formattedDelay == "-0" ? "0" : formattedDelay,
                                   forType: .string) else { return }

        copyFeedbackTask?.cancel()
        telemetry.copiedAudioDelay = true
        copyFeedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.telemetry.copiedAudioDelay = false
        }
    }

    // MARK: Target lists

    var shouldPollTargets: Bool { (settingsVisible || popoverVisible) && !running }
    var currentTargetApp: TargetApp? { apps.first { $0.key == selectedApp } }
    var currentTargetDisplay: TargetDisplay? { displays.first { $0.displayID == selectedDisplay } }

    private func updateTargetPolling() {
        guard shouldPollTargets else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled, self?.shouldPollTargets == true {
                await self?.refreshTargets()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func refreshTargets() async {
        if isRefreshingTargets {
            // Start can share a poll in progress and still wait for fresh targets.
            await withCheckedContinuation { targetRefreshWaiters.append($0) }
            return
        }
        isRefreshingTargets = true
        defer {
            isRefreshingTargets = false
            let waiters = targetRefreshWaiters
            targetRefreshWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        // Check silently first. Calling ScreenCaptureKit without permission makes macOS show its
        // prompt again on every launch; only ask when the user clicks the button.
        guard CGPreflightScreenCaptureAccess() else {
            reportPermissionRequired()
            return
        }
        do {
            let content = try await Targeting.content(onScreenOnly: false)
            if needsPermission { needsPermission = false }
            if statusKind == .permission {
                if running {
                    updateStatus(.running, "Running")
                } else if busy {
                    updateStatus(.starting, "Starting…")
                } else {
                    updateStatus(.idle, "Idle")
                }
            }

            // One entry per app, with its candidate windows (on any desktop).
            var byApp: [String: (app: SCRunningApplication, windows: [SCWindow])] = [:]
            for w in Targeting.candidateWindows(content) {
                guard let a = w.owningApplication else { continue }
                byApp[Targeting.appKey(a), default: (a, [])].windows.append(w)
            }
            let previousApps = Dictionary(uniqueKeysWithValues: apps.map { ($0.key, $0) })
            let newApps = byApp.map { key, v in
                let wins = v.windows
                    .sorted {
                        ($0.isOnScreen ? 0 : 1, -$0.frame.width * $0.frame.height, $0.windowID)
                            < ($1.isOnScreen ? 0 : 1, -$1.frame.width * $1.frame.height, $1.windowID)
                    }
                    .map { TargetWindow(windowID: $0.windowID, title: $0.title ?? "", size: $0.frame.size, onScreen: $0.isOnScreen) }
                let pid = v.app.processID
                let icon: NSImage?
                if let previous = previousApps[key], previous.pid == pid {
                    icon = previous.icon
                } else {
                    icon = NSRunningApplication(processIdentifier: pid)?.icon?.copy() as? NSImage
                    icon?.size = NSSize(width: 16, height: 16)
                }
                return TargetApp(key: key, name: Targeting.appName(v.app), pid: pid, windows: wins, icon: icon)
            }
            .sorted {
                let order = $0.name.localizedCaseInsensitiveCompare($1.name)
                return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
            }
            if newApps != apps { apps = newApps }
            if selectedApp.isEmpty { selectedApp = apps.first(where: \.onCurrentDesktop)?.key ?? apps.first?.key ?? "" }
            if selectedWindow != 0, !(currentTargetApp?.windows.contains { $0.windowID == selectedWindow } ?? false) {
                selectedWindow = 0
            }

            let newDisplays = content.displays.map { d in
                let screen = Targeting.screen(for: d)
                return TargetDisplay(displayID: d.displayID, name: screen?.localizedName ?? "Display \(d.displayID)",
                                     size: CGSize(width: d.width, height: d.height),
                                     hz: screen?.maximumFramesPerSecond ?? 60)
            }
            if newDisplays != displays { displays = newDisplays }
            if currentTargetDisplay == nil {
                selectedDisplay = displays.first?.displayID ?? 0
            }
        } catch {
            reportPermissionRequired()
        }
    }

    func requestPermission() {
        // First time: registers Midframe and shows the system prompt. If it was already answered,
        // macOS won't prompt again, so open the right System Settings pane instead.
        if !CGRequestScreenCaptureAccess() {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: Session control

    private func updateStatus(_ kind: StatusKind, _ message: String) {
        if statusKind != kind { statusKind = kind }
        if status != message { status = message }
    }

    private func reportPermissionRequired() {
        if !needsPermission { needsPermission = true }
        updateStatus(.permission, "Screen Recording permission is required")
    }

    func toggle() async {
        if running { await stop() } else { await start() }
    }

    func start() async {
        guard !running, !busy else { return }
        let generation = sessionGeneration
        pendingRestart = false
        beginSessionOperation()
        updateStatus(.starting, "Starting…")
        defer { finishStart(generation: generation) }
        await refreshTargets()
        guard generation == sessionGeneration, !needsPermission else { return }

        let spec: TargetSpec
        switch targetKind {
        case .app:
            guard !selectedApp.isEmpty else {
                updateStatus(.error, "Choose an app first")
                return
            }
            spec = selectedWindow != 0 ? .window(selectedWindow) : .app(selectedApp)
        case .display:
            spec = .displayID(selectedDisplay)
        }
        runningTarget = spec
        runningProfileKey = currentProfileKey
        await startSession(spec, generation: generation)
    }

    private func startSession(_ spec: TargetSpec, generation: UInt64) async {
        let profile = currentProfile
        var options = Options()
        options.multiplier = profile.mode.rawValue
        options.content = profile.content
        options.engine = profile.engine
        // Games always run at native resolution.
        options.renderScale = (profile.halfResolution && profile.content != .games) ? 0.5 : 1.0

        do {
            let target = try await Targeting.resolve(spec)
            guard generation == sessionGeneration else { return }
            if case .displayID(let expectedID) = spec,
               case .display(let display, _) = target, display.displayID != expectedID {
                throw FGError("The selected display is no longer available")
            }
            options.showHUD = showHUD
            options.hudStyle = hudStyle
            options.hudCorner = hudCorner
            options.debugFlow = showFlow
            let s = try Session(target: target, options: options)
            s.onStats = { [weak self, weak s] snap in
                guard let self, let s, self.session === s else { return }
                self.latestStats = snap
                self.fpsHistory.append((source: snap.sourceFPS, output: snap.outputFPS))
                if self.fpsHistory.count > 24 { self.fpsHistory.removeFirst(self.fpsHistory.count - 24) }
                self.publishTelemetry()
            }
            s.onEnded = { [weak self, weak s] reason in
                guard let self, let s, self.session === s else { return }
                self.session = nil
                self.sessionGeneration &+= 1
                self.pendingRestart = false
                self.finishSession(reason == nil ? .idle : .error, status: reason ?? "Stopped")
            }
            session = s
            do {
                try await s.start()
            } catch {
                if session === s { session = nil }
                throw error
            }
            guard generation == sessionGeneration, session === s else { return }
            running = true
            updateStatus(.running, "Running on \(s.targetDescription) · \(profile.content.label) · \(profile.mode.label) · \(profile.engine.label)")
        } catch {
            guard generation == sessionGeneration else { return }
            if let error = error as? FGError, error.isPermission {
                needsPermission = true
                finishSession(.permission, status: "Screen Recording permission is required")
            } else {
                finishSession(.error, status: (error as? FGError)?.description.components(separatedBy: ";").first
                              ?? error.localizedDescription)
            }
        }
    }

    func stop() async {
        sessionGeneration &+= 1
        pendingRestart = false
        guard busy || running || session != nil else { return }
        beginSessionOperation()
        defer { endSessionOperation() }
        finishSession(.idle, status: "Stopped")
        await stopSession()
    }

    private func stopSession() async {
        guard let s = session else { return }
        session = nil
        await s.stop()
    }

    private func finishSession(_ kind: StatusKind, status: String) {
        runningTarget = nil
        runningProfileKey = nil
        running = false
        clearTelemetry()
        updateStatus(kind, status)
        loadCurrentProfile()
    }

    private func clearTelemetry() {
        latestStats = nil
        fpsHistory.removeAll()
        lastTelemetryPublish = nil
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        if telemetry.stats != nil { telemetry.stats = nil }
        if !telemetry.recentOutputFPS.isEmpty { telemetry.recentOutputFPS = [] }
        if !telemetry.recentSourceFPS.isEmpty { telemetry.recentSourceFPS = [] }
        if telemetry.copiedAudioDelay { telemetry.copiedAudioDelay = false }
    }

    private func publishTelemetry(immediately: Bool = false) {
        guard settingsVisible || popoverVisible, let latestStats else { return }
        let now = ContinuousClock.now
        if !immediately, let lastTelemetryPublish,
           lastTelemetryPublish.duration(to: now) < .milliseconds(900) { return }
        lastTelemetryPublish = now
        telemetry.stats = latestStats
        telemetry.recentSourceFPS = fpsHistory.map(\.source)
        telemetry.recentOutputFPS = fpsHistory.map(\.output)
    }

    private func beginSessionOperation() {
        sessionOperations += 1
        if !busy { busy = true }
    }

    private func endSessionOperation() {
        sessionOperations -= 1
        if sessionOperations == 0 { busy = false }
    }

    private func finishStart(generation: UInt64) {
        endSessionOperation()
        guard generation == sessionGeneration, pendingRestart else { return }
        pendingRestart = false
        scheduleRestart()
    }

    private func scheduleRestart() {
        if busy || restartScheduled {
            pendingRestart = true
            return
        }
        guard running, session != nil, let target = runningTarget else { return }
        let generation = sessionGeneration
        restartScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.restartScheduled = false
            guard generation == self.sessionGeneration, self.running else { return }
            self.pendingRestart = false
            self.beginSessionOperation()
            defer { self.finishStart(generation: generation) }
            self.updateStatus(.starting, "Restarting…")
            self.clearTelemetry()
            await self.stopSession()
            guard generation == self.sessionGeneration else { return }
            await self.startSession(target, generation: generation)
        }
    }
}
