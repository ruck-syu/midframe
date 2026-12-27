import AppKit
import ScreenCaptureKit

struct FGError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    var isPermission = false
    init(_ description: String) { self.description = description }
    var errorDescription: String? { description }

    static func permission(_ underlying: Error) -> FGError {
        var e = FGError("""
        could not read shareable content: \(underlying.localizedDescription)
        Grant Screen Recording permission in System Settings → Privacy & Security →
        Screen & System Audio Recording (to Midframe.app, or to your terminal when using the CLI).
        """)
        e.isPermission = true
        return e
    }
}

enum ResolvedTarget {
    case window(SCWindow)
    case display(SCDisplay, NSScreen)
}

enum Targeting {
    static func isPermissionDenied(_ error: Error, hasAccess: Bool) -> Bool {
        if !hasAccess { return true }
        let nsError = error as NSError
        return nsError.domain == SCStreamErrorDomain
            && (nsError.code == SCStreamError.userDeclined.rawValue || nsError.code == -3801)
    }

    static func classifyContentError(_ error: Error, hasAccess: Bool) -> Error {
        if isPermissionDenied(error, hasAccess: hasAccess) {
            return FGError.permission(error)
        }
        return FGError("could not read shareable content: \(error.localizedDescription)")
    }

    static func content(onScreenOnly: Bool = true) async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly)
        } catch {
            throw classifyContentError(error, hasAccess: CGPreflightScreenCaptureAccess())
        }
    }

    /// Windows a user could want to target, on any Space (a fullscreen game or a player on another
    /// desktop is still a valid target). Excludes background helpers, menu-bar utilities and the
    /// untitled placeholder windows many apps keep offscreen.
    static func candidateWindows(_ content: SCShareableContent) -> [SCWindow] {
        content.windows.filter { w in
            guard let owner = w.owningApplication, owner.processID != getpid() else { return false }
            guard w.frame.width >= 100, w.frame.height >= 100, w.windowLayer >= 0 else { return false }
            // Above the floating levels only fullscreen windows: games in exclusive fullscreen under
            // Wine/CrossOver sit at a raised level (e.g. 26) to cover the menu bar.
            if w.windowLayer > 3 && !(w.windowLayer < 1000 && coversDisplay(w.frame)) { return false }
            // Regular apps, plus processes without a bundle (mpv from a terminal, Wine/CrossOver games).
            let policy = NSRunningApplication(processIdentifier: owner.processID)?.activationPolicy
            guard policy == .regular || owner.bundleIdentifier.isEmpty else { return false }
            let titled = !(w.title ?? "").isEmpty
            // Floating windows (layer 1–3) only when titled, e.g. Picture-in-Picture.
            if w.windowLayer != 0 && !titled { return false }
            return w.isOnScreen || titled
        }
    }

    /// Stable identity for an app across launches: its bundle id, or its name if it has none.
    static func appKey(_ a: SCRunningApplication) -> String {
        appKey(a, name: appName(a))
    }

    private static func appKey(_ a: SCRunningApplication, name: @autoclosure () -> String) -> String {
        a.bundleIdentifier.isEmpty ? "name:" + name() : a.bundleIdentifier
    }

    /// One synchronous pass over a content snapshot. A new pass must retry failures and reused PIDs.
    struct AppNames {
        private var programs: [pid_t: String?] = [:]

        mutating func key(_ app: SCRunningApplication) -> String {
            Targeting.appKey(app, name: name(app))
        }

        mutating func name(_ app: SCRunningApplication) -> String {
            program(for: app.processID) ?? Targeting.nativeAppName(app)
        }

        mutating func program(for pid: pid_t, lookup: (pid_t) -> String? = Targeting.windowsProgram) -> String? {
            if let cached = programs[pid] { return cached }
            let result = lookup(pid)
            // Keep nil for native apps and failed reads, but use each record's own fallback name.
            programs.updateValue(result, forKey: pid)
            return result
        }
    }

    static func coversDisplay(_ r: CGRect) -> Bool {
        NSScreen.screens.contains { s in
            let f = s.frame
            return abs(r.width - f.width) <= 1 && r.height >= f.height * 0.9
        }
    }

    static func appName(_ a: SCRunningApplication) -> String {
        windowsProgram(a.processID) ?? nativeAppName(a)
    }

    private static func nativeAppName(_ a: SCRunningApplication) -> String {
        if !a.applicationName.isEmpty { return a.applicationName }
        let ra = NSRunningApplication(processIdentifier: a.processID)
        return ra?.localizedName ?? ra?.executableURL?.lastPathComponent ?? "pid \(a.processID)"
    }

    /// The Windows program launched by a Wine process, as found in its arguments.
    static func windowsProgram(_ pid: pid_t) -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, (5...buf.count).contains(size) else { return nil }
        // Layout: argc (Int32), executable path, NUL padding, argc arguments, then environment.
        let argc = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0 else { return nil }
        var cursor = MemoryLayout<Int32>.size
        func readString() -> String? {
            guard let end = buf[cursor..<size].firstIndex(of: 0) else { return nil }
            let value = String(decoding: buf[cursor..<end], as: UTF8.self)
            cursor = end + 1
            return value
        }
        guard let exePath = readString() else { return nil }
        while cursor < size, buf[cursor] == 0 { cursor += 1 }
        var argv: [String] = []
        for _ in 0..<min(argc, windowsArgumentLimit) {
            guard let argument = readString() else { break }
            argv.append(argument)
        }
        return extractWindowsProgram(exePath: exePath, argv: argv)
    }

    private static let windowsArgumentLimit = 6
    private static let windowsSystemPrograms: Set<String> = [
        "explorer", "conhost", "services", "winedevice", "plugplay", "svchost", "rpcss", "tabtip",
        "start", "rundll32", "msiexec", "winedbg", "wineboot", "winecfg", "cmd", "winemenubuilder",
        "steam", "steamwebhelper", "crashhandler", "crashreporter"
    ]

    static func extractWindowsProgram(exePath: String, argv: [String]) -> String? {
        let launcher = (exePath as NSString).lastPathComponent.lowercased()
        guard launcher.hasPrefix("wine") || launcher.contains("crossover") else { return nil }
        for argument in argv.prefix(windowsArgumentLimit) where argument.lowercased().hasSuffix(".exe") {
            guard let basename = argument.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last else { continue }
            let stem = basename.dropLast(4)
            if !stem.isEmpty, !windowsSystemPrograms.contains(stem.lowercased()) { return String(stem) }
        }
        return nil
    }

    /// The window to use for an app: on the current desktop first, normal level over floating,
    /// then the largest.
    static func preferredWindow(_ windows: [SCWindow]) -> SCWindow? {
        windows.max { l, r in
            if l.isOnScreen != r.isOnScreen { return !l.isOnScreen }
            if (l.windowLayer == 0) != (r.windowLayer == 0) { return l.windowLayer != 0 }
            return l.frame.width * l.frame.height < r.frame.width * r.frame.height
        }
    }

    static func screen(for display: SCDisplay) -> NSScreen? {
        NSScreen.screens.first { screen in
            let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return n?.uint32Value == display.displayID
        }
    }

    static func printList() async throws {
        let content = try await content(onScreenOnly: false)
        print("DISPLAYS")
        for (i, d) in content.displays.enumerated() {
            let hz = screen(for: d)?.maximumFramesPerSecond ?? 0
            print(String(format: "  [%d] id=%u  %dx%d pt  %d Hz", i, d.displayID, d.width, d.height, hz))
        }
        print("\nWINDOWS (id  app — title  size)")
        // appName reads process arguments, so resolve it once per window before sorting.
        let windows = candidateWindows(content).map {
            (window: $0, name: $0.owningApplication.map(appName))
        }.sorted { ($0.name ?? "") < ($1.name ?? "") }
        for (w, name) in windows {
            let app = name ?? "?"
            let title = (w.title?.isEmpty == false) ? w.title! : "(untitled)"
            let whereIs = w.isOnScreen ? "" : "  (other desktop / hidden)"
            print(String(format: "  %6u  %@ — %@  %.0fx%.0f%@", w.windowID, app, title, w.frame.width, w.frame.height, whereIs))
        }
    }

    static func resolve(_ spec: TargetSpec) async throws -> ResolvedTarget {
        let content = try await content(onScreenOnly: false)
        switch spec {
        case .list, .selftest:
            throw FGError("internal: not a capture target")
        case .window(let id):
            guard let w = content.windows.first(where: { $0.windowID == id }) else {
                throw FGError("no window with id \(id); run `midframe list`")
            }
            return .window(w)
        case .app(let name):
            // Exact app key (what the GUI stores), else bundle id or a name substring (CLI).
            let needle = name.lowercased()
            let windows = candidateWindows(content)
            var names = AppNames()
            var matches = windows.filter { $0.owningApplication.map { names.key($0) } == name }
            if matches.isEmpty {
                matches = windows.filter { w in
                    guard let a = w.owningApplication else { return false }
                    return names.name(a).lowercased().contains(needle) || a.bundleIdentifier.lowercased() == needle
                }
            }
            guard let best = preferredWindow(matches) else {
                throw FGError("no window found for \"\(name.replacingOccurrences(of: "name:", with: ""))\"; is it running?")
            }
            return .window(best)
        case .display(let index):
            guard content.displays.indices.contains(index) else {
                throw FGError("display index \(index) out of range (0..<\(content.displays.count))")
            }
            let d = content.displays[index]
            guard let s = screen(for: d) else { throw FGError("no NSScreen for display \(d.displayID)") }
            return .display(d, s)
        case .displayID(let id):
            guard let d = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
                throw FGError("no displays available")
            }
            guard let s = screen(for: d) else { throw FGError("no NSScreen for display \(d.displayID)") }
            return .display(d, s)
        }
    }

    /// Current bounds (global, top-left origin, points) and on-screen state of a window.
    static func liveBounds(of id: CGWindowID) -> (rect: CGRect, onScreen: Bool, layer: Int)? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
        else { return nil }
        let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
        return (rect, onScreen, (info[kCGWindowLayer as String] as? Int) ?? 0)
    }

    /// Convert a global top-left-origin rect (CoreGraphics) to Cocoa's bottom-left-origin space.
    static func cocoaRect(fromCG r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
}
