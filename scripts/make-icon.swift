// Midframe app icon, in three colours: violet, plum and mint. The mint frame is the generated
// midpoint between two violet source frames.
// Usage: swift scripts/make-icon.swift <out.png>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let components = [16, 8, 0].map { CGFloat(hex >> $0 & 255) / 255 } + [alpha]
    return CGColor(colorSpace: rgb, components: components)!
}

// Draw in 1024-point, top-left coordinates, supersampling the curved edges.
func bitmap(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
let canvas = bitmap(2048)
canvas.translateBy(x: 0, y: 2048)
canvas.scaleBy(x: 2, y: -2)

func fill(_ path: CGPath, _ ink: CGColor) {
    canvas.addPath(path)
    canvas.setFillColor(ink)
    canvas.fillPath()
}

func shade(_ path: CGPath, _ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
    canvas.saveGState()
    canvas.addPath(path)
    canvas.clip()
    let gradient = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
    canvas.drawLinearGradient(gradient, start: start, end: end,
                              options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    canvas.restoreGState()
}

func glow(_ path: CGPath, _ hex: Int, _ opacity: CGFloat, at center: CGPoint, radius: CGFloat) {
    canvas.saveGState()
    canvas.addPath(path)
    canvas.clip()
    let colors = [color(hex, opacity), color(hex, 0)]
    let gradient = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
    canvas.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                              endRadius: radius, options: [])
    canvas.restoreGState()
}

// Continuous corners on the macOS icon grid, with a shallow lip and soft contact shadow.
func tile(_ inset: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 0, y: -412))
    for quarter in 0..<4 {
        let t = CGAffineTransform(rotationAngle: CGFloat(quarter) * .pi / 2)
        p.addLine(to: CGPoint(x: 132, y: -412), transform: t)
        p.addCurve(to: CGPoint(x: 353, y: -353), control1: CGPoint(x: 251, y: -412),
                   control2: CGPoint(x: 304, y: -402), transform: t)
        p.addCurve(to: CGPoint(x: 412, y: -132), control1: CGPoint(x: 402, y: -304),
                   control2: CGPoint(x: 412, y: -251), transform: t)
    }
    p.closeSubpath()
    let scale = 1 - inset / 412
    var t = CGAffineTransform(translationX: 512, y: 512).scaledBy(x: scale, y: scale)
    return p.copy(using: &t)!
}

let base = tile(0)
canvas.saveGState()
canvas.setShadow(offset: CGSize(width: 0, height: -20), blur: 32, color: color(0x100725, 0.32))
fill(base, color(0x392086))
canvas.restoreGState()
shade(base, [color(0xc5aaff), color(0x8860f4), color(0x361072)],
      from: CGPoint(x: 512, y: 100), to: CGPoint(x: 512, y: 924))
let face = tile(8)
shade(face, [color(0x9565ff), color(0x6336cc), color(0x44209f)],
      from: CGPoint(x: 420, y: 106), to: CGPoint(x: 604, y: 918))
glow(face, 0xc5aaff, 0.36, at: CGPoint(x: 292, y: 85), radius: 450)
glow(face, 0x8860f4, 0.60, at: CGPoint(x: 816, y: 827), radius: 430)

let plum = color(0x2a1c42)
func pill(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
           cornerWidth: width / 2, cornerHeight: width / 2, transform: nil)
}

// Each frame has a dark extruded base, a colored edge and a lit, inset face.
func frame(x: CGFloat, y: CGFloat, top: Int, bottom: Int, edge: Int, generated: Bool = false) {
    // Highlights stay in the frame's own hue so the icon keeps to three colours.
    let light = generated ? 0xe4fff0 : 0xd9c8ff
    canvas.saveGState()
    defer { canvas.restoreGState() }
    canvas.translateBy(x: x, y: y)
    canvas.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.21, d: 1, tx: 0, ty: 0))

    func card(_ inset: CGFloat, _ drop: CGFloat = 0) -> CGPath {
        let rect = CGRect(x: -155, y: -188, width: 310, height: 376)
            .insetBy(dx: inset, dy: inset).offsetBy(dx: 0, dy: drop)
        return CGPath(roundedRect: rect, cornerWidth: 74 - inset, cornerHeight: 74 - inset, transform: nil)
    }
    canvas.saveGState()
    canvas.setShadow(offset: CGSize(width: 0, height: -24), blur: 32, color: color(0x130734, 0.45))
    fill(card(-19, 24), plum)
    canvas.restoreGState()
    fill(card(-19), plum)
    fill(card(0, 17), color(edge))
    let panel = card(0)
    shade(panel, [color(top), color(bottom)], from: CGPoint(x: -60, y: -188), to: CGPoint(x: 24, y: 188))
    glow(panel, light, 0.44, at: CGPoint(x: -90, y: -165), radius: 200)
    shade(card(4), [color(light, 0.8), color(light, 0)],
          from: CGPoint(x: 0, y: -185), to: CGPoint(x: 0, y: -139))
    let shine = CGMutablePath()
    shine.move(to: CGPoint(x: -130, y: -126))
    shine.addQuadCurve(to: CGPoint(x: -81, y: -165), control: CGPoint(x: -122, y: -163))
    canvas.addPath(shine)
    canvas.setLineCap(.round)
    canvas.setStrokeColor(color(light, 0.92))
    canvas.setLineWidth(14)
    canvas.strokePath()
    fill(pill(-57, -172, 15, 15), color(light, 0.85))
    if generated {
        for eye in [-48, 66] as [CGFloat] {
            fill(pill(eye - 28, -55, 56, 128), color(light, 0.7))
            fill(pill(eye - 28, -60, 56, 128), plum)
            fill(pill(eye - 14, -45, 17, 26), color(light, 0.94))
        }
    }
}

frame(x: 352, y: 596, top: 0xb497ff, bottom: 0x8a5cf0, edge: 0x5428b8)
frame(x: 672, y: 404, top: 0xb497ff, bottom: 0x8a5cf0, edge: 0x5428b8)
frame(x: 512, y: 500, top: 0xc6ffe0, bottom: 0x58f8bf, edge: 0x14b2a0, generated: true)

let png = bitmap(1024)
png.interpolationQuality = .high
png.draw(canvas.makeImage()!, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
guard CommandLine.arguments.count >= 2 else {
    FileHandle.standardError.write(Data("Usage: swift scripts/make-icon.swift <out.png>\n".utf8))
    exit(1)
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, png.makeImage()!, nil)
precondition(CGImageDestinationFinalize(destination), "Could not write \(url.path)")
