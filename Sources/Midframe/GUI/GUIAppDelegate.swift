import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Menu bar app with a settings window. Used when Midframe is launched without arguments.
@MainActor
final class GUIAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let model = AppModel()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var hotKey: HotKey?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        hotKey = HotKey(keyCode: kVK_ANSI_F, modifiers: controlKey | optionKey) { [weak self] in
            Task { @MainActor in await self?.model.toggle() }
        }
        model.$running
            .receive(on: RunLoop.main)
            .sink { [weak self] running in self?.updateStatusIcon(running: running) }
            .store(in: &cancellables)
        showSettings()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Best effort; the capture stream stops with the process anyway.
        let model = self.model
        Task { await model.stop() }
    }

    // MARK: Menu bar

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusIcon(running: false)
    }

    private func updateStatusIcon(running: Bool) {
        let name = running ? "square.stack.3d.forward.dottedline.fill" : "square.stack.3d.forward.dottedline"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Midframe")
            ?? NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Midframe")
        image?.isTemplate = true
        statusItem?.button?.image = image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: model.status, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: model.running ? "Stop Frame Generation" : "Start Frame Generation",
                                action: #selector(toggleRunning), keyEquivalent: "f")
        toggle.keyEquivalentModifierMask = [.control, .option]
        toggle.target = self
        toggle.isEnabled = model.running || !model.busy
        menu.addItem(toggle)

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Midframe", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func toggleRunning() {
        Task { await model.toggle() }
    }

    @objc private func openSettings() {
        showSettings()
    }

    @objc private func quit() {
        Task {
            await model.stop()
            NSApp.terminate(nil)
        }
    }

    // MARK: Settings window

    private func showSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(model: model))
            let window = NSWindow(contentViewController: host)
            window.delegate = self
            window.title = "Midframe"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("MidframeSettings")
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        updateSettingsVisibility()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updateSettingsVisibility()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        updateSettingsVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        updateSettingsVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        updateSettingsVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        model.settingsVisible = false
    }

    private func updateSettingsVisibility() {
        guard let window = settingsWindow else { return }
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        if model.settingsVisible != visible { model.settingsVisible = visible }
    }
}
