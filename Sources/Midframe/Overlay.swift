import AppKit
import QuartzCore

/// Borderless, click-through window that sits on top of the target and shows generated output.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// `allSpaces`: display overlays cover every Space; window overlays belong to the target's Space
    /// (they slide away with it on a Space switch instead of floating over other desktops).
    init(frame: NSRect, level: NSWindow.Level, allSpaces: Bool) {
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        self.level = level
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        // MIDFRAME_SHAREABLE=1 lets screen recordings see the overlay (debugging only: in display
        // mode the overlay is excluded from Midframe's own capture either way).
        sharingType = ProcessInfo.processInfo.environment["MIDFRAME_SHAREABLE"] == nil ? .none : .readOnly
        animationBehavior = .none
        collectionBehavior = allSpaces
            ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            : [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    }
}

/// Layer-backed view whose backing layer is a CAMetalLayer.
final class MetalView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer {
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.contentsGravity = .resize
        return metalLayer
    }
}

/// Root view: Metal content plus a small stats label.
final class OverlayContentView: NSView {
    let metalView: MetalView
    let hud: NSTextField

    override init(frame: NSRect) {
        metalView = MetalView(frame: NSRect(origin: .zero, size: frame.size))
        metalView.autoresizingMask = [.width, .height]

        hud = NSTextField(labelWithString: "")
        hud.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        hud.textColor = .white
        hud.drawsBackground = true
        hud.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        hud.isBezeled = false
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 4

        super.init(frame: frame)
        wantsLayer = true
        addSubview(metalView)
        addSubview(hud)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        hud.sizeToFit()
        hud.frame.origin = NSPoint(x: 8, y: bounds.height - hud.frame.height - 8)
    }

    func setHUD(_ text: String) {
        hud.stringValue = text
        needsLayout = true
    }
}
