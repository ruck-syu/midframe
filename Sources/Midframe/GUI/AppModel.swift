import AppKit
import ScreenCaptureKit
import SwiftUI

/// State behind the settings window and menu bar item. Settings persist in UserDefaults.
@MainActor
final class AppModel: ObservableObject {
    enum TargetKind: String, CaseIterable, Identifiable {
        case app, display
        var id: String { rawValue }
    }

    enum Mode: Int, CaseIterable, Identifiable {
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
        var id: String { key }
        var onCurrentDesktop: Bool { windows.contains { $0.onScreen } }
        var icon: NSImage? { NSRunningApplication(processIdentifier: pid)?.icon }
    }

    struct TargetDisplay: Identifiable, Hashable {
        let displayID: CGDirectDisplayID
        let name: String
        let size: CGSize
        let hz: Int
        var id: CGDirectDisplayID { displayID }
    }

    private let defaults = UserDefaults.standard

    @Published var targetKind: TargetKind { didSet { defaults.set(targetKind.rawValue, forKey: "targetKind") } }
    @Published var selectedApp: String {
        didSet {
            defaults.set(selectedApp, forKey: "selectedApp")
            if oldValue != selectedApp { selectedWindow = 0 }
        }
    }
    /// A specific window of the selected app, or 0 for "best window" (not persisted: ids change).
    @Published var selectedWindow: CGWindowID = 0
    @Published var selectedDisplay: CGDirectDisplayID {
        didSet { defaults.set(Int(selectedDisplay), forKey: "selectedDisplay") }
    }
    @Published var mode: Mode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            if running && oldValue != mode { Task { await restart() } }
        }
    }
    @Published var content: ContentType {
        didSet {
            defaults.set(content.rawValue, forKey: "content")
            if running && oldValue != content { Task { await restart() } }
        }
    }
    @Published var engine: Engine {
        didSet {
            defaults.set(engine.rawValue, forKey: "engine")
            if running && oldValue != engine { Task { await restart() } }
        }
    }
    @Published var halfResolution: Bool {
        didSet {
            defaults.set(halfResolution, forKey: "halfResolution")
            if running && oldValue != halfResolution { Task { await restart() } }
        }
    }
    @Published var showHUD: Bool {
        didSet { defaults.set(showHUD, forKey: "showHUD"); session?.setHUDVisible(showHUD) }
    }
    @Published var showFlow: Bool {
        didSet { defaults.set(showFlow, forKey: "showFlow"); session?.setDebugFlow(showFlow) }
    }

    @Published private(set) var apps: [TargetApp] = []
    @Published private(set) var displays: [TargetDisplay] = []
    @Published private(set) var running = false {
        didSet {
            if oldValue && !running && settingsVisible {
                Task {
                    guard settingsVisible else { return }
                    await refreshTargets()
                }
            }
        }
    }
    @Published var settingsVisible = false {
        didSet {
            if !oldValue && settingsVisible { Task { await refreshTargets() } }
        }
    }
    @Published private(set) var busy = false
    @Published private(set) var status = "Idle"
    @Published private(set) var stats: Stats.Snapshot?
    @Published private(set) var needsPermission = false

    private var session: Session?

    init() {
        targetKind = TargetKind(rawValue: defaults.string(forKey: "targetKind") ?? "") ?? .app
        selectedApp = defaults.string(forKey: "selectedApp") ?? ""
        selectedDisplay = CGDirectDisplayID(defaults.integer(forKey: "selectedDisplay"))
        mode = Mode(rawValue: defaults.object(forKey: "mode") as? Int ?? 0) ?? .auto
        content = ContentType(rawValue: defaults.string(forKey: "content") ?? "") ?? .games
        engine = Engine(rawValue: defaults.string(forKey: "engine") ?? "") ?? .neural
        showHUD = defaults.object(forKey: "showHUD") as? Bool ?? true
        halfResolution = defaults.bool(forKey: "halfResolution")
        showFlow = defaults.bool(forKey: "showFlow")
        // Refresh rates and arrangement shown in the display list change with System Settings.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { Task { await self?.refreshTargets() } }
        }
    }

    var canStart: Bool {
        !busy && !needsPermission && (targetKind == .display ? !displays.isEmpty : !selectedApp.isEmpty)
    }

    // MARK: Target lists

    func refreshTargets() async {
        // Check silently first. Calling ScreenCaptureKit without permission makes macOS show its
        // prompt again on every launch; only ask when the user clicks the button.
        guard CGPreflightScreenCaptureAccess() else {
            needsPermission = true
            status = "Screen Recording permission is required"
            return
        }
        do {
            let content = try await Targeting.content(onScreenOnly: false)
            needsPermission = false

            // One entry per app, with its candidate windows (on any desktop).
            var byApp: [String: (app: SCRunningApplication, windows: [SCWindow])] = [:]
            for w in Targeting.candidateWindows(content) {
                guard let a = w.owningApplication else { continue }
                byApp[Targeting.appKey(a), default: (a, [])].windows.append(w)
            }
            apps = byApp.map { key, v in
                let wins = v.windows
                    .sorted { ($0.isOnScreen ? 0 : 1, -$0.frame.width * $0.frame.height) < ($1.isOnScreen ? 0 : 1, -$1.frame.width * $1.frame.height) }
                    .map { TargetWindow(windowID: $0.windowID, title: $0.title ?? "", size: $0.frame.size, onScreen: $0.isOnScreen) }
                return TargetApp(key: key, name: Targeting.appName(v.app), pid: v.app.processID, windows: wins)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if selectedApp.isEmpty { selectedApp = apps.first(where: \.onCurrentDesktop)?.key ?? apps.first?.key ?? "" }
            if selectedWindow != 0, !(apps.first { $0.key == selectedApp }?.windows.contains { $0.windowID == selectedWindow } ?? false) {
                selectedWindow = 0
            }

            displays = content.displays.map { d in
                let screen = Targeting.screen(for: d)
                return TargetDisplay(displayID: d.displayID, name: screen?.localizedName ?? "Display \(d.displayID)",
                                     size: CGSize(width: d.width, height: d.height),
                                     hz: screen?.maximumFramesPerSecond ?? 60)
            }
            if !displays.contains(where: { $0.displayID == selectedDisplay }) {
                selectedDisplay = displays.first?.displayID ?? 0
            }
        } catch {
            needsPermission = true
            status = "Screen Recording permission is required"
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

    func toggle() async {
        if running { await stop() } else { await start() }
    }

    func start() async {
        guard !running, !busy else { return }
        busy = true
        defer { busy = false }
        await refreshTargets()
        guard !needsPermission else { return }

        let spec: TargetSpec
        switch targetKind {
        case .app:
            guard !selectedApp.isEmpty else { status = "Choose an app first"; return }
            spec = selectedWindow != 0 ? .window(selectedWindow) : .app(selectedApp)
        case .display:
            spec = .displayID(selectedDisplay)
        }

        var options = Options()
        options.multiplier = mode.rawValue
        options.showHUD = showHUD
        options.debugFlow = showFlow
        options.content = content
        options.engine = engine
        // Games always run at native resolution.
        options.renderScale = (halfResolution && content != .games) ? 0.5 : 1.0

        do {
            let target = try await Targeting.resolve(spec)
            let s = try Session(target: target, options: options)
            s.onStats = { [weak self] snap in self?.stats = snap }
            s.onEnded = { [weak self] reason in
                guard let self else { return }
                self.session = nil
                self.running = false
                self.stats = nil
                self.status = reason ?? "Stopped"
            }
            try await s.start()
            session = s
            running = true
            status = "Running on \(s.targetDescription) · \(content.label) · \(mode.label) · \(engine.label)"
        } catch let e as FGError where e.isPermission {
            needsPermission = true
            status = "Screen Recording permission is required"
        } catch {
            status = (error as? FGError)?.description.components(separatedBy: ";").first
                ?? error.localizedDescription
        }
    }

    func stop() async {
        guard let s = session else { return }
        session = nil
        await s.stop()
        running = false
        stats = nil
        status = "Stopped"
    }

    private func restart() async {
        await stop()
        await start()
    }
}
