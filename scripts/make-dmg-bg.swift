// Generates a HiDPI drag-to-Applications DMG background matching Midframe's
// violet / plum / mint icon palette.
// Usage: swift scripts/make-dmg-bg.swift <out-1x.png> <out-2x.png> [version]
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let logicalW: CGFloat = 660
let logicalH: CGFloat = 420
let leftIconX: CGFloat = 176
let rightIconX: CGFloat = 484
let iconCenterY: CGFloat = 204 // top-down logical coordinates

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let components = [16, 8, 0].map { CGFloat(hex >> $0 & 255) / 255 } + [alpha]
    return CGColor(colorSpace: rgb, components: components)!
}

func nsColor(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 255) / 255,
        green: CGFloat((hex >> 8) & 255) / 255,
        blue: CGFloat(hex & 255) / 255,
        alpha: alpha
    )
}

func render(scale: CGFloat, version: String) -> CGImage {
    let pxW = Int(logicalW * scale)
    let pxH = Int(logicalH * scale)
    let ctx = CGContext(
        data: nil, width: pxW, height: pxH,
        bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Flip to top-left logical coordinates.
    ctx.translateBy(x: 0, y: CGFloat(pxH))
    ctx.scaleBy(x: scale, y: -scale)

    let bounds = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)

    // 1. Airy luminous studio base (violet-tinted off-white -> soft mint-white)
    //    so both the vibrant icon and Finder labels stay crisp and legible.
    let baseGrad = CGGradient(
        colorsSpace: rgb,
        colors: [color(0xf5f2ff), color(0xf9f8ff), color(0xecfcf6)] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        baseGrad,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: logicalW, y: logicalH),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 2. Ambient brand glows echoing the violet source frames and mint midpoint.
    func radialGlow(_ hex: Int, _ alpha: CGFloat, center: CGPoint, radius: CGFloat) {
        let g = CGGradient(
            colorsSpace: rgb,
            colors: [color(hex, alpha), color(hex, 0)] as CFArray,
            locations: [0, 1]
        )!
        ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
    radialGlow(0x8860f4, 0.19, center: CGPoint(x: leftIconX - 18, y: iconCenterY - 22), radius: 220)
    radialGlow(0x58f8bf, 0.24, center: CGPoint(x: logicalW / 2, y: iconCenterY), radius: 165)
    radialGlow(0x6336cc, 0.14, center: CGPoint(x: rightIconX + 26, y: iconCenterY + 18), radius: 210)
    radialGlow(0xc5aaff, 0.22, center: CGPoint(x: logicalW * 0.5, y: 20), radius: 240)

    // 3. Subtle architectural dot grid for depth (fades out naturally via low alpha).
    ctx.saveGState()
    ctx.setFillColor(color(0x361072, 0.055))
    let spacing: CGFloat = 22
    var y: CGFloat = 14
    while y < logicalH {
        var x: CGFloat = 14
        while x < logicalW {
            ctx.fillEllipse(in: CGRect(x: x - 0.85, y: y - 0.85, width: 1.7, height: 1.7))
            x += spacing
        }
        y += spacing
    }
    ctx.restoreGState()

    // 4. Subtle skewed 3-frame watermark motif behind the arrow (ties directly to the app icon).
    ctx.saveGState()
    ctx.translateBy(x: logicalW / 2, y: iconCenterY)
    ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.21, d: 1, tx: 0, ty: 0))
    let wmFrames: [(dx: CGFloat, hex: Int, alpha: CGFloat)] = [
        (-40, 0x8a5cf0, 0.10),
        (40, 0x8a5cf0, 0.10),
        (0, 0x14b2a0, 0.16),
    ]
    for f in wmFrames {
        let rect = CGRect(x: f.dx - 17, y: -22, width: 34, height: 44)
        let p = CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(p)
        ctx.setFillColor(color(f.hex, f.alpha))
        ctx.fillPath()
    }
    ctx.restoreGState()

    // 5. Soft glass pedestals framing Midframe.app (left) and Applications (right).
    func pedestal(cx: CGFloat, cy: CGFloat, accent: Int, strokeAlpha: CGFloat) {
        let cardSize: CGFloat = 152
        let rect = CGRect(x: cx - cardSize / 2, y: cy - cardSize / 2, width: cardSize, height: cardSize)
        let path = CGPath(roundedRect: rect, cornerWidth: 34, cornerHeight: 34, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 26, color: color(0x2a1c42, 0.11))
        ctx.addPath(path)
        ctx.setFillColor(color(0xffffff, 0.56))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(color(accent, strokeAlpha))
        ctx.setLineWidth(1.25)
        ctx.strokePath()
        ctx.restoreGState()

        // Inner top highlight rim.
        let inner = rect.insetBy(dx: 1.5, dy: 1.5)
        let innerPath = CGPath(roundedRect: inner, cornerWidth: 32.5, cornerHeight: 32.5, transform: nil)
        ctx.saveGState()
        ctx.addPath(innerPath)
        ctx.setStrokeColor(color(0xffffff, 0.65))
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }
    pedestal(cx: leftIconX, cy: iconCenterY, accent: 0x8860f4, strokeAlpha: 0.24)
    pedestal(cx: rightIconX, cy: iconCenterY, accent: 0x14b2a0, strokeAlpha: 0.28)

    // 6. Violet -> mint motion arrow connecting left slot to right slot.
    let arrowStartX = leftIconX + 96
    let arrowEndX = rightIconX - 96
    let arrowY = iconCenterY

    // Gradient pill track line.
    ctx.saveGState()
    let lineRect = CGRect(x: arrowStartX, y: arrowY - 2, width: arrowEndX - arrowStartX - 10, height: 4)
    let linePath = CGPath(roundedRect: lineRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
    ctx.addPath(linePath)
    ctx.clip()
    let arrowGrad = CGGradient(
        colorsSpace: rgb,
        colors: [color(0x8860f4, 0.35), color(0x6336cc, 0.90), color(0x14b2a0, 0.95)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        arrowGrad,
        start: CGPoint(x: arrowStartX, y: arrowY),
        end: CGPoint(x: arrowEndX, y: arrowY),
        options: []
    )
    ctx.restoreGState()

    // Crisp arrow head.
    let head = CGMutablePath()
    head.move(to: CGPoint(x: arrowEndX - 14, y: arrowY - 10))
    head.addLine(to: CGPoint(x: arrowEndX - 2, y: arrowY))
    head.addLine(to: CGPoint(x: arrowEndX - 14, y: arrowY + 10))
    ctx.saveGState()
    ctx.addPath(head)
    ctx.setStrokeColor(color(0x14b2a0, 0.95))
    ctx.setLineWidth(3.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // 7. Crisp typography drawn via AppKit (un-flip context briefly so glyphs stay upright).
    func drawCenteredText(
        _ string: String,
        y: CGFloat,
        font: NSFont,
        color: NSColor,
        kern: CGFloat = 0
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .kern: kern,
        ]
        let attrStr = NSAttributedString(string: string, attributes: attrs)
        let size = attrStr.size()
        let drawX = (logicalW - size.width) / 2

        ctx.saveGState()
        ctx.translateBy(x: 0, y: logicalH)
        ctx.scaleBy(x: 1, y: -1)
        let flippedY = logicalH - y - size.height
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        attrStr.draw(at: CGPoint(x: drawX, y: flippedY))
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    // Title + subtle version pill at top.
    drawCenteredText(
        "Midframe",
        y: 34,
        font: NSFont.systemFont(ofSize: 28, weight: .bold),
        color: nsColor(0x1f1435),
        kern: -0.6
    )

    let badgeText = version.isEmpty ? "Alpha · Apple Silicon" : "v\(version) Alpha · Apple Silicon"
    let badgeFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    let badgeAttrs: [NSAttributedString.Key: Any] = [
        .font: badgeFont,
        .foregroundColor: nsColor(0x4c28a8),
        .kern: 0.2,
    ]
    let badgeSize = NSAttributedString(string: badgeText, attributes: badgeAttrs).size()
    let pillW = badgeSize.width + 22
    let pillH: CGFloat = 22
    let pillRect = CGRect(x: (logicalW - pillW) / 2, y: 74, width: pillW, height: pillH)
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.setFillColor(color(0x8860f4, 0.11))
    ctx.fillPath()
    ctx.addPath(pillPath)
    ctx.setStrokeColor(color(0x8860f4, 0.24))
    ctx.setLineWidth(1)
    ctx.strokePath()
    ctx.restoreGState()
    let badgeY = pillRect.minY + (pillRect.height - badgeSize.height) / 2 - 0.5
    drawCenteredText(badgeText, y: badgeY, font: badgeFont, color: nsColor(0x4c28a8), kern: 0.2)

    // Bottom instruction bar.
    let barRect = CGRect(x: 92, y: 344, width: logicalW - 184, height: 52)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: 16, cornerHeight: 16, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 14, color: color(0x2a1c42, 0.06))
    ctx.addPath(barPath)
    ctx.setFillColor(color(0xffffff, 0.62))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(barPath)
    ctx.setStrokeColor(color(0x361072, 0.10))
    ctx.setLineWidth(1)
    ctx.strokePath()
    ctx.restoreGState()

    drawCenteredText(
        "Drag Midframe into Applications to install",
        y: 353,
        font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
        color: nsColor(0x1f1435),
        kern: -0.1
    )
    drawCenteredText(
        "First launch: System Settings → Privacy & Security → Open Anyway",
        y: 373,
        font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
        color: nsColor(0x5b4e73)
    )

    // Very subtle outer border vignette.
    _ = bounds
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "Could not write \(path)")
}

guard CommandLine.arguments.count >= 3 else {
    FileHandle.standardError.write(Data("Usage: swift scripts/make-dmg-bg.swift <out-1x.png> <out-2x.png> [version]\n".utf8))
    exit(1)
}
let version = CommandLine.arguments.count >= 4 ? CommandLine.arguments[3] : ""
writePNG(render(scale: 1, version: version), to: CommandLine.arguments[1])
writePNG(render(scale: 2, version: version), to: CommandLine.arguments[2])
