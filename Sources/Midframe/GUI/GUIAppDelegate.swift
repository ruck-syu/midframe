import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

private final class MenuBarPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Menu bar app with a settings window. Used when Midframe is launched without arguments.
@MainActor
final class GUIAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = AppModel()
    private let launchDate = Date()
    private var quitInProgress = false
    private let menuPanel = MenuBarPanel()
    private var menuPanelMonitors: [Any] = []
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var dumpInspectorWindow: NSWindow?
    private var dumpInspectorCloseObserver: NSObjectProtocol?
    private var startStopHotKey: HotKey?
    private var toggleHUDHotKey: HotKey?
    private var dumpHotKey: HotKey?
    private var registrationWarning: String?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A previous update never confirmed a healthy launch: put the old version back and quit.
        if model.updater.recoverAtLaunch() { return }
        let launchedAsLoginItem: Bool = {
            guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
            return event.eventID == kAEOpenApplication
                && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        }()
        model.onOpenDumpInspector = { [weak self] url in self?.showDumpInspector(selecting: url) }
        installStatusItem()
        model.$running
            .combineLatest(model.$status)
            .sink { [weak self] running, status in
                self?.updateStatusItem(running: running, status: status)
            }
            .store(in: &cancellables)
        Publishers.CombineLatest4(model.$startStopShortcut, model.$toggleHUDShortcut,
                                  model.$dumpShortcut, model.$isRecordingShortcut)
            .combineLatest(model.$developerToolsEnabled)
            .sink { [weak self] shortcuts, developerToolsEnabled in
                let (startStop, toggleHUD, dump, recording) = shortcuts
                // Use the emitted values so recording releases the Carbon registrations immediately.
                self?.syncHotKeys(startStop: startStop, toggleHUD: toggleHUD, dump: dump,
                                  recording: recording, developerToolsEnabled: developerToolsEnabled)
            }
            .store(in: &cancellables)
        model.$hotkeyWarning
            .sink { [weak self] warning in
                guard warning == nil, self?.registrationWarning != nil else { return }
                // Reset to Defaults can clear the warning without changing any shortcut.
                Task { @MainActor [weak self] in
                    guard let self, self.model.hotkeyWarning == nil, self.registrationWarning != nil,
                          !self.model.isRecordingShortcut else { return }
                    self.syncHotKeys(startStop: self.model.startStopShortcut,
                                     toggleHUD: self.model.toggleHUDShortcut,
                                     dump: self.model.dumpShortcut, recording: false,
                                     developerToolsEnabled: self.model.developerToolsEnabled)
                }
            }
            .store(in: &cancellables)
        model.startAutoAttachMonitoring()
        model.updater.relaunch = { [weak self] in
            guard let self else { throw CancellationError() }
            self.model.stopAutoAttachMonitoring()
            await self.model.stop()
            // Free the global shortcuts before the new instance registers them.
            self.startStopHotKey = nil
            self.toggleHUDHotKey = nil
            self.dumpHotKey = nil
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            let app = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
            return { app.isTerminated }
        }
        // The update was abandoned or rolled back after `relaunch` stopped things.
        model.updater.resume = { [weak self] in
            guard let self else { return }
            self.model.startAutoAttachMonitoring()
            self.syncHotKeys(startStop: self.model.startStopShortcut, toggleHUD: self.model.toggleHUDShortcut,
                             dump: self.model.dumpShortcut, recording: self.model.isRecordingShortcut,
                             developerToolsEnabled: self.model.developerToolsEnabled)
        }
        model.updater.schedule(launch: true)
        if !launchedAsLoginItem { showSettings() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshLaunchAtLoginStatus()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Only confirm an update once the process has stayed healthy for the required interval.
        if Date().timeIntervalSince(launchDate) >= UpdateRecovery.healthyLaunch {
            model.updater.confirmLaunch()
        }
        model.stopAutoAttachMonitoring()
        closeMenuPanel()
        // Best effort; the capture stream stops with the process anyway.
        let model = self.model
        Task { await model.stop() }
    }

    // MARK: Global shortcuts

    private func syncHotKeys(startStop: KeyShortcut, toggleHUD: KeyShortcut?, dump: KeyShortcut?,
                             recording: Bool, developerToolsEnabled: Bool) {
        startStopHotKey = nil
        toggleHUDHotKey = nil
        dumpHotKey = nil
        guard !recording else { return }

        var failures: [String] = []
        startStopHotKey = HotKey(shortcut: startStop) { [weak self] in
            Task { @MainActor in
                guard let self, !self.model.isRecordingShortcut else { return }
                await self.model.toggle()
            }
        }
        if startStopHotKey == nil { failures.append("Start / Stop (\(startStop.displayString))") }

        if let toggleHUD {
            toggleHUDHotKey = HotKey(shortcut: toggleHUD) { [weak self] in
                guard let self, !self.model.isRecordingShortcut else { return }
                self.model.toggleHUD()
            }
            if toggleHUDHotKey == nil { failures.append("Toggle HUD (\(toggleHUD.displayString))") }
        }

        if developerToolsEnabled, let dump {
            dumpHotKey = HotKey(shortcut: dump) { [weak self] in
                guard let self, !self.model.isRecordingShortcut, self.model.developerToolsEnabled else { return }
                self.captureFrameDump()
            }
            if dumpHotKey == nil { failures.append("Capture frame dump (\(dump.displayString))") }
        }

        if failures.isEmpty {
            let previousWarning = registrationWarning
            registrationWarning = nil
            if let previousWarning, model.hotkeyWarning == previousWarning {
                model.hotkeyWarning = nil
            }
        } else {
            let joined = ListFormatter.localizedString(byJoining: failures)
            let warning = "Couldn’t register \(joined). Choose a different shortcut in Settings."
            registrationWarning = warning
            model.hotkeyWarning = warning
        }
    }

    // MARK: Menu bar

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        let content = MenuBarPopoverView(
            model: model,
            openSettings: { [weak self] in self?.showSettings() },
            quit: { [weak self] in self?.quit() }
        )
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
            guard let self, self.menuPanel.isVisible, let button = self.statusItem?.button else { return }
            self.positionMenuPanel(size: size, below: button)
        }
        let controller = NSViewController()
        controller.view = FirstMouseHostingView(rootView: content)
        menuPanel.contentViewController = controller

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.closeMenuPanel() }
            .store(in: &cancellables)
    }

    private func updateStatusItem(running: Bool, status: String) {
        guard let button = statusItem?.button else { return }
        button.image = running ? StatusIcon.running : StatusIcon.idle
        button.toolTip = "Midframe · \(status)"
    }

    @objc private func statusItemClicked() {
        guard let button = statusItem?.button else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            closeMenuPanel()
            let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            makeContextMenu().popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
        } else if menuPanel.isVisible {
            closeMenuPanel()
        } else {
            showMenuPanel(below: button)
        }
    }

    private func showMenuPanel(below button: NSStatusBarButton) {
        guard let host = menuPanel.contentViewController?.view, button.window?.screen != nil else { return }
        positionMenuPanel(size: host.fittingSize, below: button)
        menuPanel.orderFrontRegardless()
        model.popoverVisible = true
        installMenuPanelMonitors()
    }

    private func positionMenuPanel(size: NSSize, below button: NSStatusBarButton) {
        guard size.width > 0, size.height > 0, let window = button.window, let screen = window.screen else { return }
        let buttonFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        let left = visible.minX + 8
        let right = max(left, visible.maxX - 8 - size.width)
        let x = min(max(buttonFrame.midX - size.width / 2, left), right)
        let top = min(buttonFrame.minY, visible.maxY) - 4
        let y = max(visible.minY + 4, top - size.height)
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
        if menuPanel.frame != frame { menuPanel.setFrame(frame, display: true) }
    }

    private func removeMenuPanelMonitors() {
        menuPanelMonitors.forEach(NSEvent.removeMonitor)
        menuPanelMonitors.removeAll()
    }

    private func installMenuPanelMonitors() {
        removeMenuPanelMonitors()
        let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        let global = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeMenuPanelIfOutside(NSEvent.mouseLocation)
            }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mouseEvents.union(.keyDown)) { [weak self] event in
            let consume = MainActor.assumeIsolated {
                guard let self else { return false }
                if event.type == .keyDown {
                    // Escape dismisses when Midframe has focus. Outside clicks dismiss while the game keeps keyboard focus.
                    guard event.keyCode == kVK_Escape else { return false }
                    self.closeMenuPanel()
                    return true
                }
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
                self.closeMenuPanelIfOutside(point)
                return false
            }
            return consume ? nil : event
        }
        menuPanelMonitors = [global, local].compactMap { $0 }
    }

    private func closeMenuPanelIfOutside(_ point: NSPoint) {
        guard !menuPanel.frame.contains(point), statusItem?.button?.window?.frame.contains(point) != true else { return }
        closeMenuPanel()
    }

    private func closeMenuPanel() {
        removeMenuPanelMonitors()
        if menuPanel.isVisible { menuPanel.orderOut(nil) }
        if model.popoverVisible { model.popoverVisible = false }
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let status = NSMenuItem(title: model.status, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let toggle = shortcutMenuItem(model.running ? "Stop Frame Generation" : "Start Frame Generation",
                                      action: #selector(toggleRunning), shortcut: model.startStopShortcut)
        toggle.isEnabled = model.running || model.canStart
        menu.addItem(toggle)
        let hud = shortcutMenuItem("Toggle HUD", action: #selector(toggleHUD), shortcut: model.toggleHUDShortcut)
        hud.state = model.showHUD ? .on : .off
        menu.addItem(hud)
        if model.developerToolsEnabled {
            let capture = shortcutMenuItem("Capture Frame Dump", action: #selector(captureFrameDump),
                                           shortcut: model.dumpShortcut)
            capture.isEnabled = model.canCaptureFrameDump
            menu.addItem(capture)
            menu.addItem(shortcutMenuItem("Inspect Dumps…", action: #selector(openDumpInspector), shortcut: nil))
        }
        menu.addItem(.separator())

        let about = NSMenuItem(title: "About Midframe", action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        if model.updater.enabled {
            let check = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
            check.target = self
            check.isEnabled = !model.updater.busy
            menu.addItem(check)
        }
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Midframe", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    private func shortcutMenuItem(_ title: String, action: Selector, shortcut: KeyShortcut?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut?.cocoaKeyEquivalent ?? "")
        item.keyEquivalentModifierMask = shortcut?.cocoaModifierMask ?? []
        item.target = self
        return item
    }

    @objc private func toggleRunning() {
        Task { await model.toggle() }
    }

    @objc private func toggleHUD() {
        model.toggleHUD()
    }

    @objc private func captureFrameDump() {
        guard model.developerToolsEnabled else { return }
        guard model.canCaptureFrameDump else {
            NSSound.beep()
            return
        }
        model.captureFrameDump()
    }

    @objc private func openDumpInspector() {
        model.openDumpInspector()
    }

    @objc private func openAbout() {
        model.settingsTab = .about
        showSettings()
    }

    @objc private func checkForUpdates() {
        model.settingsTab = .about
        showSettings()
        model.updater.check()
    }

    @objc private func openSettings() {
        showSettings()
    }

    @objc private func quit() {
        guard !quitInProgress else { return }
        closeMenuPanel()
        if model.updater.busy {
            let alert = NSAlert()
            alert.messageText = "An update is in progress"
            alert.informativeText = "Quitting Midframe now will interrupt the active update."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Anyway")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        quitInProgress = true
        Task {
            await model.stop()
            NSApp.terminate(nil)
        }
    }

    // MARK: Settings window

    private func showSettings() {
        closeMenuPanel()
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(model: model))
            let window = NSWindow(contentViewController: host)
            window.delegate = self
            window.title = "Midframe"
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            let contentSize = host.view.fittingSize
            window.setContentSize(contentSize)
            let frameName = "MidframeSettingsV3"
            if window.setFrameUsingName(frameName, force: true) {
                let restoredFrame = window.frame
                window.setContentSize(contentSize)
                window.setFrameTopLeftPoint(NSPoint(x: restoredFrame.minX, y: restoredFrame.maxY))
            } else {
                window.center()
            }
            window.setFrameAutosaveName(frameName)
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        if settingsWindow?.isMiniaturized == true { settingsWindow?.deminiaturize(nil) }
        settingsWindow?.makeKeyAndOrderFront(nil)
        updateSettingsVisibility()
    }

    func showDumpInspector(selecting url: URL? = nil) {
        closeMenuPanel()
        let view = DumpInspectorView(model: model, directory: AppModel.defaultDumpDirectory,
                                     selectionRequest: .init(url: url)) { [weak model] url in
            model?.frameDumpDidDelete(url)
        }
        if let host = dumpInspectorWindow?.contentViewController as? NSHostingController<DumpInspectorView> {
            host.rootView = view
        } else {
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Frame Dump Inspector"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 820, height: 560)
            window.setContentSize(NSSize(width: 1080, height: 720))
            window.center()
            dumpInspectorWindow = window
            dumpInspectorCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let observer = self.dumpInspectorCloseObserver {
                        NotificationCenter.default.removeObserver(observer)
                        self.dumpInspectorCloseObserver = nil
                    }
                    self.dumpInspectorWindow?.contentViewController = nil
                    self.dumpInspectorWindow = nil
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        if dumpInspectorWindow?.isMiniaturized == true { dumpInspectorWindow?.deminiaturize(nil) }
        dumpInspectorWindow?.makeKeyAndOrderFront(nil)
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
