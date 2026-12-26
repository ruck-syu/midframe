import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    private var selectedTab: Tab { model.settingsTab }

    enum Tab: String, CaseIterable, Identifiable {
        case general = "General"
        case display = "HUD & Display"
        case shortcuts = "Shortcuts"
        case about = "About"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .display: "display"
            case .shortcuts: "keyboard"
            case .about: "info.circle"
            }
        }

        var tint: Color {
            switch self {
            case .general: .blue
            case .display: .indigo
            case .shortcuts: .orange
            case .about: .teal
            }
        }

        var subtitle: String {
            switch self {
            case .general: "Choose what Midframe captures and how it generates frames."
            case .display: "Set up the on-screen HUD and HDR output."
            case .shortcuts: "Set global shortcuts for frame generation, the HUD, and frame dumps."
            case .about: "Frame generation for games, anime and video on Apple silicon."
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(width: 680, height: 540)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var sidebar: some View {
        sidebarControls
            .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var sidebarControls: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 2) { sidebarContent }
        } else {
            sidebarContent
        }
    }

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.forward.dottedline")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 38, height: 38)
                    .settingsGlass(in: RoundedRectangle(cornerRadius: 11),
                                   tint: .accentColor.opacity(0.17))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Midframe").font(.headline.bold())
                    statusPill
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 4) {
                ForEach(Tab.allCases) { tab in
                    sidebarButton(tab)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Settings sections")

            Spacer(minLength: 0)
            sidebarFooter
        }
        .padding(.horizontal, 14)
        .padding(.top, 38)
        .padding(.bottom, 16)
        .frame(width: 200)
    }

    private func sidebarButton(_ tab: Tab) -> some View {
        let selected = selectedTab == tab
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button {
            model.settingsTab = tab
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(tab.tint.gradient, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text(tab.rawValue)
                    .font(.callout.weight(selected ? .semibold : .regular))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
            .settingsGlass(in: shape, isActive: selected, tint: .accentColor.opacity(0.22), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()

            HStack(spacing: 8) {
                if model.targetKind == .app {
                    appIcon(model.currentTargetApp, size: 24)
                } else {
                    Image(systemName: "display")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Capture target")
                        if model.targetKind == .app && model.autoStartForSelectedApp {
                            Image(systemName: "bolt.fill")
                                .accessibilityLabel("Auto-start on launch")
                                .help("Auto-start when app launches")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    Text(targetTitle)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .help(targetTitle)
            }
            .padding(.horizontal, 4)

            if !model.running, !model.busy, model.statusKind == .error {
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(model.status)
            }

            Button {
                Task { await model.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.running ? "stop.fill" : "play.fill")
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text(model.running ? "Stop" : "Start")
                        .fontWeight(.semibold)
                    Spacer(minLength: 0)
                    Text(model.startStopShortcut.displayString)
                        .font(.system(.caption, design: .monospaced, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
            }
            .settingsButtonStyle(prominent: true)
            .controlSize(.large)
            .tint(model.running ? .red : .accentColor)
            .keyboardShortcut(model.running ? nil : .defaultAction)
            .disabled(!model.running && !model.canStart)
            .help("Shortcut: \(model.startStopShortcut.displayString)")
        }
    }

    private var targetTitle: String {
        switch model.targetKind {
        case .app:
            if let app = model.currentTargetApp { return app.name }
            return model.selectedApp.isEmpty ? "Choose an app" : model.selectedApp.replacingOccurrences(of: "name:", with: "")
        case .display:
            return model.currentTargetDisplay?.name ?? "Choose a display"
        }
    }

    private var statusPill: some View {
        let status: (label: String, color: Color)
        if model.busy {
            let label = model.running ? "Restarting…" : model.status == "Stopped" ? "Stopping…" : "Starting…"
            status = (label, .orange)
        } else if model.running {
            status = ("Running", .green)
        } else if model.needsPermission {
            status = ("Permission needed", .orange)
        } else if model.statusKind == .error {
            status = ("Needs attention", .orange)
        } else {
            status = ("Idle", .gray)
        }

        return HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(status.label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.primary.opacity(0.06), in: Capsule())
        .help(model.status)
    }

    // MARK: Detail pane

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(selectedTab.rawValue)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(selectedTab.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if selectedTab != .about && model.needsPermission {
                    permissionCard
                }
                if selectedTab != .about && model.running {
                    SettingsTelemetryStrip(telemetry: model.telemetry, mode: model.mode,
                                           steadyPacing: model.content.steadyPacing, copyAudioDelay: model.copyAudioDelay)
                }

                switch selectedTab {
                case .general: generalTab
                case .display: displayTab
                case .shortcuts: shortcutsTab
                case .about:
                    HStack(spacing: 14) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable().frame(width: 80, height: 80)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Midframe").font(.title.bold())
                            if let version = model.updater.current, let build = model.updater.build {
                                Text("Version \(version.string) (build \(build))").textSelection(.enabled)
                            } else {
                                Text("Unversioned development build")
                            }
                            if let repository = model.updater.repository {
                                Link("Releases on GitHub", destination: repository.releases)
                            }
                        }
                    }
                    settingsSection("Software Updates") {
                        UpdateControls(updater: model.updater).padding(12)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 32)
            .padding(.bottom, 22)
        }
        .id(selectedTab)
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var permissionCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Allow screen recording")
                    .font(.headline)
                Text("Enable Midframe under Screen & System Audio Recording in System Settings, then reopen Midframe.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button("Open System Settings", action: model.requestPermission)
                        .settingsButtonStyle(prominent: true)
                    Button("Relaunch", action: model.relaunchApp)
                        .settingsButtonStyle()
                    Button("Check Again", action: refreshTargets)
                        .settingsButtonStyle()
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsGlass(in: RoundedRectangle(cornerRadius: 14), tint: .accentColor.opacity(0.08))
    }

    // MARK: General

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                sectionTitle("Content Mode")
                if #available(macOS 26.0, *) {
                    GlassEffectContainer(spacing: 2) { contentModeCards }
                } else {
                    contentModeCards
                }
            }

            settingsSection("Target") {
                settingsRow {
                    LabeledContent("Capture") {
                        segmentedPicker("Capture", selection: $model.targetKind) {
                            Text("App window").tag(AppModel.TargetKind.app)
                            Text("Whole display").tag(AppModel.TargetKind.display)
                        }
                    }
                    .disabled(model.running || model.busy)
                }

                rowDivider

                settingsRow {
                    if model.targetKind == .app {
                        appPicker
                    } else {
                        displayPicker
                    }
                }

                if model.targetKind == .app, let app = model.currentTargetApp, app.windows.count > 1 {
                    rowDivider
                    settingsRow {
                        LabeledContent("Window") {
                            Picker("Window", selection: $model.selectedWindow) {
                                Text("Best window (automatic)").tag(CGWindowID(0))
                                ForEach(app.windows) { window in
                                    Text(windowLabel(window)).tag(window.windowID)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 235, alignment: .trailing)
                        }
                        .disabled(model.running || model.busy)
                    }
                }

                if model.targetKind == .app {
                    rowDivider
                    settingsRow {
                        LabeledContent("Auto-start when app launches") {
                            settingsSwitch("Auto-start when app launches", isOn: $model.autoStartForSelectedApp)
                        }
                        .disabled(model.selectedApp.isEmpty)
                    }
                }

                rowDivider

                settingsRow {
                    LabeledContent("Remember settings per app") {
                        HStack(spacing: 8) {
                            if model.hasSavedProfileForCurrentTarget {
                                Text("Saved")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.primary.opacity(0.06), in: Capsule())
                                Button("Reset", action: model.resetCurrentProfile)
                                    .controlSize(.small)
                            }

                            settingsSwitch("Remember settings per app", isOn: $model.perAppProfilesEnabled)
                        }
                    }
                }
            }

            settingsSection("Output") {
                settingsRow {
                    LabeledContent("Frame rate") {
                        segmentedPicker("Frame rate", selection: $model.mode) {
                            ForEach(AppModel.Mode.allCases) { mode in
                                Text(mode == .off ? "Off" : mode.label).tag(mode)
                            }
                        }
                    }
                }

                rowDivider

                settingsRow {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Resolution Scale") {
                            Picker("Resolution Scale", selection: $model.renderScale) {
                                ForEach(RenderScale.allCases) { scale in
                                    Text(scale.label).tag(scale)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .controlSize(.small)
                        }
                        Text(model.content == .games
                             ? "On Retina, 75% renders 44% fewer pixels. Try 67% for demanding games."
                             : "Lower scales reduce GPU load with a softer image.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 3)
                }

                rowDivider

                settingsRow {
                    LabeledContent {
                        settingsSwitch("Keep Neural Engine warm (Games, plugged in)", isOn: $model.keepANEWarm)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keep Neural Engine warm (Games, plugged in)")
                            Text("Reduces inference latency in 30 fps games. Pauses on battery or under thermal pressure.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }

            settingsSection("Application") {
                settingsRow {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Launch at Login") {
                            settingsSwitch("Launch at Login", isOn: Binding(
                                get: { model.launchAtLogin },
                                set: model.setLaunchAtLogin
                            ))
                        }
                        .disabled(!model.canSetLaunchAtLogin)

                        if let note = model.launchAtLoginStatusNote {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if model.launchAtLoginRequiresApproval {
                            Button("Open Login Items…") {
                                SMAppService.openSystemSettingsLoginItems()
                            }
                            .settingsButtonStyle()
                            .controlSize(.small)
                            .padding(.top, 2)
                        }
                    }
                }

                rowDivider

                settingsRow {
                    LabeledContent {
                        settingsSwitch("Developer tools", isOn: $model.developerToolsEnabled)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Developer tools")
                            Text("Show frame dump controls, diagnostics overlay, and dump shortcut.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private var contentModeCards: some View {
        HStack(spacing: 10) {
            contentModeCard(.games, title: "Games", symbol: "gamecontroller.fill", subtitle: "Lowest latency", tint: .blue)
            contentModeCard(.anime, title: "Anime", symbol: "sparkles.tv.fill", subtitle: "Smooth pans", tint: .indigo)
            contentModeCard(.video, title: "Video", symbol: "film.fill", subtitle: "Steady A/V", tint: .teal)
        }
    }

    private func contentModeCard(
        _ content: ContentType, title: String, symbol: String, subtitle: String, tint: Color
    ) -> some View {
        let selected = model.content == content
        let shape = RoundedRectangle(cornerRadius: 12)
        return Button {
            model.content = content
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(tint)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(tint)
                    }
                }
                .frame(height: 19)
                .accessibilityHidden(true)

                Text(title).font(.callout.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
            .settingsGlass(in: shape, tint: selected ? tint.opacity(0.26) : nil, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var appPicker: some View {
        let selectedApp = model.currentTargetApp
        let placeholder = model.selectedApp.isEmpty
            ? (model.apps.isEmpty ? "No apps found" : "Choose an app")
            : "\(targetTitle) (not running)"

        return LabeledContent("App") {
            HStack(spacing: 8) {
                refreshButton

                Menu {
                    Picker("App", selection: $model.selectedApp) {
                        if selectedApp == nil {
                            Text(placeholder).tag(model.selectedApp)
                        }
                        ForEach(model.apps) { app in
                            Label {
                                Text(app.onCurrentDesktop ? app.name : "\(app.name) · Other desktop")
                            } icon: {
                                appMenuIcon(app)
                            }
                            .tag(app.key)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 5) {
                        appMenuIcon(selectedApp)
                            .accessibilityHidden(true)
                        Text(selectedApp?.name ?? placeholder).lineLimit(1)
                        if selectedApp?.onCurrentDesktop == false {
                            Text("Other desktop")
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.primary.opacity(0.08), in: Capsule())
                                .fixedSize()
                        }
                    }
                }
                .menuStyle(.button)
                .frame(maxWidth: 230, alignment: .trailing)
                .disabled(model.running || model.busy || model.apps.isEmpty)
            }
        }
    }

    private func appMenuIcon(_ app: AppModel.TargetApp?) -> Image {
        guard let icon = app?.icon else { return Image(systemName: "macwindow") }
        return Image(nsImage: icon)
    }

    private func appIcon(_ app: AppModel.TargetApp?, size: CGFloat) -> some View {
        Group {
            if let icon = app?.icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: "macwindow")
                    .font(.system(size: size * 0.65))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var displayPicker: some View {
        LabeledContent("Display") {
            HStack(spacing: 8) {
                refreshButton

                Picker("Display", selection: $model.selectedDisplay) {
                    if model.currentTargetDisplay == nil {
                        Text(model.displays.isEmpty ? "No displays found" : "Choose a display")
                            .tag(model.selectedDisplay)
                    }
                    ForEach(model.displays) { display in
                        Text("\(display.name) · \(Int(display.size.width))×\(Int(display.size.height)) · \(display.hz) Hz")
                            .tag(display.displayID)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 230, alignment: .trailing)
                .disabled(model.running || model.busy || model.displays.isEmpty)
            }
        }
    }

    private var refreshButton: some View {
        Button(action: refreshTargets) {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        .disabled(model.running || model.busy)
        .accessibilityLabel("Refresh targets")
        .help("Refresh targets")
    }

    private func refreshTargets() {
        Task { await model.refreshTargets() }
    }

    private func windowLabel(_ window: AppModel.TargetWindow) -> String {
        let title = window.title.isEmpty ? "Untitled window" : window.title
        let shortTitle = title.count > 48 ? String(title.prefix(47)) + "…" : title
        let size = "\(Int(window.size.width))×\(Int(window.size.height))"
        return "\(shortTitle) · \(size)" + (window.onScreen ? "" : " · Other desktop")
    }

    // MARK: HUD and shortcuts

    private var displayTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                HUDPlacementPreview(corner: $model.hudCorner, style: model.hudStyle)
                Text("Click a corner to move the HUD.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 384)
            .frame(maxWidth: .infinity)

            settingsSection("On-screen HUD") {
                settingsRow {
                    LabeledContent("Show on-screen HUD") {
                        settingsSwitch("Show on-screen HUD", isOn: $model.showHUD)
                    }
                }

                rowDivider

                settingsRow {
                    LabeledContent("HUD style") {
                        segmentedPicker("HUD style", selection: $model.hudStyle) {
                            ForEach(HUDStyle.allCases) { style in Text(style.label).tag(style) }
                        }
                    }
                }
            }

            settingsSection("Display") {
                settingsRow {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("HDR / EDR") {
                            segmentedPicker("HDR / EDR", selection: $model.hdrMode) {
                                ForEach(HDRMode.allCases) { mode in Text(mode.label).tag(mode) }
                            }
                        }
                        Text("Preserves 10-bit HDR highlights on XDR displays. Auto enables HDR only on HDR-capable screens.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if model.developerToolsEnabled {
                settingsSection("Diagnostics") {
                    settingsRow {
                        LabeledContent("Debug Overlay") {
                            Picker("Debug Overlay", selection: $model.debugView) {
                                ForEach(DebugView.allCases) { view in Text(view.label).tag(view) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .controlSize(.small)
                        }
                    }

                    rowDivider

                    settingsRow {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Button("Capture Frame Dump", action: model.captureFrameDump)
                                    .settingsButtonStyle()
                                    .disabled(!model.canCaptureFrameDump)
                                if model.lastDumpURL != nil {
                                    Button("Reveal in Finder", action: model.revealLastDump)
                                        .settingsButtonStyle()
                                }
                                Button("Inspect Dumps…", action: model.openDumpInspector)
                                    .settingsButtonStyle()
                            }
                            .controlSize(.small)

                            if let status = model.dumpStatus {
                                Text(status)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private var shortcutsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsSection("Global Shortcuts") {
                settingsRow {
                    LabeledContent("Start / Stop Frame Generation") {
                        ShortcutRecorderView(actionName: "Start or Stop Frame Generation",
                                             shortcut: model.startStopShortcut, allowClear: false,
                                             isRecordingGlobally: $model.isRecordingShortcut,
                                             conflictMessage: $model.shortcutConflictMessage,
                                             onRecord: model.setStartStopShortcut)
                    }
                }

                rowDivider

                settingsRow {
                    LabeledContent("Toggle On-Screen HUD") {
                        ShortcutRecorderView(actionName: "Toggle On-Screen HUD",
                                             shortcut: model.toggleHUDShortcut, allowClear: true,
                                             isRecordingGlobally: $model.isRecordingShortcut,
                                             conflictMessage: $model.shortcutConflictMessage,
                                             onRecord: { model.setToggleHUDShortcut($0) },
                                             onClear: { model.setToggleHUDShortcut(nil) })
                    }
                }

                if model.developerToolsEnabled {
                    rowDivider

                    settingsRow {
                        LabeledContent("Capture frame dump") {
                            ShortcutRecorderView(actionName: "Capture frame dump",
                                                 shortcut: model.dumpShortcut, allowClear: true,
                                                 isRecordingGlobally: $model.isRecordingShortcut,
                                                 conflictMessage: $model.shortcutConflictMessage,
                                                 onRecord: { model.setDumpShortcut($0) },
                                                 onClear: { model.setDumpShortcut(nil) })
                        }
                    }
                }
            }

            if let warning = model.hotkeyWarning {
                Label {
                    Text(warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            }

            Text("Global shortcuts work inside fullscreen games without Accessibility permission.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button("Reset to Defaults", action: model.resetShortcuts)
                .settingsButtonStyle()
                .disabled(model.isRecordingShortcut)
        }
    }

    // MARK: Settings controls

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return VStack(alignment: .leading, spacing: 7) {
            sectionTitle(title)
            VStack(spacing: 0, content: content)
                .labeledContentStyle(SettingsRowLabeledContentStyle())
                .background(.primary.opacity(0.035), in: shape)
                .overlay {
                    shape.strokeBorder(.primary.opacity(0.07))
                        .allowsHitTesting(false)
                }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private var rowDivider: some View {
        Divider().padding(.horizontal, 12)
    }

    private func settingsRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
    }

    private func settingsSwitch(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
    }

    private func segmentedPicker<Selection: Hashable, Content: View>(
        _ title: String, selection: Binding<Selection>, @ViewBuilder content: () -> Content
    ) -> some View {
        Picker(title, selection: selection, content: content)
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 218, alignment: .trailing)
    }
}

private struct SettingsRowLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            configuration.content
        }
    }
}

private extension View {
    @ViewBuilder
    func settingsGlass<S: Shape>(
        in shape: S, isActive: Bool = true, tint: Color? = nil, interactive: Bool = false
    ) -> some View {
        if #available(macOS 26.0, *) {
            let glass = tint.map { Glass.regular.tint($0) } ?? .regular
            glassEffect(isActive ? glass.interactive(interactive) : .identity, in: shape)
        } else {
            background {
                if isActive {
                    shape.fill(.ultraThinMaterial)
                        .overlay { shape.fill(tint ?? .clear) }
                        .overlay { shape.stroke(.primary.opacity(0.08)) }
                }
            }
        }
    }

    @ViewBuilder
    func settingsButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}

private struct SettingsTelemetryStrip: View {
    @ObservedObject var telemetry: TelemetryModel
    let mode: AppModel.Mode
    let steadyPacing: Bool
    let copyAudioDelay: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let stats = telemetry.stats {
                readout(stats)
            } else {
                Label("Waiting for frames…", systemImage: "waveform.path")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsGlass(in: RoundedRectangle(cornerRadius: 14), tint: .accentColor.opacity(0.07))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live telemetry")
    }

    private func readout(_ stats: Stats.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    frameRateReadout(stats)
                    Spacer(minLength: 0)
                    metrics(stats)
                }
                VStack(alignment: .leading, spacing: 8) {
                    frameRateReadout(stats)
                    metrics(stats)
                }
            }

            if steadyPacing && stats.delayMs.isFinite && stats.delayMs > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("Audio delay")
                    Text(String(format: "+%.0f ms", stats.delayMs))
                        .fontWeight(.semibold)
                        .monospacedDigit()
                    Spacer()
                    Button(action: copyAudioDelay) {
                        Label(telemetry.copiedAudioDelay ? "Copied" : "Copy",
                              systemImage: telemetry.copiedAudioDelay ? "checkmark" : "doc.on.doc")
                            .frame(minWidth: 52)
                    }
                    .settingsButtonStyle()
                    .controlSize(.small)
                    .accessibilityLabel(telemetry.copiedAudioDelay ? "Audio delay copied" : "Copy audio delay")
                    .help("Copy the audio delay in milliseconds")
                }
                .font(.caption)
            }
        }
    }

    private func frameRateReadout(_ stats: Stats.Snapshot) -> some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(String(format: "%.0f → %.0f", stats.sourceFPS, stats.outputFPS))
                    .font(.system(.title3, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                Text("fps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Source to output frame rate")
            .accessibilityValue(String(format: "%.0f to %.0f frames per second", stats.sourceFPS, stats.outputFPS))

            sparkline
                .frame(minWidth: 30, maxWidth: 76)
                .frame(height: 24)
                .accessibilityHidden(true)
        }
    }

    private func metrics(_ stats: Stats.Snapshot) -> some View {
        HStack(spacing: 10) {
            metric("Latency", stats.glassLatencyMs < 0.5 ? "—" : String(format: "%.0f ms", stats.glassLatencyMs))
            metric("Generated", String(format: "%.0f fps", stats.drawnGeneratedFPS))
            if mode != .off {
                metric("Model", stats.neuralMs > 0 ? String(format: "%.1f ms", stats.neuralMs) : "—")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.callout.weight(.medium).monospacedDigit())
                .fixedSize(horizontal: true, vertical: false)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(minWidth: 52, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private var sparkline: some View {
        let source = telemetry.recentSourceFPS
        let output = telemetry.recentOutputFPS
        let scale = max(source.max() ?? 0, output.max() ?? 0, 1)
        return Canvas { context, size in
            func plot(_ values: [Double], color: Color, lineWidth: CGFloat) {
                guard values.count >= 2 else { return }
                var path = Path()
                for (index, value) in values.enumerated() {
                    let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
                    let y = 2 + (size.height - 4) * (1 - value / scale)
                    let point = CGPoint(x: x, y: y)
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            }

            plot(source, color: .secondary.opacity(0.65), lineWidth: 1)
            plot(output, color: .accentColor, lineWidth: 1.5)
        }
        .help("Recent frame rates. Accent shows output, gray shows source.")
    }
}

private struct HUDPlacementPreview: View {
    @Binding var corner: HUDCorner
    let style: HUDStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let frameShape = RoundedRectangle(cornerRadius: 13)
    private let menuBarHeight: CGFloat = 16
    private let inset: CGFloat = 11

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                wallpaper

                VStack(spacing: 0) {
                    previewMenuBar
                    HStack(spacing: 0) {
                        cornerButton(.topLeft)
                        cornerButton(.topRight)
                    }
                    HStack(spacing: 0) {
                        cornerButton(.bottomLeft)
                        cornerButton(.bottomRight)
                    }
                }

                let width: CGFloat = style == .compact ? 124 : 152
                let height: CGFloat = style == .compact ? 22 : 34
                sampleHUD
                    .frame(width: width, height: height)
                    .settingsGlass(in: Capsule())
                    .position(
                        x: isLeft(corner) ? inset + width / 2 : geometry.size.width - inset - width / 2,
                        y: isTop(corner) ? menuBarHeight + inset + height / 2 : geometry.size.height - inset - height / 2
                    )
                    .animation(reduceMotion ? nil : .snappy, value: corner)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .environment(\.colorScheme, .dark)
            .clipShape(frameShape)
            .overlay { frameShape.strokeBorder(.white.opacity(0.17)).allowsHitTesting(false) }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("HUD placement")
    }

    private var wallpaper: some View {
        LinearGradient(colors: [Color(red: 0.19, green: 0.31, blue: 0.46),
                                Color(red: 0.12, green: 0.19, blue: 0.36),
                                Color(red: 0.08, green: 0.14, blue: 0.26)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                RadialGradient(colors: [Color(red: 0.26, green: 0.57, blue: 0.64).opacity(0.84), .clear],
                               center: .bottomTrailing, startRadius: 4, endRadius: 320)
            }
            .accessibilityHidden(true)
    }

    private var previewMenuBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "apple.logo")
            Spacer()
            Image(systemName: "wifi")
            Image(systemName: "battery.100percent")
        }
        .font(.system(size: 7, weight: .medium))
        .foregroundStyle(.white.opacity(0.68))
        .padding(.horizontal, 9)
        .frame(height: menuBarHeight)
        .background(.black.opacity(0.2))
        .accessibilityHidden(true)
    }

    private func cornerButton(_ choice: HUDCorner) -> some View {
        Button {
            corner = choice
        } label: {
            Image(systemName: "viewfinder")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .padding(inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: Alignment(horizontal: isLeft(choice) ? .leading : .trailing,
                                            vertical: isTop(choice) ? .top : .bottom))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(choice.label)
        .accessibilityAddTraits(corner == choice ? .isSelected : [])
        .help(choice.label)
    }

    private var sampleHUD: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(.green).frame(width: 4, height: 4)
                Text("30 → 60 fps · 50 ms")
                    .fontWeight(.semibold)
            }
            if style == .detailed {
                Text("30 generated · 4.2 ms model")
                    .foregroundStyle(.white.opacity(0.82))
            }
        }
        .font(.system(size: 8, design: .monospaced))
        .foregroundStyle(.white)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
    }

    private func isLeft(_ corner: HUDCorner) -> Bool {
        corner == .topLeft || corner == .bottomLeft
    }

    private func isTop(_ corner: HUDCorner) -> Bool {
        corner == .topLeft || corner == .topRight
    }
}

private struct UpdateControls: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notice = updater.rollbackNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss", action: updater.dismissRollbackNotice)
                        .settingsButtonStyle()
                        .controlSize(.small)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    if let current = updater.current, updater.enabled {
                        Text("Installed version \(current.string)").fontWeight(.medium)
                        if let date = updater.lastCheck {
                            Text("Last checked \(date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Updates unavailable in this build").fontWeight(.medium)
                        Text(updater.current == nil ? "Updates require a versioned release build."
                                                    : "This build has no release channel configured.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if updater.enabled {
                    if updater.canCancel {
                        Button("Cancel", action: updater.cancel)
                            .settingsButtonStyle()
                    }
                    Button("Check for Updates") { updater.check() }
                        .settingsButtonStyle()
                        .disabled(updater.busy)
                }
            }
            if updater.enabled {
                Toggle("Automatically check for updates", isOn: $updater.automaticChecks)
            }
            switch updater.phase {
            case .idle, .available:
                EmptyView()
            case .checking:
                ProgressView("Checking for updates…").controlSize(.small)
            case .current:
                Label("Midframe is up to date.", systemImage: "checkmark.circle")
            case .failed(let message):
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(message)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss", action: updater.dismissError)
                        .settingsButtonStyle()
                        .controlSize(.small)
                }
                .padding(10)
                .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            case .downloading(let bytes):
                if let total = updater.available?.size, total > 0 {
                    let fraction = min(1, max(0, Double(bytes) / Double(total)))
                    ProgressView(value: fraction) {
                        Text("Downloading \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                    } currentValueLabel: {
                        Text("\(formatted(bytes)) of \(formatted(total))").monospacedDigit()
                    }
                    .progressViewStyle(.linear)
                } else {
                    ProgressView("Downloading update…").controlSize(.small)
                }
            case .installing:
                ProgressView("Verifying and installing…").controlSize(.small)
            }
            if let release = updater.available {
                Divider()
                Text("Midframe \(release.version.string) is available").font(.headline)
                if !updater.busy {
                    Button("Download & Install", action: updater.install)
                        .settingsButtonStyle(prominent: true)
                    Text("Midframe will stop frame generation and relaunch.").font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: release.notes.isEmpty ? "No release notes provided." : release.notes)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatted(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
