import AppKit

/// Optical-size version of the three frames in scripts/make-icon.swift.
@MainActor
enum StatusIcon {
    static let idle = makeImage(running: false)
    static let running = makeImage(running: true)

    private static func makeImage(running: Bool) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let image = NSImage(size: size, flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: bounds.midX, y: bounds.midY)
            context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0))
            context.setFillColor(CGColor(gray: 0, alpha: 1))

            func frame(inset: CGFloat = 0, step: CGFloat = 0) -> CGPath {
                let rect = CGRect(x: -5, y: -6, width: 10, height: 12)
                    .insetBy(dx: inset, dy: inset).offsetBy(dx: 3.75 * step, dy: 2.5 * step)
                return CGPath(roundedRect: rect, cornerWidth: 2.5 - inset, cornerHeight: 2.5 - inset, transform: nil)
            }

            // Preserve a one-point gap around the middle frame in either tint.
            context.saveGState()
            context.addRect(bounds.offsetBy(dx: -bounds.midX, dy: -bounds.midY))
            context.addPath(frame(inset: -1))
            context.clip(using: .evenOdd)
            context.addPath(frame(step: -1))
            context.addPath(frame(step: 1))
            context.fillPath()
            context.restoreGState()

            // Even-odd fill turns the eyes into cutouts when the frame is solid.
            context.addPath(frame())
            if !running { context.addPath(frame(inset: 1.5)) }
            for x in [-1.6, 1.6] as [CGFloat] {
                context.addPath(CGPath(roundedRect: CGRect(x: x - 0.8, y: -2, width: 1.6, height: 4),
                                       cornerWidth: 0.8, cornerHeight: 0.8, transform: nil))
            }
            context.fillPath(using: .evenOdd)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = running ? "Midframe running" : "Midframe idle"
        return image
    }
}
