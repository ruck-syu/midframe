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
    static func content(onScreenOnly: Bool = true) async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly)
        } catch {
            throw FGError.permission(error)
        }
    }

    /// Windows a user could want to target, on any Space (a fullscreen game or a player on another
    /// desktop is still a valid target). Excludes background helpers, menu-bar utilities and the
    /// untitled placeholder windows many apps keep offscreen.
    static func candidateWindows(_ content: SCShareableContent) -> [SCWindow] {
        content.windows.filter { w in
            guard let owner = w.owningApplication, owner.processID != getpid() else { return false }
            guard w.frame.width >= 100, w.frame.height >= 100, (0...3).contains(w.windowLayer) else { return false }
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
        a.bundleIdentifier.isEmpty ? "name:" + appName(a) : a.bundleIdentifier
    }

    static func appName(_ a: SCRunningApplication) -> String {
        if !a.applicationName.isEmpty { return a.applicationName }
        let ra = NSRunningApplication(processIdentifier: a.processID)
        return ra?.localizedName ?? ra?.executableURL?.lastPathComponent ?? "pid \(a.processID)"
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
        let windows = candidateWindows(content).sorted {
            ($0.owningApplication.map(appName) ?? "") < ($1.owningApplication.map(appName) ?? "")
        }
        for w in windows {
            let app = w.owningApplication.map(appName) ?? "?"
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
            var matches = windows.filter { $0.owningApplication.map(appKey) == name }
            if matches.isEmpty {
                matches = windows.filter { w in
                    guard let a = w.owningApplication else { return false }
                    return appName(a).lowercased().contains(needle) || a.bundleIdentifier.lowercased() == needle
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
    static func liveBounds(of id: CGWindowID) -> (rect: CGRect, onScreen: Bool)? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
        else { return nil }
        let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
        return (rect, onScreen)
    }

    /// Convert a global top-left-origin rect (CoreGraphics) to Cocoa's bottom-left-origin space.
    static func cocoaRect(fromCG r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
}
