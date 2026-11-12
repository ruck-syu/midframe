// Renders the Midframe app icon (1024×1024 PNG): three stacked frames, the middle one "generated".
// Usage: swift scripts/make-icon.swift <out.png>
import AppKit

let out = CommandLine.arguments[1]
let size: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// macOS icon grid: ~824pt rounded square centered in 1024.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let bg = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(red: 0.10, green: 0.11, blue: 0.20, alpha: 1),
                    NSColor(red: 0.20, green: 0.12, blue: 0.36, alpha: 1)])!.draw(in: bg, angle: -90)

func frame(_ r: NSRect, fill: NSColor, stroke: NSColor, dashed: Bool) {
    let p = NSBezierPath(roundedRect: r, xRadius: 36, yRadius: 36)
    fill.setFill(); p.fill()
    p.lineWidth = 18
    if dashed { p.setLineDash([46, 26], count: 2, phase: 0) }
    stroke.setStroke(); p.stroke()
}
let w: CGFloat = 430, h: CGFloat = 300
frame(NSRect(x: 190, y: 470, width: w, height: h),
      fill: NSColor(red: 0.30, green: 0.55, blue: 1.0, alpha: 0.35), stroke: NSColor(red: 0.45, green: 0.68, blue: 1, alpha: 1), dashed: false)
frame(NSRect(x: 297, y: 362, width: w, height: h),
      fill: NSColor(red: 1.0, green: 0.55, blue: 0.25, alpha: 0.30), stroke: NSColor(red: 1, green: 0.66, blue: 0.35, alpha: 1), dashed: true)
frame(NSRect(x: 404, y: 254, width: w, height: h),
      fill: NSColor(red: 0.30, green: 0.55, blue: 1.0, alpha: 0.35), stroke: NSColor(red: 0.45, green: 0.68, blue: 1, alpha: 1), dashed: false)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
