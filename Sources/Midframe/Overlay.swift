import AppKit
import QuartzCore

/// Borderless, click-through window that sits on top of the target and shows generated output.
final class OverlayWindow: NSWindow {
    let metalView: MetalView

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// `allSpaces`: display overlays cover every Space; window overlays belong to the target's Space
    /// (they slide away with it on a Space switch instead of floating over other desktops).
    init(frame: NSRect, level: NSWindow.Level, allSpaces: Bool) {
        metalView = MetalView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        contentView = metalView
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

    override var isOpaque: Bool { true }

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
        // Two drawables can block nextDrawable on the display-link thread under game load.
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.contentsGravity = .resize
        return metalLayer
    }
}

/// The stats pill has its own window so the overlay's Metal layer can be scanned out directly.
final class HUDWindow: NSWindow {
    private let label: NSTextField

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(overlay: OverlayWindow) {
        label = NSTextField(labelWithString: " Waiting for frames… ")
        label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .white
        label.drawsBackground = true
        label.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        label.isBezeled = false
        label.wantsLayer = true
        label.layer?.cornerRadius = 4
        label.layer?.masksToBounds = true

        let size = label.intrinsicContentSize
        // Allocate the WindowServer window even if the HUD starts hidden, for capture exclusion.
        super.init(contentRect: NSRect(origin: overlay.frame.origin, size: size),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: overlay.level.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        sharingType = overlay.sharingType
        collectionBehavior = overlay.collectionBehavior
        animationBehavior = .none
        contentView = label
        position(relativeTo: overlay.frame)
    }

    func setHUD(_ text: String) {
        label.stringValue = text
        let size = label.intrinsicContentSize
        guard size != frame.size else { return }
        let origin = NSPoint(x: frame.minX, y: frame.maxY - size.height)
        setFrame(NSRect(origin: origin, size: size), display: isVisible)
    }

    func position(relativeTo overlayFrame: NSRect) {
        setFrameTopLeftPoint(NSPoint(x: overlayFrame.minX + 8, y: overlayFrame.maxY - 8))
    }
}
