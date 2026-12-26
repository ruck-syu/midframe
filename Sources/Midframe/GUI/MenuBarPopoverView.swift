import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    let quit: () -> Void

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let panelShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        glassControls
            .background(.regularMaterial, in: panelShape)
            .overlay { panelShape.strokeBorder(.primary.opacity(0.12), lineWidth: 1 / displayScale) }
            .fixedSize()
    }

    @ViewBuilder
    private var glassControls: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 2) {
                panelContent
            }
        } else {
            panelContent
        }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if model.needsPermission { permissionCard }
            if let notice = model.updater.rollbackNotice {
                updateNoticeCard(
                    title: "Update Rolled Back",
                    message: notice,
                    symbol: "arrow.uturn.backward.circle.fill",
                    tint: .orange,
                    openAction: openAboutSettings,
                    dismissAction: model.updater.dismissRollbackNotice
                )
            } else if case .failed = model.updater.phase {
                updateNoticeCard(
                    title: "Update Failed",
                    message: "Open About to view details or try again.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .red,
                    openAction: openAboutSettings,
                    dismissAction: model.updater.dismissError
                )
            }
            if model.running {
                MenuBarTelemetryCard(telemetry: model.telemetry, mode: model.mode,
                                     steadyPacing: model.content.steadyPacing, copyAudioDelay: model.copyAudioDelay)
            }
            targetCard
            quickControls
            footer
            AboutButton(updater: model.updater, action: openAboutSettings)
        }
        .padding(12)
        .frame(width: 348)
    }

    private var header: some View {
        let scale = model.renderScale
        return HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.forward.dottedline")
                .font(.system(size: 18, weight: .medium))
                .accessibilityHidden(true)
            Text("Midframe")
                .font(.headline.bold())
                .lineLimit(1)
                .fixedSize()
            statusPill
                .lineLimit(1)
                .fixedSize()
            if scale != .native {
                infoPill("\(scale.shortLabel)", symbol: "arrow.up.left.and.arrow.down.right")
                    .accessibilityLabel("Resolution Scale, \(scale.label)")
                    .help("Resolution Scale: \(scale.label)")
            }
            Spacer(minLength: 0)
            iconButton("Settings…", symbol: "gearshape", action: openSettings)
            iconButton("Quit Midframe", symbol: "power", action: quit)
        }
    }

    private var statusPill: some View {
        let (title, color): (String, Color) = switch model.statusKind {
        case .idle: ("Idle", .secondary)
        case .starting: (model.running ? "Restarting" : "Starting", .yellow)
        case .running: ("Running", .green)
        case .permission: ("Permission", .orange)
        case .error: ("Error", .red)
        }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(title)
                .lineLimit(1)
                .fixedSize()
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .menuBarGlassPill(tint: color.opacity(0.12))
        .help(model.status)
    }

    private var permissionCard: some View {
        MenuBarCard {
            VStack(alignment: .leading, spacing: 8) {
                Label("Screen Recording Required", systemImage: "lock.shield.fill")
                    .font(.subheadline.weight(.semibold))
                Text("Allow Midframe in Screen & System Audio Recording, then quit and reopen Midframe.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Button("Open System Settings", action: model.requestPermission)
                            .buttonStyle(VibrantGlassActionButtonStyle(color: Color(red: 0.02, green: 0.37, blue: 0.82)))
                        Button("Relaunch", action: model.relaunchApp)
                            .menuBarGlassButton(fallback: .bordered)
                        Button("Check Again", action: refreshTargets)
                            .menuBarGlassButton(fallback: .bordered)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Button("Open System Settings", action: model.requestPermission)
                            .buttonStyle(VibrantGlassActionButtonStyle(color: Color(red: 0.02, green: 0.37, blue: 0.82)))
                        HStack(spacing: 6) {
                            Button("Relaunch", action: model.relaunchApp)
                                .menuBarGlassButton(fallback: .bordered)
                            Button("Check Again", action: refreshTargets)
                                .menuBarGlassButton(fallback: .bordered)
                        }
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func updateNoticeCard(
        title: String, message: String, symbol: String, tint: Color,
        openAction: @escaping () -> Void, dismissAction: @escaping () -> Void
    ) -> some View {
        MenuBarCard {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Button(action: openAction) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.caption.weight(.semibold))
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(action: dismissAction) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss notice")
                .help("Dismiss")
            }
        }
    }

    private var targetCard: some View {
        MenuBarCard {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("Capture")
                        .fixedSize()
                        .accessibilityHidden(true)

                    Picker("Capture target", selection: $model.targetKind) {
                        Text("App").tag(AppModel.TargetKind.app)
                        Text("Display").tag(AppModel.TargetKind.display)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }

                HStack(spacing: 6) {
                    Group {
                        if model.targetKind == .app, let icon = model.currentTargetApp?.icon {
                            Image(nsImage: icon)
                        } else {
                            Image(systemName: model.targetKind == .app ? "macwindow" : "display")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)

                    Spacer(minLength: 0)
                    iconButton("Refresh capture targets", symbol: "arrow.clockwise", action: refreshTargets)

                    if model.targetKind == .app {
                        appPicker
                    } else {
                        displayPicker
                    }
                }
                if model.targetKind == .app, let app = model.currentTargetApp, app.windows.count > 1 {
                    HStack(spacing: 8) {
                        Text("Window")
                            .fixedSize()
                            .accessibilityHidden(true)

                        Picker("Window", selection: $model.selectedWindow) {
                            Text("Automatic").tag(CGWindowID(0))
                            ForEach(app.windows) { window in
                                let title = window.title.isEmpty ? "Untitled window" : window.title
                                let name = title.count > 40 ? String(title.prefix(39)) + "…" : title
                                Text(window.onScreen ? name : "\(name) · Other desktop")
                                    .tag(window.windowID)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                let showsAutoStart = model.targetKind == .app && model.autoStartForSelectedApp
                if model.hasSavedProfileForCurrentTarget || showsAutoStart {
                    HStack(spacing: 6) {
                        if model.hasSavedProfileForCurrentTarget {
                            infoPill("Saved profile", symbol: "bookmark.fill")
                        }
                        if showsAutoStart {
                            infoPill("Auto", symbol: "bolt.fill")
                                .accessibilityLabel("Auto-start on launch")
                                .help("Auto-start when app launches")
                        }
                    }
                }
            }
            .controlSize(.small)
            .disabled(model.running || model.busy)
        }
    }

    private func infoPill(_ title: LocalizedStringKey, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .menuBarGlassPill()
    }

    private var appPicker: some View {
        Picker("App", selection: $model.selectedApp) {
            if model.currentTargetApp == nil {
                let name = model.selectedApp.replacingOccurrences(of: "name:", with: "")
                Text(name.isEmpty ? "No app selected" : "\(name) (not running)").tag(model.selectedApp)
            }
            ForEach(model.apps) { app in
                Text(app.onCurrentDesktop ? app.name : "\(app.name) · Other desktop").tag(app.key)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .disabled(model.apps.isEmpty)
    }

    private var displayPicker: some View {
        Picker("Display", selection: $model.selectedDisplay) {
            if model.currentTargetDisplay == nil {
                Text("No display selected").tag(model.selectedDisplay)
            }
            ForEach(model.displays) { display in
                Text("\(display.name) · \(display.hz) Hz").tag(display.displayID)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .disabled(model.displays.isEmpty)
    }

    private var quickControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                segmentedPickerRow("Content", selection: $model.content) {
                    Text("Games").tag(ContentType.games)
                    Text("Anime").tag(ContentType.anime)
                    Text("Video").tag(ContentType.video)
                }
                segmentedPickerRow("Frame rate", selection: $model.mode) {
                    ForEach(AppModel.Mode.allCases) { mode in
                        Text(mode == .off ? "Off" : mode.label).tag(mode)
                    }
                }
                segmentedPickerRow("Scale", selection: $model.renderScale) {
                    ForEach(RenderScale.allCases) { scale in
                        Text(scale.shortLabel).tag(scale)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text("HUD")
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                Text("\(model.hudStyle.label) · \(model.hudCorner.label)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Toggle("HUD", isOn: $model.showHUD)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .fixedSize()
            }

            if model.developerToolsEnabled {
                HStack(spacing: 8) {
                    if model.running {
                        Button("Dump Frame", action: model.captureFrameDump)
                            .menuBarGlassButton(fallback: .bordered)
                            .disabled(!model.canCaptureFrameDump)
                            .fixedSize()
                    }
                    if model.lastDumpURL != nil {
                        Button("Reveal Dump", action: model.revealLastDump)
                            .buttonStyle(.borderless)
                            .fixedSize()
                    }
                    Button("Inspect", action: model.openDumpInspector)
                        .buttonStyle(.borderless)
                        .fixedSize()
                    Spacer(minLength: 0)
                    if let status = model.dumpStatus {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(status)
                    }
                }
            }
        }
        .font(.caption)
        .controlSize(.small)
    }

    private func segmentedPickerRow<Selection: Hashable, Options: View>(
        _ title: LocalizedStringKey, selection: Binding<Selection>, @ViewBuilder options: () -> Options
    ) -> some View {
        GridRow {
            Text(title)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
            Picker(title, selection: selection, content: options)
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let warning = model.hotkeyWarning {
                Label(warning, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.statusKind == .error {
                Text(model.status).font(.caption).foregroundStyle(.secondary)
            }
            startStopButton
                .disabled(!model.running && !model.canStart)
        }
    }

    private var startStopButton: some View {
        let color = model.running
            ? Color(red: 0.79, green: 0.06, blue: 0.22)
            : Color(red: 0.0, green: 0.49, blue: 0.31)
        return Button {
            Task { await model.toggle() }
        } label: {
            HStack(spacing: 8) {
                Label(model.running ? "Stop" : "Start", systemImage: model.running ? "stop.fill" : "play.fill")
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 0)
                Text(model.startStopShortcut.displayString)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.22), in: Capsule())
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(VibrantGlassActionButtonStyle(color: color))
        .controlSize(.large)
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuBarGlassButton(fallback: .borderless)
        .help(title)
    }

    private func openAboutSettings() {
        model.settingsTab = .about
        openSettings()
    }

    private func refreshTargets() {
        Task { await model.refreshTargets() }
    }
}

private struct AboutButton: View {
    @ObservedObject var updater: AppUpdater
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Label("About Midframe", systemImage: "info.circle")
                Spacer()
                statusLabel
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .font(.callout)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch updater.phase {
        case .checking:
            Text("Checking for updates…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .downloading:
            Text("Downloading update…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .installing:
            Text("Installing update…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed:
            Label("Update failed", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
        case .available:
            if let release = updater.available {
                Text("Update to \(release.version.string)")
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.accentColor)
            }
        case .idle, .current:
            if let release = updater.available {
                Text("Update to \(release.version.string)")
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.accentColor)
            } else if updater.rollbackNotice != nil {
                Label("Rolled back", systemImage: "arrow.uturn.backward.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct VibrantGlassActionButtonStyle: ButtonStyle {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled

    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        let isSmall = controlSize == .small
        let label = configuration.label
            .font(isSmall ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, isSmall ? 10 : 14)
            .padding(.vertical, isSmall ? 5 : 8)

        Group {
            if #available(macOS 26.0, *) {
                label
                    .glassEffect(.regular.tint(color.opacity(configuration.isPressed ? 0.85 : 0.7)).interactive(),
                                 in: Capsule())
                    .contentShape(Capsule())
            } else {
                label
                    .background {
                        Capsule()
                            .fill(color.opacity(configuration.isPressed ? 0.82 : 0.92))
                            .overlay {
                                Capsule().fill(.linearGradient(colors: [.white.opacity(0.18), .black.opacity(0.16)],
                                                               startPoint: .top, endPoint: .bottom))
                            }
                    }
                    .overlay {
                        Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1 / displayScale)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Capsule())
            }
        }
        .opacity(isEnabled ? 1 : 0.45)
        .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        .animation(.easeOut(duration: 0.12), value: isEnabled)
    }
}

private struct MenuBarTelemetryCard: View {
    @ObservedObject var telemetry: TelemetryModel
    let mode: AppModel.Mode
    let steadyPacing: Bool
    let copyAudioDelay: () -> Void

    var body: some View {
        let stats = telemetry.stats
        let latency = stats?.glassLatencyMs ?? 0
        let generated = stats.map { String(format: "%.0f fps", $0.drawnGeneratedFPS) } ?? "—"
        MenuBarCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    if let stats {
                        frameRateReadout(stats)
                    } else {
                        Text("Waiting for frames…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 4) {
                        if let reason = stats?.powerThrottle {
                            powerThrottlePill(reason)
                        }
                        FrameRateSparkline(output: telemetry.recentOutputFPS, source: telemetry.recentSourceFPS)
                            .frame(width: 84, height: 27)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 34)

                HStack(spacing: 6) {
                    metric("Latency", value: latency > 0 ? String(format: "%.0f ms", latency) : "—")
                    metric("Generated", value: generated)
                    if mode == .off {
                        metric("Engine", value: "Off")
                    } else if let stats, stats.neuralMs > 0 {
                        metric("Model", value: String(format: "%.1f ms", stats.neuralMs))
                    } else {
                        metric("Model", value: "Neural")
                    }
                }

                if steadyPacing {
                    let delay = stats?.delayMs ?? 0
                    let showDelay = delay >= 1
                    // Reserve the row so crossing the display threshold keeps the panel height stable.
                    audioDelayPill(delay)
                        .opacity(showDelay ? 1 : 0)
                        .disabled(!showDelay)
                        .accessibilityHidden(!showDelay)
                }
            }
        }
    }

    private func frameRateReadout(_ stats: Stats.Snapshot) -> some View {
        let source = String(format: "%.0f", stats.sourceFPS)
        let output = String(format: "%.0f", stats.outputFPS)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(source)
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .trailing)
            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
            Text(output)
                .fontWeight(.bold)
                .frame(width: 54, alignment: .trailing)
            Text("fps").font(.caption).foregroundStyle(.secondary)
        }
        .font(.system(size: 27, weight: .medium))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Source \(source) frames per second, output \(output) frames per second")
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.weight(.semibold)).monospacedDigit()
        }
        .lineLimit(1, reservesSpace: true)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    private func powerThrottlePill(_ reason: String) -> some View {
        Label {
            Text(reason)
        } icon: {
            Image(systemName: reason == "Thermal" ? "thermometer.medium" : "bolt.badge.clock")
                .foregroundStyle(.orange)
        }
        .font(.caption2.weight(.medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .menuBarGlassPill(tint: .orange.opacity(0.16))
        .accessibilityLabel("Efficiency protection active. \(reason)")
        .help("Efficiency protection is active")
    }

    private func audioDelayPill(_ delay: Double) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform").foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(String(format: "Audio delay +%.0f ms", delay))
                .monospacedDigit()
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: copyAudioDelay) {
                Label(telemetry.copiedAudioDelay ? "Copied" : "Copy",
                      systemImage: telemetry.copiedAudioDelay ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(telemetry.copiedAudioDelay ? Color.green : Color.primary)
                    .frame(width: 56, alignment: .trailing)
            }
            .buttonStyle(.borderless)
            .help("Copy audio delay in milliseconds")
        }
        .font(.caption.weight(.medium))
        .frame(height: 16)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .menuBarGlassPill(tint: .orange.opacity(0.12))
    }
}

private struct MenuBarCard<Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        content
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.05), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 1 / displayScale) }
    }
}

private extension View {
    @ViewBuilder
    func menuBarGlassButton<Fallback: PrimitiveButtonStyle>(fallback: Fallback) -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(fallback)
        }
    }

    @ViewBuilder
    func menuBarGlassPill(tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular.tint(tint), in: Capsule())
        } else if let tint {
            background(tint, in: Capsule())
        } else {
            background(.quaternary, in: Capsule())
        }
    }
}

private struct FrameRateSparkline: View {
    let output: [Double]
    let source: [Double]

    var body: some View {
        Canvas { context, size in
            let peak = max(output.max() ?? 0, source.max() ?? 0, 1)
            let plot = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 2)
            let style = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            context.stroke(path(for: source, peak: peak, in: plot),
                           with: .color(.secondary.opacity(0.45)), style: style)
            context.stroke(path(for: output, peak: peak, in: plot),
                           with: .color(.accentColor), style: style)
        }
    }

    private func path(for values: [Double], peak: Double, in plot: CGRect) -> Path {
        guard values.count >= 2 else { return Path() }
        let step = plot.width / CGFloat(values.count - 1)
        return Path { path in
            for (index, value) in values.enumerated() {
                let point = CGPoint(x: plot.minX + CGFloat(index) * step,
                                    y: plot.maxY - CGFloat(value / peak) * plot.height)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
    }
}
