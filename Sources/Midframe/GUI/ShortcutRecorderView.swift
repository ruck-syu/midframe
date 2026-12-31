import AppKit
import Carbon.HIToolbox
import SwiftUI

struct ShortcutRecorderView: View {
    let actionName: String
    let shortcut: KeyShortcut?
    var clearButtonEdge: HorizontalEdge = .trailing
    @Binding var isRecordingGlobally: Bool
    @Binding var conflictMessage: String?
    let onRecord: (KeyShortcut) -> Bool
    var onClear: (() -> Void)? = nil

    @StateObject private var capture = Capture()

    var body: some View {
        let conflict = capture.isRecording ? conflictMessage : nil
        let hint = conflict ?? capture.hint
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                if clearButtonEdge == .leading { clearButton }

                recorderButton
                    .background { ButtonAnchor(capture: capture).allowsHitTesting(false) }
                    .accessibilityLabel(actionName)
                    .accessibilityValue(capture.isRecording ? "Recording shortcut" : shortcut?.displayString ?? "No shortcut assigned")
                    .help(capture.isRecording
                          ? (onClear != nil ? "Press Escape to cancel or Delete to clear" : "Press Escape to cancel")
                          : "Click to record a shortcut")

                if clearButtonEdge == .trailing { clearButton }
            }

            if let hint {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if conflict != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    Text(hint)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(conflict == nil ? Color.secondary : Color.orange)
            }
        }
        .onDisappear { capture.stop() }
        .onChange(of: isRecordingGlobally) { _, isRecording in
            if !isRecording { capture.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === capture.anchor?.window {
                capture.stop()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            capture.stop()
        }
    }

    @ViewBuilder
    private var clearButton: some View {
        if shortcut != nil, let onClear {
            Button {
                capture.stop()
                onClear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Clear shortcut")
            .help("Clear shortcut")
        }
    }

    @ViewBuilder
    private var recorderButton: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        if #available(macOS 26.0, *) {
            let glass = capture.isRecording ? Glass.regular.tint(.accentColor) : .regular
            Button(action: toggleRecording) {
                keycapText
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(shape)
                    .glassEffect(glass.interactive(), in: shape)
            }
            .buttonStyle(.plain)
        } else {
            Button(action: toggleRecording) { keycapText }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 8))
                .overlay {
                    if capture.isRecording {
                        shape.strokeBorder(Color.accentColor, lineWidth: 1)
                            .shadow(color: .accentColor.opacity(0.55), radius: 3)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private var keycapText: some View {
        Text(capture.isRecording ? capture.prompt : shortcut?.displayString ?? "Record Shortcut")
            .font(.system(.callout, design: .monospaced, weight: .medium))
            .frame(width: 122)
    }

    private func toggleRecording() {
        if capture.isRecording {
            capture.stop()
        } else {
            capture.start(recordingFlag: $isRecordingGlobally,
                          conflictMessage: $conflictMessage,
                          onRecord: onRecord,
                          onClear: onClear)
        }
    }

    private struct ButtonAnchor: NSViewRepresentable {
        private static let anchors = NSHashTable<NSView>.weakObjects()
        let capture: Capture

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            Self.anchors.add(view)
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {
            capture.anchor = view
        }

        static func contains(_ event: NSEvent, in anchor: NSView) -> Bool {
            guard let window = anchor.window, window === event.window else { return false }
            return anchor.visibleRect.contains(anchor.convert(event.locationInWindow, from: nil))
        }

        static func contains(_ event: NSEvent) -> Bool {
            anchors.allObjects.contains { contains(event, in: $0) }
        }
    }

    @MainActor
    private final class Capture: ObservableObject {
        private static weak var active: Capture?
        private var monitor: Any?
        private var recordingFlag: Binding<Bool>?
        private var conflictMessage: Binding<String?>?
        weak var anchor: NSView?

        @Published private(set) var isRecording = false
        @Published private(set) var hint: String?
        @Published private var heldModifiers = ""

        var prompt: String { heldModifiers.isEmpty ? "Press shortcut…" : "\(heldModifiers)…" }

        func start(recordingFlag: Binding<Bool>, conflictMessage: Binding<String?>,
                   onRecord: @escaping (KeyShortcut) -> Bool, onClear: (() -> Void)?) {
            let events: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown]
            guard let monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
                let passesThrough = MainActor.assumeIsolated {
                    guard let self else { return true }
                    return self.handle(event, onRecord: onRecord, onClear: onClear)
                }
                return passesThrough ? event : nil
            }) else { return }

            Self.active?.stop(releaseGlobalFlag: false)
            Self.active = self
            self.monitor = monitor
            self.recordingFlag = recordingFlag
            self.conflictMessage = conflictMessage
            updateModifiers(NSEvent.modifierFlags)
            isRecording = true
            if !recordingFlag.wrappedValue { recordingFlag.wrappedValue = true }
        }

        func stop(releaseGlobalFlag: Bool = true) {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
            Self.active = nil
            isRecording = false
            hint = nil
            clearConflict()
            conflictMessage = nil
            if releaseGlobalFlag, recordingFlag?.wrappedValue == true {
                recordingFlag?.wrappedValue = false
            }
            recordingFlag = nil
        }

        isolated deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                clearConflict()
                recordingFlag?.wrappedValue = false
            }
        }

        private func handle(_ event: NSEvent, onRecord: (KeyShortcut) -> Bool, onClear: (() -> Void)?) -> Bool {
            switch event.type {
            case .leftMouseDown, .leftMouseUp:
                // The next recorder takes over when its button action runs.
                if !ButtonAnchor.contains(event) { stop() }
                return true
            case .rightMouseDown:
                if anchor.map({ ButtonAnchor.contains(event, in: $0) }) != true { stop() }
                return true
            case .flagsChanged:
                updateModifiers(event.modifierFlags)
                return true
            case .keyDown:
                handleKeyDown(event, onRecord: onRecord, onClear: onClear)
                return false
            default:
                return true
            }
        }

        private func handleKeyDown(_ event: NSEvent, onRecord: (KeyShortcut) -> Bool, onClear: (() -> Void)?) {
            guard !event.isARepeat else { return }
            let keyCode = Int(event.keyCode)
            if let onClear, keyCode == kVK_Delete || keyCode == kVK_ForwardDelete,
               event.modifierFlags.intersection([.control, .option, .shift, .command]).isEmpty {
                onClear()
                stop()
                return
            }

            clearConflict()
            switch KeyShortcut.validate(event: event) {
            case .success(let shortcut):
                hint = nil
                if onRecord(shortcut) { stop() }
            case .failure(.cancelled):
                stop()
            case .failure(let rejection):
                hint = rejection.message
            }
        }

        private func clearConflict() {
            if conflictMessage?.wrappedValue != nil { conflictMessage?.wrappedValue = nil }
        }

        private func updateModifiers(_ flags: NSEvent.ModifierFlags) {
            let glyphs: [(NSEvent.ModifierFlags, String)] = [
                (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
            ]
            heldModifiers = glyphs.filter { flags.contains($0.0) }.map(\.1).joined()
        }
    }
}
