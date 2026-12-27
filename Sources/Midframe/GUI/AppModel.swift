import AppKit
import Darwin
import ScreenCaptureKit
import ServiceManagement
import SwiftUI

extension ContentType: Codable {}
extension Engine: Codable {}

enum RenderScale: String, CaseIterable, Codable, Identifiable {
    case native = "1.0"
    case quality = "0.75"
    case performance = "0.67"
    case half = "0.5"

    var id: String { rawValue }

    var factor: Double {
        switch self {
        case .native: 1.0
        case .quality: 0.75
        case .performance: 0.67
        case .half: 0.5
        }
    }

    var shortLabel: String { "\(Int((factor * 100).rounded()))%" }

    var label: String {
        let name = switch self {
        case .native: "Native"
        case .quality: "Quality"
        case .performance: "Performance"
        case .half: "Half"
        }
        return "\(name) (\(shortLabel))"
    }
}

struct AppProfile: Codable, Hashable {
    var content: ContentType
    var mode: AppModel.Mode
    var engine: Engine
    var halfResolution: Bool
    var renderScale: RenderScale? = nil
    var autoStart: Bool = false

    func effectiveRenderScale(isRetina: Bool) -> RenderScale {
        if let renderScale { return renderScale }
        if content == .games { return isRetina ? .quality : .native }
        return halfResolution ? .half : .native
    }
}

extension AppProfile {
    // Many targets share the same settings. Encode each distinct value once per
    // save, keeping the existing JSON dictionary and synchronous defaults write.
    static func encodeProfiles(_ profiles: [String: AppProfile]) throws -> Data {
        let encoder = JSONEncoder()
        var values: [AppProfile: [UInt8]] = [:]
        var json: [UInt8] = []
        json.reserveCapacity(profiles.count * 140)
        json.append(UInt8(ascii: "{"))
        for (key, profile) in profiles {
            if json.count > 1 { json.append(UInt8(ascii: ",")) }
            // JSON strings must escape control characters, quotes and backslashes.
            if key.utf8.allSatisfy({ $0 >= 0x20 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }) {
                json.append(UInt8(ascii: "\""))
                json.append(contentsOf: key.utf8)
                json.append(UInt8(ascii: "\""))
            } else {
                json.append(contentsOf: try encoder.encode(key))
            }
            json.append(UInt8(ascii: ":"))
            if let encoded = values[profile] {
                json.append(contentsOf: encoded)
            } else {
                let encoded = Array(try encoder.encode(profile))
                values[profile] = encoded
                json.append(contentsOf: encoded)
            }
        }
        json.append(UInt8(ascii: "}"))
        return Data(json)
    }

    static func decodeProfiles(_ data: Data) -> [String: AppProfile] {
        let decoder = JSONDecoder()
        if data.count >= 64 * 1024, let profiles = decodeCompactProfiles(data, decoder: decoder) {
            return profiles
        }
        return (try? decoder.decode([String: LossyAppProfile].self, from: data))?.compactMapValues(\.profile) ?? [:]
    }

    // The writer repeats identical flat objects. Decode each distinct byte sequence once
    // per load. Fall back to the full lossy decoder for other layouts or damaged rows.
    private static func decodeCompactProfiles(_ data: Data, decoder: JSONDecoder) -> [String: AppProfile]? {
        guard data.first == UInt8(ascii: "{"), data.last == UInt8(ascii: "}") else { return nil }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [String: AppProfile]? in
            // Escaped keys need the full decoder. Detect them before building a partial result.
            guard let base = bytes.baseAddress,
                  memchr(base, Int32(UInt8(ascii: "\\")), bytes.count) == nil else { return nil }
            var profiles: [String: AppProfile] = [:]
            profiles.reserveCapacity(data.count / 128)
            var values: [Data: AppProfile] = [:]
            let end = bytes.count - 1
            var i = 1
            while i < end {
                guard bytes[i] == UInt8(ascii: "\"") else { return nil }
                i += 1
                let start = i
                while i < end, bytes[i] != UInt8(ascii: "\"") {
                    guard bytes[i] >= 0x20 else { return nil }
                    i += 1
                }
                guard i + 3 < end, bytes[i + 1] == UInt8(ascii: ":"), bytes[i + 2] == UInt8(ascii: "{"),
                      bytes[i + 3] == UInt8(ascii: "\""),
                      let key = String(bytes: bytes[start..<i], encoding: .utf8) else { return nil }
                i += 2

                // A nested object or brace in a string cuts the value short. In that case
                // JSONDecoder rejects the incomplete object and we retry the whole input.
                guard let stop = memchr(base + i, Int32(UInt8(ascii: "}")), end - i) else { return nil }
                let close = base.distance(to: UnsafeRawPointer(stop))
                let row = data[(data.startIndex + i)...(data.startIndex + close)]
                let profile: AppProfile
                if let cached = values[row] {
                    profile = cached
                } else {
                    // The writer has at most 480 combinations today. Bound the cache for
                    // imported data with different field orders or additional properties.
                    guard values.count < 512,
                          let decoded = try? decoder.decode(AppProfile.self, from: row) else { return nil }
                    values[row] = decoded
                    profile = decoded
                }
                guard profiles.updateValue(profile, forKey: key) == nil else { return nil }
                i = close + 1
                if i == end { break }
                guard bytes[i] == UInt8(ascii: ","), i + 1 < end else { return nil }
                i += 1
            }
            return profiles
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decode(ContentType.self, forKey: .content)
        mode = try container.decode(AppModel.Mode.self, forKey: .mode)
        engine = try container.decode(Engine.self, forKey: .engine)
        halfResolution = try container.decode(Bool.self, forKey: .halfResolution)
        renderScale = try container.decodeIfPresent(RenderScale.self, forKey: .renderScale)
        autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
    }
}

private struct LossyAppProfile: Decodable {
    let profile: AppProfile?

    init(from decoder: Decoder) {
        profile = try? AppProfile(from: decoder)
    }
}

struct AutoStartPIDTracker {
    private var handledPIDs: Set<pid_t> = []

    func isEligible(_ pid: pid_t) -> Bool {
        pid > 0 && !handledPIDs.contains(pid)
    }

    mutating func record(_ pid: pid_t) {
        if pid > 0 { handledPIDs.insert(pid) }
    }

    mutating func remove(_ pid: pid_t) {
        handledPIDs.remove(pid)
    }

    mutating func prune(isAlive: (pid_t) -> Bool) {
        handledPIDs = handledPIDs.filter(isAlive)
    }

    func eligibleWindowOwners(in info: CFArray?) -> [pid_t: String] {
        // Keep the Core Graphics dictionaries intact. Bridging every field to Swift is
        // expensive on each poll, especially for owners we can skip after reading the PID.
        guard let windows = info as? [NSDictionary] else { return [:] }
        let ownPID = getpid()
        var owners: [pid_t: String] = [:]
        for window in windows {
            guard let owner = window.object(forKey: kCGWindowOwnerPID) as? NSNumber,
                  let pid = pid_t(exactly: owner), pid != ownPID, isEligible(pid), owners[pid] == nil,
                  let layer = window.object(forKey: kCGWindowLayer) as? NSNumber,
                  let level = Int(exactly: layer), level >= 0,
                  let bounds = window.object(forKey: kCGWindowBounds) as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 100, rect.height >= 100 else { continue }
            owners[pid] = window.object(forKey: kCGWindowOwnerName) as? String ?? ""
        }
        return owners
    }
}

@MainActor
final class TelemetryModel: ObservableObject {
    @Published fileprivate(set) var stats: Stats.Snapshot?
    @Published fileprivate(set) var recentOutputFPS: [Double] = []
    @Published fileprivate(set) var recentSourceFPS: [Double] = []
    @Published fileprivate(set) var copiedAudioDelay = false
}

/// State behind the settings window and menu bar item.
@MainActor
final class AppModel: ObservableObject {
    let updater = AppUpdater()
    @Published var settingsTab: SettingsView.Tab = .general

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
        let backingScaleFactor: CGFloat?
        var id: CGWindowID { windowID }
    }

    struct TargetApp: Identifiable, Hashable {
        /// Bundle id, or "name:<app name>" for processes without one (mpv, Wine games).
        let key: String
        let name: String
        let pid: pid_t
        let windows: [TargetWindow]
        let preferredWindowID: CGWindowID?
        let icon: NSImage?
        var id: String { key }
        var onCurrentDesktop: Bool { windows.contains { $0.onScreen } }
    }

    struct TargetDisplay: Identifiable, Hashable {
        let displayID: CGDirectDisplayID
        let name: String
        let size: CGSize
        let hz: Int
        let backingScaleFactor: CGFloat?
        var id: CGDirectDisplayID { displayID }
    }

    private static let autoStartAppsDefaultsKey = "midframe.autoStartApps"
    private static let keepANEWarmDefaultsKey = "midframe.keepANEWarm"
    private static let developerToolsDefaultsKey = "midframe.developerToolsEnabled"
    private static let dumpShortcutDefaultsKey = "midframe.shortcut.dump"
    private static let renderScaleDefaultsKey = "midframe.renderScale"
    static let defaultDumpDirectory: URL = {
        let files = FileManager.default
        let pictures = files.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("Midframe Dumps", isDirectory: true)
    }()

    private let defaults: UserDefaults
    private var defaultProfile: AppProfile
    private var appProfiles: [String: AppProfile]
    private var autoStartKeys: Set<String> {
        didSet { autoStartNeedsWindowsProgram = Self.needsWindowsProgram(in: autoStartKeys) }
    }
    private var autoStartNeedsWindowsProgram: Bool
    private var applyingProfile = false
    private var restartScheduled = false
    private var pendingRestart = false
    private var sessionGeneration: UInt64 = 0
    private var sessionOperations = 0
    private var runningProfileKey: String?
    private var runningTarget: TargetSpec?
    private var runningTargetPID: pid_t?
    private var sessionTargetIsRetina: Bool?
    private var latestStats: Stats.Snapshot?
    private var fpsHistory: [(source: Double, output: Double)] = []
    private var lastTelemetryPublish: ContinuousClock.Instant?
    private var copyFeedbackTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var screenParametersObserver: NSObjectProtocol?
    private var hasRequestedScreenCapture = false
    private var autoAttachObservers: [NSObjectProtocol] = []
    private var autoStartPollTimer: Timer?
    private var handledAutoStartPIDs = AutoStartPIDTracker()
    private var autoStartTask: Task<Void, Never>? {
        didSet { updateAutoStartPolling() }
    }
    private var isRefreshingTargets = false
    private var targetRefreshWaiters: [CheckedContinuation<[SCWindow], Never>] = []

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
    let engine: Engine = .neural
    @Published private var halfResolution: Bool
    @Published private var profileRenderScale: RenderScale?
    var renderScale: RenderScale {
        get { currentProfile.effectiveRenderScale(isRetina: isCurrentTargetRetina) }
        set {
            let usesHalfResolution = newValue == .half
            guard profileRenderScale != newValue || halfResolution != usesHalfResolution else { return }
            profileRenderScale = newValue
            halfResolution = usesHalfResolution
            profileSettingsDidChange()
        }
    }
    @Published var perAppProfilesEnabled: Bool {
        didSet {
            guard oldValue != perAppProfilesEnabled else { return }
            defaults.set(perAppProfilesEnabled, forKey: "perAppProfilesEnabled")
            loadCurrentProfile()
        }
    }
    @Published private(set) var hasSavedProfileForCurrentTarget = false
    @Published var autoStartForSelectedApp = false {
        didSet {
            guard targetKind == .app, !selectedApp.isEmpty else { return }
            guard autoStartKeys.contains(selectedApp) != autoStartForSelectedApp else { return }
            if autoStartForSelectedApp {
                autoStartKeys.insert(selectedApp)
                seedAutoStartPIDs(matching: [selectedApp])
            } else {
                autoStartKeys.remove(selectedApp)
                if autoStartKeys.isEmpty { cancelAutoStart() }
            }
            saveAutoStartKeys()
            updateAutoStartPolling()

            let savedProfile = appProfiles[selectedApp]
            guard savedProfile != nil || perAppProfilesEnabled else { return }
            var profile = savedProfile ?? defaultProfile
            profile.autoStart = autoStartForSelectedApp
            appProfiles[selectedApp] = profile
            saveProfiles()
            hasSavedProfileForCurrentTarget = perAppProfilesEnabled
        }
    }
    @Published private(set) var launchAtLogin = false
    @Published private(set) var launchAtLoginRequiresApproval = false
    @Published private(set) var launchAtLoginStatusNote: String?
    @Published var hdrMode: HDRMode = .auto {
        didSet {
            guard oldValue != hdrMode else { return }
            defaults.set(hdrMode.rawValue, forKey: "midframe.hdrMode")
            scheduleRestart()
        }
    }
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
    @Published var developerToolsEnabled: Bool = false {
        didSet {
            guard oldValue != developerToolsEnabled else { return }
            defaults.set(developerToolsEnabled, forKey: Self.developerToolsDefaultsKey)
            if !developerToolsEnabled && debugView != .off {
                debugView = .off
            }
        }
    }
    @Published var debugView: DebugView = .off {
        didSet {
            guard oldValue != debugView else { return }
            session?.setDebugView(debugView)
        }
    }
    @Published var keepANEWarm: Bool = false {
        didSet {
            guard oldValue != keepANEWarm else { return }
            defaults.set(keepANEWarm, forKey: Self.keepANEWarmDefaultsKey)
            session?.setKeepANEWarm(keepANEWarm)
        }
    }
    @Published private(set) var lastDumpURL: URL?
    @Published private(set) var dumpStatus: String?
    @Published private var isCapturingFrameDump = false
    var onOpenDumpInspector: ((URL?) -> Void)?
    @Published private(set) var startStopShortcut: KeyShortcut {
        didSet { defaults.set(try? JSONEncoder().encode(startStopShortcut), forKey: "startStopShortcut") }
    }
    @Published private(set) var toggleHUDShortcut: KeyShortcut? {
        // JSON null records that the user cleared the shortcut.
        didSet { defaults.set(try? JSONEncoder().encode(toggleHUDShortcut), forKey: "toggleHUDShortcut") }
    }
    @Published private(set) var dumpShortcut: KeyShortcut? {
        didSet {
            defaults.set(dumpShortcut.flatMap { try? JSONEncoder().encode($0) },
                         forKey: Self.dumpShortcutDefaultsKey)
        }
    }
    @Published var hotkeyWarning: String?
    @Published var shortcutConflictMessage: String?
    @Published var isRecordingShortcut = false {
        didSet {
            if isRecordingShortcut {
                cancelAutoStart()
            } else {
                shortcutConflictMessage = nil
                updateAutoStartPolling()
            }
        }
    }
    let telemetry = TelemetryModel()

    @Published private(set) var apps: [TargetApp] = []
    @Published private(set) var displays: [TargetDisplay] = []
    @Published private(set) var running = false {
        didSet {
            if running { cancelAutoStart() }
            else { updateAutoStartPolling() }
            updateTargetPolling()
        }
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
    @Published private(set) var busy = false {
        didSet {
            if busy { cancelAutoStart() }
            else { updateAutoStartPolling() }
        }
    }
    @Published private(set) var status = "Idle"
    @Published private(set) var statusKind: StatusKind = .idle
    @Published private(set) var needsPermission = false

    private var session: Session?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        targetKind = TargetKind(rawValue: defaults.string(forKey: "targetKind") ?? "") ?? .app
        selectedApp = defaults.string(forKey: "selectedApp") ?? ""
        selectedDisplay = UInt32(exactly: defaults.integer(forKey: "selectedDisplay")) ?? 0
        let defaultProfile = AppProfile(
            content: ContentType(rawValue: defaults.string(forKey: "content") ?? "") ?? .games,
            mode: Mode(rawValue: defaults.integer(forKey: "mode")) ?? .auto,
            engine: .neural,
            halfResolution: defaults.bool(forKey: "halfResolution"),
            renderScale: defaults.string(forKey: Self.renderScaleDefaultsKey).flatMap(RenderScale.init(rawValue:))
        )
        self.defaultProfile = defaultProfile
        mode = defaultProfile.mode
        content = defaultProfile.content
        halfResolution = defaultProfile.halfResolution
        profileRenderScale = defaultProfile.renderScale

        let decoder = JSONDecoder()
        let savedProfiles = defaults.data(forKey: "appProfiles").map(AppProfile.decodeProfiles) ?? [:]
        appProfiles = savedProfiles.mapValues { profile in
            var profile = profile
            profile.engine = .neural
            return profile
        }
        let savedAutoStartApps = defaults.stringArray(forKey: Self.autoStartAppsDefaultsKey)
        autoStartKeys = Set(savedAutoStartApps ?? savedProfiles.compactMap { key, profile in
            profile.autoStart ? key : nil
        })
        autoStartNeedsWindowsProgram = Self.needsWindowsProgram(in: autoStartKeys)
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
        dumpShortcut = defaults.data(forKey: Self.dumpShortcutDefaultsKey)
            .flatMap { try? decoder.decode(KeyShortcut.self, from: $0) }

        showHUD = defaults.object(forKey: "showHUD") as? Bool ?? true
        hdrMode = defaults.string(forKey: "midframe.hdrMode").flatMap(HDRMode.init(rawValue:)) ?? .auto
        hudStyle = HUDStyle(rawValue: defaults.string(forKey: "hudStyle") ?? "") ?? .compact
        hudCorner = HUDCorner(rawValue: defaults.string(forKey: "hudCorner") ?? "") ?? .topLeft
        developerToolsEnabled = defaults.bool(forKey: Self.developerToolsDefaultsKey)
        keepANEWarm = defaults.bool(forKey: Self.keepANEWarmDefaultsKey)
        if savedAutoStartApps == nil { saveAutoStartKeys() }
        if startStopShortcut == toggleHUDShortcut {
            toggleHUDShortcut = nil
            defaults.set(try? JSONEncoder().encode(toggleHUDShortcut), forKey: "toggleHUDShortcut")
        }
        if let dumpShortcut, dumpShortcut == startStopShortcut || dumpShortcut == toggleHUDShortcut {
            self.dumpShortcut = nil
            defaults.removeObject(forKey: Self.dumpShortcutDefaultsKey)
        }
        loadCurrentProfile()
        refreshLaunchAtLoginStatus()

        // Refresh rates and arrangement shown in the display list change with System Settings.
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = Task { await self?.refreshTargets() }
            }
        }
    }

    isolated deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    var canStart: Bool {
        !busy && !needsPermission && (targetKind == .display ? !displays.isEmpty : !selectedApp.isEmpty)
    }

    // MARK: Launch at login

    var canSetLaunchAtLogin: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app" && Bundle.main.bundleIdentifier != nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard canSetLaunchAtLogin, enabled != launchAtLogin else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            refreshLaunchAtLoginStatus()
            if launchAtLogin != enabled {
                let action = enabled ? "enable" : "disable"
                launchAtLoginStatusNote = "Couldn’t \(action) Launch at Login. \(error.localizedDescription)"
            }
            return
        }
        refreshLaunchAtLoginStatus()
    }

    func refreshLaunchAtLoginStatus() {
        guard canSetLaunchAtLogin else {
            launchAtLogin = false
            launchAtLoginRequiresApproval = false
            launchAtLoginStatusNote = "Launch at Login is available when you run Midframe.app."
            return
        }
        let serviceStatus = SMAppService.mainApp.status
        launchAtLogin = serviceStatus == .enabled || serviceStatus == .requiresApproval
        launchAtLoginRequiresApproval = serviceStatus == .requiresApproval
        switch serviceStatus {
        case .enabled, .notRegistered:
            launchAtLoginStatusNote = nil
        case .requiresApproval:
            launchAtLoginStatusNote = "Approve Midframe in System Settings → General → Login Items."
        case .notFound:
            launchAtLoginStatusNote = "macOS couldn’t find Midframe’s login item."
        @unknown default:
            launchAtLoginStatusNote = "macOS couldn’t determine Midframe’s login item status."
        }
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
        AppProfile(content: content, mode: mode, engine: engine,
                   halfResolution: halfResolution, renderScale: profileRenderScale)
    }

    func resetCurrentProfile() {
        guard perAppProfilesEnabled, let key = currentProfileKey,
              appProfiles.removeValue(forKey: key) != nil else { return }
        saveProfiles()
        loadCurrentProfile()
    }

    private func saveProfiles() {
        guard let data = try? AppProfile.encodeProfiles(appProfiles) else { return }
        defaults.set(data, forKey: "appProfiles")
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
        let autoStart = targetKind == .app && autoStartKeys.contains(selectedApp)
        if autoStartForSelectedApp != autoStart { autoStartForSelectedApp = autoStart }
        guard runningTarget == nil || key == runningProfileKey else { return }
        var profile = (perAppProfilesEnabled ? savedProfile : nil) ?? defaultProfile
        // Only capture settings affect the running session.
        profile.autoStart = false
        guard profile != currentProfile else { return }

        applyingProfile = true
        if content != profile.content { content = profile.content }
        if mode != profile.mode { mode = profile.mode }
        if halfResolution != profile.halfResolution { halfResolution = profile.halfResolution }
        if profileRenderScale != profile.renderScale { profileRenderScale = profile.renderScale }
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
        defaultProfile = profile
        defaults.set(profile.content.rawValue, forKey: "content")
        defaults.set(profile.mode.rawValue, forKey: "mode")
        defaults.set(profile.engine.rawValue, forKey: "engine")
        defaults.set(profile.halfResolution, forKey: "halfResolution")
        defaults.set(profile.renderScale?.rawValue, forKey: Self.renderScaleDefaultsKey)
        let key = runningTarget == nil ? currentProfileKey : runningProfileKey
        if perAppProfilesEnabled, let key {
            var savedProfile = profile
            savedProfile.autoStart = autoStartKeys.contains(key)
            appProfiles[key] = savedProfile
            saveProfiles()
        }
        hasSavedProfileForCurrentTarget = perAppProfilesEnabled && currentProfileKey.flatMap { appProfiles[$0] } != nil
        scheduleRestart()
    }

    // MARK: App auto-start

    private func saveAutoStartKeys() {
        defaults.set(autoStartKeys.sorted(), forKey: Self.autoStartAppsDefaultsKey)
    }

    nonisolated static func autoStartCandidateKeys(bundleIdentifier: String?, localizedName: String?,
                                                  windowsProgram: String?) -> [String] {
        var keys: [String] = []
        if let bundleIdentifier, !bundleIdentifier.isEmpty { keys.append(bundleIdentifier) }
        for name in [windowsProgram, localizedName].compactMap({ $0 }) where !name.isEmpty {
            let key = "name:" + name
            if !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    private static func needsWindowsProgram(in keys: Set<String>) -> Bool {
        keys.contains { key in
            guard key.hasPrefix("name:") else { return false }
            let lower = key.lowercased()
            return lower.hasSuffix(".exe") || lower.contains("\\") || lower.contains("/")
        }
    }

    func shouldInspectWindowsProgram(forBundleID bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else {
            return true
        }
        let lower = bundleID.lowercased()
        if lower.contains("wine") || lower.contains("crossover") || lower.contains("whisky") || lower.contains("portingkit") {
            return true
        }
        return autoStartNeedsWindowsProgram
    }

    private func autoStartKeys(forPID pid: pid_t, app: NSRunningApplication?, ownerName: String? = nil) -> [String] {
        let bundleID = app?.bundleIdentifier
        let windowsProgram = shouldInspectWindowsProgram(forBundleID: bundleID) ? Targeting.windowsProgram(pid) : nil
        return Self.autoStartCandidateKeys(bundleIdentifier: bundleID,
                                           localizedName: app?.localizedName ?? ownerName,
                                           windowsProgram: windowsProgram)
    }

    func startAutoAttachMonitoring() {
        guard autoAttachObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        autoAttachObservers = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification]
            .map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                    MainActor.assumeIsolated {
                        self?.scheduleAutoStart(for: app)
                    }
                }
            }
        autoAttachObservers.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                self?.handledAutoStartPIDs.remove(app.processIdentifier)
            }
        })
        seedAutoStartPIDs(matching: autoStartKeys)
        updateAutoStartPolling()
    }

    func stopAutoAttachMonitoring() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in autoAttachObservers { center.removeObserver(observer) }
        autoAttachObservers.removeAll()
        cancelAutoStart()
    }

    private func cancelAutoStart() {
        autoStartTask?.cancel()
        autoStartTask = nil
    }

    private var canAutoStart: Bool { !running && !busy && !isRecordingShortcut }

    private var shouldDiscoverAutoStart: Bool {
        !autoAttachObservers.isEmpty && !autoStartKeys.isEmpty && canAutoStart && autoStartTask == nil
    }

    private func updateAutoStartPolling() {
        guard shouldDiscoverAutoStart else {
            autoStartPollTimer?.invalidate()
            autoStartPollTimer = nil
            return
        }
        guard autoStartPollTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.pollAutoStartWindows()
            }
        }
        timer.tolerance = 0.2
        autoStartPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private func seedAutoStartPIDs(matching keys: Set<String>) {
        guard !keys.isEmpty else { return }
        handledAutoStartPIDs.prune(isAlive: Self.isProcessAlive)
        var windowOwners = autoStartWindowOwners()
        var checkedPIDs: Set<pid_t> = [getpid()]
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            let pid = app.processIdentifier
            let ownerName = windowOwners.removeValue(forKey: pid)
            guard handledAutoStartPIDs.isEligible(pid), checkedPIDs.insert(pid).inserted else { continue }
            if autoStartKeys(forPID: pid, app: app, ownerName: ownerName).contains(where: keys.contains) {
                handledAutoStartPIDs.record(pid)
            }
        }
        for (pid, name) in windowOwners {
            let app = NSRunningApplication(processIdentifier: pid)
            checkedPIDs.insert(pid)
            if autoStartKeys(forPID: pid, app: app, ownerName: name).contains(where: keys.contains) {
                handledAutoStartPIDs.record(pid)
            }
        }

        // Wine processes can already be running without a workspace entry or a window.
        guard keys.contains(where: { $0.hasPrefix("name:") }) else { return }
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let copied = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        for pid in pids.prefix(max(0, Int(copied))) where handledAutoStartPIDs.isEligible(pid) {
            guard checkedPIDs.insert(pid).inserted else { continue }
            if autoStartKeys(forPID: pid, app: nil).contains(where: keys.contains) {
                handledAutoStartPIDs.record(pid)
            }
        }
    }

    private func autoStartWindowOwners() -> [pid_t: String] {
        let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
        return handledAutoStartPIDs.eligibleWindowOwners(in: info)
    }

    private func pollAutoStartWindows() {
        guard shouldDiscoverAutoStart, !needsPermission else { return }
        handledAutoStartPIDs.prune(isAlive: Self.isProcessAlive)
        for (pid, name) in autoStartWindowOwners() {
            let app = NSRunningApplication(processIdentifier: pid)
            let keys = autoStartKeys(forPID: pid, app: app, ownerName: name)
            if scheduleAutoStart(forPID: pid, keys: keys) { return }
        }
    }

    private func scheduleAutoStart(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard shouldDiscoverAutoStart, pid != getpid(), handledAutoStartPIDs.isEligible(pid),
              !app.isTerminated else { return }
        scheduleAutoStart(forPID: pid, keys: autoStartKeys(forPID: pid, app: app))
    }

    @discardableResult
    private func scheduleAutoStart(forPID pid: pid_t, keys: [String]) -> Bool {
        let matchingKeys = autoStartKeys.intersection(keys)
        guard shouldDiscoverAutoStart, handledAutoStartPIDs.isEligible(pid), !matchingKeys.isEmpty else { return false }

        autoStartTask = Task { [weak self] in
            guard let self else { return }
            let window = await self.waitForAutoStartTarget(pid: pid, keys: matchingKeys)
            guard !Task.isCancelled else { return }
            if Self.isProcessAlive(pid) { self.handledAutoStartPIDs.record(pid) }
            self.autoStartTask = nil
            guard let window, let owner = window.owningApplication, self.canAutoStart else { return }
            self.handledAutoStartPIDs.record(owner.processID)
            self.targetKind = .app
            self.selectedApp = Targeting.appKey(owner)
            self.selectedWindow = 0
            await self.start(autoStartWindow: window)
        }
        return true
    }

    private func waitForAutoStartTarget(pid: pid_t, keys: Set<String>) async -> SCWindow? {
        for delay in [0.5, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0, 10.0, 10.0] {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, canAutoStart, !keys.isDisjoint(with: autoStartKeys) else { return nil }
            let windows = await refreshTargetWindows()
            let activeKeys = keys.intersection(autoStartKeys)
            guard !Task.isCancelled, canAutoStart, !needsPermission, !activeKeys.isEmpty else { return nil }

            var matchingPIDs: [pid_t: Bool] = [:]
            let candidates = windows.filter { window in
                guard let owner = window.owningApplication, handledAutoStartPIDs.isEligible(owner.processID) else { return false }
                if let matches = matchingPIDs[owner.processID] { return matches }
                let app = NSRunningApplication(processIdentifier: owner.processID)
                let matches = activeKeys.contains(Targeting.appKey(owner)) || autoStartKeys(
                    forPID: owner.processID, app: app, ownerName: owner.applicationName
                ).contains(where: activeKeys.contains)
                matchingPIDs[owner.processID] = matches
                return matches
            }
            let sameProcess = candidates.filter { $0.owningApplication?.processID == pid }
            // The launch notification may describe a bootstrapper that exits before its child opens a window.
            if let window = Targeting.preferredWindow(sameProcess.isEmpty ? candidates : sameProcess) {
                return window
            }
        }
        return nil
    }

    // MARK: HUD and shortcuts

    func toggleHUD() { showHUD.toggle() }

    @discardableResult
    func setStartStopShortcut(_ shortcut: KeyShortcut) -> Bool {
        guard shortcut != toggleHUDShortcut else {
            shortcutConflictMessage = "That shortcut is already assigned to Toggle HUD."
            return false
        }
        guard shortcut != dumpShortcut else {
            shortcutConflictMessage = "That shortcut is already assigned to Capture frame dump."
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
        if let shortcut, shortcut == dumpShortcut {
            shortcutConflictMessage = "That shortcut is already assigned to Capture frame dump."
            return false
        }
        shortcutConflictMessage = nil
        if toggleHUDShortcut != shortcut { toggleHUDShortcut = shortcut }
        return true
    }

    @discardableResult
    func setDumpShortcut(_ shortcut: KeyShortcut?) -> Bool {
        if let shortcut {
            if shortcut == startStopShortcut {
                shortcutConflictMessage = "That shortcut is already assigned to Start / Stop."
                return false
            }
            if shortcut == toggleHUDShortcut {
                shortcutConflictMessage = "That shortcut is already assigned to Toggle HUD."
                return false
            }
        }
        shortcutConflictMessage = nil
        if dumpShortcut != shortcut { dumpShortcut = shortcut }
        return true
    }

    func resetShortcuts() {
        hotkeyWarning = nil
        setDumpShortcut(nil)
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

    private var isCurrentTargetRetina: Bool {
        if let sessionTargetIsRetina { return sessionTargetIsRetina }

        let scale: CGFloat?
        switch targetKind {
        case .app:
            let app = currentTargetApp
            let windowID = selectedWindow == 0 ? app?.preferredWindowID : selectedWindow
            scale = app?.windows.first { $0.windowID == windowID }?.backingScaleFactor
        case .display:
            scale = currentTargetDisplay?.backingScaleFactor
        }
        return isRetina(backingScaleFactor: scale)
    }

    private func isRetina(backingScaleFactor: CGFloat?) -> Bool {
        (backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0) >= 2.0
    }

    private func screen(forWindowFrame frame: CGRect) -> NSScreen? {
        let cocoaFrame = Targeting.cocoaRect(fromCG: frame)
        return NSScreen.screens.first { $0.frame.intersects(cocoaFrame) }
    }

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
        _ = await refreshTargetWindows()
    }

    private func refreshTargetWindows() async -> [SCWindow] {
        if isRefreshingTargets {
            // Start can share a poll in progress and still wait for fresh targets.
            return await withCheckedContinuation { targetRefreshWaiters.append($0) }
        }
        isRefreshingTargets = true
        var windows: [SCWindow] = []
        defer {
            isRefreshingTargets = false
            let waiters = targetRefreshWaiters
            targetRefreshWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: windows) }
        }

        // Check silently first. Calling ScreenCaptureKit without permission makes macOS show its
        // prompt again on every launch; only ask when the user clicks the button.
        guard CGPreflightScreenCaptureAccess() else {
            reportPermissionRequired()
            return []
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
            windows = Targeting.candidateWindows(content)
            var names = Targeting.AppNames()
            var byApp: [String: (app: SCRunningApplication, windows: [SCWindow])] = [:]
            for w in windows {
                guard let a = w.owningApplication else { continue }
                byApp[names.key(a), default: (a, [])].windows.append(w)
            }
            let previousApps = Dictionary(uniqueKeysWithValues: apps.map { ($0.key, $0) })
            let newApps = byApp.map { key, v in
                let wins = v.windows
                    .sorted {
                        ($0.isOnScreen ? 0 : 1, -$0.frame.width * $0.frame.height, $0.windowID)
                            < ($1.isOnScreen ? 0 : 1, -$1.frame.width * $1.frame.height, $1.windowID)
                    }
                    .map {
                        TargetWindow(windowID: $0.windowID, title: $0.title ?? "", size: $0.frame.size,
                                     onScreen: $0.isOnScreen,
                                     backingScaleFactor: screen(forWindowFrame: $0.frame)?.backingScaleFactor)
                    }
                let pid = v.app.processID
                let icon: NSImage?
                if let previous = previousApps[key], previous.pid == pid {
                    icon = previous.icon
                } else {
                    icon = NSRunningApplication(processIdentifier: pid)?.icon?.copy() as? NSImage
                    icon?.size = NSSize(width: 16, height: 16)
                }
                return TargetApp(key: key, name: names.name(v.app), pid: pid, windows: wins,
                                 preferredWindowID: Targeting.preferredWindow(v.windows)?.windowID, icon: icon)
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
                                     hz: screen?.maximumFramesPerSecond ?? 60,
                                     backingScaleFactor: screen?.backingScaleFactor)
            }
            if newDisplays != displays { displays = newDisplays }
            if currentTargetDisplay == nil {
                selectedDisplay = displays.first?.displayID ?? 0
            }
        } catch {
            if let fgError = error as? FGError, fgError.isPermission {
                reportPermissionRequired()
            } else if !running {
                let message = (error as? FGError)?.description.components(separatedBy: ";").first
                    ?? error.localizedDescription
                updateStatus(.error, message)
            }
        }
        return windows
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestPermission() {
        // First click: register Midframe and show the system prompt without popping System Settings on top.
        if !hasRequestedScreenCapture {
            hasRequestedScreenCapture = true
            if CGRequestScreenCaptureAccess() {
                Task { await refreshTargets() }
            }
            return
        }
        if CGRequestScreenCaptureAccess() {
            Task { await refreshTargets() }
            return
        }
        openScreenRecordingSettings()
    }

    func relaunchApp() {
        Task {
            await stop()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                NSApp.terminate(nil)
            } catch {
                updateStatus(.error, "Couldn’t relaunch Midframe: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Session control

    var canCaptureFrameDump: Bool {
        running && !busy && !isCapturingFrameDump && currentProfile.mode.rawValue != 1
    }

    func captureFrameDump() {
        guard canCaptureFrameDump, let activeSession = session else { return }
        isCapturingFrameDump = true
        dumpStatus = "Capturing frame dump…"
        activeSession.requestDump(to: Self.defaultDumpDirectory) { [weak self, weak activeSession] result in
            Task { @MainActor in
                guard let self, let activeSession, self.session === activeSession else { return }
                self.isCapturingFrameDump = false
                switch result {
                case .success(let url):
                    self.lastDumpURL = url.resolvingSymlinksInPath()
                    self.dumpStatus = "Saved frame dump"
                case .failure(let error):
                    self.dumpStatus = error.localizedDescription
                }
            }
        }
    }

    func revealLastDump() {
        guard let lastDumpURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastDumpURL])
    }

    func openDumpInspector() {
        openDumpInspector(selecting: nil)
    }

    func openDumpInspector(selecting url: URL? = nil) {
        onOpenDumpInspector?(url ?? lastDumpURL)
    }

    func frameDumpDidDelete(_ url: URL) {
        guard lastDumpURL?.path == url.path else { return }
        lastDumpURL = nil
        if dumpStatus == "Saved frame dump" { dumpStatus = nil }
    }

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

    func start(autoStartWindow: SCWindow? = nil) async {
        guard !running, !busy else { return }
        let generation = sessionGeneration
        pendingRestart = false
        beginSessionOperation()
        updateStatus(.starting, "Starting…")
        defer { finishStart(generation: generation) }
        if autoStartWindow == nil { await refreshTargets() }
        guard generation == sessionGeneration, !needsPermission else { return }

        let spec: TargetSpec
        switch targetKind {
        case .app:
            guard !selectedApp.isEmpty else {
                updateStatus(.error, "Choose an app first")
                return
            }
            let windowID = autoStartWindow?.windowID ?? selectedWindow
            spec = windowID != 0 ? .window(windowID) : .app(selectedApp)
        case .display:
            spec = .displayID(selectedDisplay)
        }
        runningTarget = spec
        runningProfileKey = currentProfileKey
        await startSession(spec, generation: generation, autoStartWindow: autoStartWindow)
    }

    private func startSession(_ spec: TargetSpec, generation: UInt64, autoStartWindow: SCWindow? = nil,
                              restartingWith previous: NeuralFlow.RestartModel? = nil) async {
        let profile = currentProfile
        var options = Options()
        options.multiplier = profile.mode.rawValue
        options.content = profile.content
        options.engine = engine
        options.hdrMode = hdrMode

        do {
            let target: ResolvedTarget
            if let autoStartWindow {
                target = .window(autoStartWindow)
            } else {
                target = try await Targeting.resolve(spec)
            }
            guard generation == sessionGeneration else { return }
            if case .displayID(let expectedID) = spec,
               case .display(let display, _) = target, display.displayID != expectedID {
                throw FGError("The selected display is no longer available")
            }
            if case .window(let window) = target, let owner = window.owningApplication {
                runningTargetPID = owner.processID
                handledAutoStartPIDs.record(owner.processID)
            }
            let targetScreen: NSScreen? = switch target {
            case .window(let window): screen(forWindowFrame: window.frame)
            case .display(_, let displayScreen): displayScreen
            }
            let targetIsRetina = isRetina(backingScaleFactor: targetScreen?.backingScaleFactor)
            options.renderScale = profile.effectiveRenderScale(isRetina: targetIsRetina).factor
            options.showHUD = showHUD
            options.hudStyle = hudStyle
            options.hudCorner = hudCorner
            options.debugView = debugView
            options.keepANEWarm = keepANEWarm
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
                if reason != nil && !CGPreflightScreenCaptureAccess() {
                    self.needsPermission = true
                    self.finishSession(.permission, status: "Screen Recording permission is required")
                } else {
                    self.finishSession(reason == nil ? .idle : .error, status: reason ?? "Stopped")
                }
            }
            session = s
            do {
                try await s.start(restartingWith: previous)
            } catch {
                if session === s { session = nil }
                throw error
            }
            guard generation == sessionGeneration, session === s else { return }
            sessionTargetIsRetina = targetIsRetina
            running = true
            updateStatus(.running, "Running on \(s.targetDescription) · \(profile.content.label) · \(profile.mode.label)")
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

    @discardableResult
    private func stopSession(forRestart: Bool = false) async -> NeuralFlow.RestartModel? {
        guard let s = session else { return nil }
        session = nil
        await s.stop()
        return forRestart ? s.takeRestartModel() : nil
    }

    private func finishSession(_ kind: StatusKind, status: String) {
        if let pid = runningTargetPID, Self.isProcessAlive(pid) { handledAutoStartPIDs.record(pid) }
        runningTargetPID = nil
        runningTarget = nil
        runningProfileKey = nil
        sessionTargetIsRetina = nil
        running = false
        isCapturingFrameDump = false
        dumpStatus = nil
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
            let previous = await self.stopSession(forRestart: true)
            guard generation == self.sessionGeneration else { return }
            await self.startSession(target, generation: generation, restartingWith: previous)
        }
    }
}
