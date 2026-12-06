import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    private var shouldPollTargets: Bool { model.settingsVisible && !model.running }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if model.needsPermission {
                    permissionSection
                }
                targetSection
                modeSection
                overlaySection
            }
            .formStyle(.grouped)
            // A grouped Form scrolls and has no intrinsic height; give it room for every section.
            .frame(minHeight: model.needsPermission ? 860 : 700)

            Divider()
            footer
        }
        .frame(width: 480)
        .task(id: shouldPollTargets) {
            // Visibility and stop events refresh immediately. This task handles recurring refreshes.
            while !Task.isCancelled && shouldPollTargets {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, shouldPollTargets else { return }
                await model.refreshTargets()
            }
        }
    }

    // MARK: Sections

    private var permissionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label("Screen Recording permission needed", systemImage: "lock.shield")
                    .font(.headline)
                Text("Midframe captures the app or display you pick so it can generate frames. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen Midframe.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open System Settings") { model.requestPermission() }
                    Button("Check Again") { Task { await model.refreshTargets() } }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var targetSection: some View {
        Section {
            Picker("Capture", selection: $model.targetKind) {
                Text("App window").tag(AppModel.TargetKind.app)
                Text("Whole display").tag(AppModel.TargetKind.display)
            }
            .pickerStyle(.segmented)
            .disabled(model.running)

            if model.targetKind == .app {
                HStack {
                    Picker("App", selection: $model.selectedApp) {
                        if !model.selectedApp.isEmpty && !model.apps.contains(where: { $0.key == model.selectedApp }) {
                            Text("\(model.selectedApp.replacingOccurrences(of: "name:", with: "")) (not running)").tag(model.selectedApp)
                        }
                        ForEach(model.apps) { app in
                            HStack {
                                if let icon = app.icon {
                                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                                }
                                Text(app.onCurrentDesktop ? app.name : "\(app.name) · other desktop")
                            }
                            .tag(app.key)
                        }
                    }
                    .disabled(model.running)
                    Button {
                        Task { await model.refreshTargets() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh the list of apps")
                }
                if let app = model.apps.first(where: { $0.key == model.selectedApp }), app.windows.count > 1 {
                    Picker("Window", selection: $model.selectedWindow) {
                        Text("Best window (automatic)").tag(CGWindowID(0))
                        ForEach(app.windows) { w in
                            Text(windowLabel(w)).tag(w.windowID)
                        }
                    }
                    .disabled(model.running)
                }
            } else {
                Picker("Display", selection: $model.selectedDisplay) {
                    ForEach(model.displays) { d in
                        Text("\(d.name) — \(Int(d.size.width))×\(Int(d.size.height)), \(d.hz) Hz").tag(d.displayID)
                    }
                }
                .disabled(model.running)
            }
        } header: {
            Text("Target")
        } footer: {
            Text(model.targetKind == .app
                 ? "Lists apps on every desktop. The overlay follows the window when it moves or resizes, and appears when you switch to its desktop."
                 : "Generates frames for everything on the display. This costs more GPU time than a single window.")
        }
    }

    private func windowLabel(_ w: AppModel.TargetWindow) -> String {
        let title = w.title.isEmpty ? "Untitled window" : w.title
        let short = title.count > 48 ? String(title.prefix(47)) + "…" : title
        return "\(short) — \(Int(w.size.width))×\(Int(w.size.height))" + (w.onScreen ? "" : " · other desktop")
    }

    private var modeSection: some View {
        Group {
            Section {
                Picker("Content", selection: $model.content) {
                    ForEach(ContentType.allCases, id: \.self) { c in Text(c.label).tag(c) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Content")
            } footer: {
                Text(contentHelp)
            }

            Section {
                Picker("Frame rate", selection: $model.mode) {
                    ForEach(AppModel.Mode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $model.halfResolution) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Half resolution")
                        Text(model.content == .games
                             ? "Not used for games: they always run at native resolution."
                             : "About 4× less GPU work. The image is softer.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(model.content == .games)
                Picker("Engine", selection: $model.engine) {
                    ForEach(Engine.allCases, id: \.self) { e in Text(e.label).tag(e) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Output")
            } footer: {
                Text(modeHelp)
            }
        }
    }

    private var contentHelp: String {
        switch model.content {
        case .anime:
            return "Smooths camera pans and scrolling backgrounds. Character drawings are never morphed into in-betweens that were never drawn. Each drawing moves with the camera. Best with Auto (24 → 120 fps)."
        case .games:
            return "Interpolates all motion and keeps latency as low as possible. Always native resolution."
        case .video:
            return "Interpolates all motion and tolerates film grain and compression. The delay is kept steady, so set your player's audio delay once (shown below while running)."
        }
    }

    private var modeHelp: String {
        let engine = model.engine == .neural
            ? " Neural: a learned motion model on the Neural Engine, sharper on complex motion; switches to Classic by itself if your Mac can't keep up."
            : " Classic: GPU block matching."
        return modeText + engine
    }

    private var modeText: String {
        switch model.mode {
        case .off: return "Passthrough: shows the captured frames as they are. Useful for comparing."
        case .x2: return "Up to two frames per real frame, e.g. 60 → 120 fps. Adds about one source frame of delay."
        case .x3: return "Up to three frames per real frame, e.g. 40 → 120 fps. Adds about one source frame of delay."
        case .auto: return "A new frame on every display refresh, whatever the source frame rate (24 → 120, 40 → 120 …). Adds about one source frame of delay."
        }
    }

    private var overlaySection: some View {
        Section("Overlay") {
            Toggle("Show stats", isOn: $model.showHUD)
            Toggle("Tint by motion (debug)", isOn: $model.showFlow)
            LabeledContent("Start / stop shortcut") {
                Text("⌃⌥F").font(.body.monospaced()).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.running ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 8, height: 8)
                    Text(model.status)
                        .font(.callout)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                if let s = model.stats {
                    Text(statsLine(s))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if model.content != .games && s.delayMs > 0 {
                        Text(String(format: "Set your player's audio delay to +%.0f ms to keep lip sync.", s.delayMs))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            Button(model.running ? "Stop" : "Start") {
                Task { await model.toggle() }
            }
            .keyboardShortcut(.defaultAction)
            .controlSize(.large)
            .disabled(!model.running && !model.canStart)
        }
        .padding(16)
    }

    private func statsLine(_ s: Stats.Snapshot) -> String {
        var parts = [String(format: "source %.0f fps", s.sourceFPS),
                     String(format: "output %.0f fps", s.presentFPS)]
        if model.mode != .off { parts.append(String(format: "generated %.0f", s.generatedFPS)) }
        if model.mode != .off && model.engine == .neural && s.neuralMs > 0 { parts.append(String(format: "model %.1f ms", s.neuralMs)) }
        if s.sourceFPS > 0.5 { parts.append(String(format: "latency %.0f ms", s.glassLatencyMs)) }
        return parts.joined(separator: " · ")
    }
}
