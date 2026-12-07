import AppKit
import QuartzCore

enum HDRMode: String, CaseIterable, Codable, Identifiable {
    case auto, on, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .on: return "On"
        case .off: return "Off"
        }
    }
}

enum HUDStyle: String, CaseIterable, Codable, Identifiable {
    case compact, detailed
    var id: String { rawValue }
    var label: String { self == .compact ? "Compact" : "Detailed" }
}

enum HUDCorner: String, CaseIterable, Codable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var label: String {
        switch self {
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }
}

/// Borderless, click-through window that sits on top of the target and shows generated output.
final class OverlayWindow: NSWindow {
    let metalView: MetalView

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    nonisolated static func hdrActive(headroom: CGFloat, currentlyHDR: Bool) -> Bool {
        headroom > (currentlyHDR ? 1.02 : 1.15)
    }

    static func screenSupportsHDR(_ screen: NSScreen?, currentlyHDR: Bool = false) -> Bool {
        guard #available(macOS 15.0, *) else { return false }
        let headroom = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        return Self.hdrActive(headroom: headroom, currentlyHDR: currentlyHDR)
    }

    func configureHDR(_ hdr: Bool) {
        if metalView.isHDR != hdr { metalView.configureColor(hdr: hdr) }
    }

    /// `allSpaces`: display overlays cover every Space; window overlays belong to the target's Space
    /// (they slide away with it on a Space switch instead of floating over other desktops).
    init(frame: NSRect, level: NSWindow.Level, allSpaces: Bool, hdr: Bool = false) {
        metalView = MetalView(frame: NSRect(origin: .zero, size: frame.size), hdr: hdr)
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
            : [.fullScreenAuxiliary, .ignoresCycle]
    }
}

/// Layer-backed view whose backing layer is a CAMetalLayer.
final class MetalView: NSView {
    let metalLayer = CAMetalLayer()
    private(set) var isHDR: Bool

    override var isOpaque: Bool { true }

    init(frame: NSRect, hdr: Bool = false) {
        isHDR = hdr
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    func configureColor(hdr: Bool) {
        isHDR = hdr
        metalLayer.framebufferOnly = true
        metalLayer.pixelFormat = hdr ? .rgba16Float : .bgra8Unorm
        metalLayer.colorspace = hdr ? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) : nil
        metalLayer.wantsExtendedDynamicRangeContent = hdr
    }

    override func makeBackingLayer() -> CALayer {
        configureColor(hdr: isHDR)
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
    private static let inset: CGFloat = 12
    private static let compactFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static let secondaryFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private static let detailedFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private static let secondaryColor = NSColor.white.withAlphaComponent(0.7)
    private static let waitingText = NSAttributedString(string: "Waiting for frames…", attributes: [
        .font: secondaryFont, .foregroundColor: secondaryColor,
    ])
    private static let idleText = NSAttributedString(string: "Idle", attributes: [
        .font: secondaryFont, .foregroundColor: secondaryColor,
    ])

    private let statusDot = NSView()
    private let primaryLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var overlayFrame: NSRect
    private var corner: HUDCorner

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(overlay: OverlayWindow, corner: HUDCorner) {
        overlayFrame = overlay.frame
        self.corner = corner
        // Allocate the WindowServer window even if the HUD starts hidden, for capture exclusion.
        super.init(contentRect: NSRect(origin: overlay.frame.origin, size: .zero),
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

        let appearance = NSAppearance(named: .darkAqua)
        let hudContent: NSView
        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView()
            glassView.style = .regular
            glassView.cornerRadius = 10
            glassView.tintColor = NSColor.black.withAlphaComponent(0.42)
            glassView.appearance = appearance
            hudContent = NSView(frame: glassView.bounds)
            hudContent.autoresizingMask = [.width, .height]
            glassView.contentView = hudContent
            contentView = glassView
        } else {
            let effectView = NSVisualEffectView()
            effectView.material = .hudWindow
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            effectView.appearance = appearance
            let mask = NSImage(size: NSSize(width: 17, height: 17), flipped: false) {
                NSColor.white.setFill()
                NSBezierPath(roundedRect: $0, xRadius: 8, yRadius: 8).fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
            mask.resizingMode = .stretch
            effectView.maskImage = mask
            effectView.wantsLayer = true
            effectView.layer?.cornerRadius = 8
            effectView.layer?.masksToBounds = true
            effectView.layer?.borderWidth = 1
            effectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            hudContent = effectView
            contentView = effectView
        }

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        hudContent.addSubview(statusDot)

        for label in [primaryLabel, detailLabel] {
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            hudContent.addSubview(label)
        }
        detailLabel.font = Self.detailedFont
        detailLabel.textColor = Self.secondaryColor

        setContent(Self.waitingText, status: .systemGray)
    }

    func setHUD(_ snapshot: Stats.Snapshot, hasSeenFrame: Bool, style: HUDStyle, passthrough: Bool, engine: Engine,
                summary: String, details: String) {
        guard hasSeenFrame else {
            setContent(Self.waitingText, status: .systemGray)
            return
        }
        if snapshot.outputFPS < 0.5 && snapshot.sourceFPS < 0.5 {
            setContent(Self.idleText, status: .systemGray)
            return
        }

        let status: NSColor
        if snapshot.outputFPS == 0 { status = .systemGray }
        else if snapshot.heldFPS > 2.0 { status = NSColor.systemOrange.withAlphaComponent(0.8) }
        else if passthrough { status = .systemBlue }
        else if snapshot.drawnGeneratedFPS > 0.5 { status = .systemGreen }
        else { status = .systemGray }

        switch style {
        case .compact:
            setContent(Self.compactText(snapshot, passthrough: passthrough, engine: engine), status: status)
        case .detailed:
            let primary = NSAttributedString(string: summary, attributes: [
                .font: Self.detailedFont, .foregroundColor: NSColor.white,
            ])
            setContent(primary, details: details, status: status)
        }
    }

    private static func compactText(_ snapshot: Stats.Snapshot, passthrough: Bool, engine: Engine) -> NSAttributedString {
        let text = NSMutableAttributedString()
        func append(_ string: String, secondary: Bool = false) {
            text.append(NSAttributedString(string: string, attributes: [
                .font: secondary ? secondaryFont : compactFont,
                .foregroundColor: secondary ? secondaryColor : NSColor.white,
            ]))
        }

        let separator = passthrough ? " · " : "  ·  "
        append(String(format: "%.0f → ", snapshot.sourceFPS))
        append(String(format: "%.0f", snapshot.outputFPS))
        append(" fps\(separator)", secondary: true)
        append(String(format: "%.0f", snapshot.glassLatencyMs))
        append(" ms", secondary: true)
        if !passthrough { append("\(separator)\(engine.label)", secondary: true) }
        return text
    }

    private func setContent(_ primary: NSAttributedString, details: String? = nil, status: NSColor) {
        primaryLabel.attributedStringValue = primary
        detailLabel.isHidden = details == nil
        if let details { detailLabel.stringValue = details }
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            statusDot.layer?.backgroundColor = status.cgColor
        }
        layoutHUD()
    }

    private func layoutHUD() {
        let horizontalPadding: CGFloat = 12
        let verticalPadding: CGFloat = 6
        let dotSize: CGFloat = 7
        let unconstrained = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let primarySize = primaryLabel.sizeThatFits(unconstrained)
        let detailSize = detailLabel.isHidden ? .zero : detailLabel.sizeThatFits(unconstrained)
        let firstLineHeight = max(ceil(primarySize.height), dotSize)
        let detailHeight = ceil(detailSize.height)
        let firstLineY = verticalPadding + (detailLabel.isHidden ? 0 : detailHeight + 2)
        let labelsX = horizontalPadding + dotSize + 7
        let textWidth = ceil(max(primarySize.width, detailSize.width)) + 4
        let naturalWidth = labelsX + textWidth + horizontalPadding
        let width = min(naturalWidth, max(120, overlayFrame.width - 2 * Self.inset))
        let labelWidth = max(1, width - labelsX - horizontalPadding)
        let totalSize = NSSize(width: width, height: firstLineY + firstLineHeight + verticalPadding)
        statusDot.frame = NSRect(x: horizontalPadding, y: firstLineY + (firstLineHeight - dotSize) / 2,
                                 width: dotSize, height: dotSize)
        primaryLabel.frame = NSRect(x: labelsX, y: firstLineY, width: labelWidth, height: firstLineHeight)
        detailLabel.frame = NSRect(x: labelsX, y: verticalPadding, width: labelWidth, height: detailHeight)
        applyFrame(size: totalSize)
        if let container = primaryLabel.superview {
            container.frame = NSRect(origin: .zero, size: totalSize)
        }
    }

    func position(relativeTo overlayFrame: NSRect, corner: HUDCorner) {
        self.overlayFrame = overlayFrame
        self.corner = corner
        layoutHUD()
    }

    private func applyFrame(size: NSSize) {
        let inset = Self.inset
        var origin: NSPoint
        switch corner {
        case .topLeft:
            origin = NSPoint(x: overlayFrame.minX + inset, y: overlayFrame.maxY - inset - size.height)
        case .topRight:
            origin = NSPoint(x: overlayFrame.maxX - inset - size.width, y: overlayFrame.maxY - inset - size.height)
        case .bottomLeft:
            origin = NSPoint(x: overlayFrame.minX + inset, y: overlayFrame.minY + inset)
        case .bottomRight:
            origin = NSPoint(x: overlayFrame.maxX - inset - size.width, y: overlayFrame.minY + inset)
        }
        origin.x = max(overlayFrame.minX + inset, origin.x)
        let newFrame = NSRect(origin: origin, size: size)
        if frame != newFrame { setFrame(newFrame, display: isVisible) }
    }
}
