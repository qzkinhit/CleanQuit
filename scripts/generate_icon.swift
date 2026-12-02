import AppKit
import CoreGraphics
import Foundation

func drawIcon(size: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    let s = CGFloat(size) / 1024.0
    ctx.scaleBy(x: s, y: s)

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
        CGColor(colorSpace: colorSpace, components: [r / 255.0, g / 255.0, b / 255.0, a])!
    }

    // 1. Apple HIG Squircle body (824x824 centered in 1024x1024) with soft drop shadow
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 186
    let squirclePath = CGPath(roundedRect: bodyRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: rgba(4, 10, 28, 0.46))
    ctx.setFillColor(rgba(10, 18, 42, 1.0))
    ctx.addPath(squirclePath)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    // 2. Deep midnight-indigo to electric-teal diagonal gradient
    let bgGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            rgba(10, 17, 44),
            rgba(15, 39, 86),
            rgba(11, 88, 124),
            rgba(16, 168, 158)
        ] as CFArray,
        locations: [0.0, 0.38, 0.74, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: 120, y: 900),
        end: CGPoint(x: 900, y: 110),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Ambient aurora blooms
    let topGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(56, 189, 248, 0.42), rgba(56, 189, 248, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        topGlow,
        startCenter: CGPoint(x: 270, y: 780), startRadius: 0,
        endCenter: CGPoint(x: 270, y: 780), endRadius: 450,
        options: [.drawsBeforeStartLocation]
    )

    let bottomGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(52, 211, 153, 0.38), rgba(52, 211, 153, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        bottomGlow,
        startCenter: CGPoint(x: 780, y: 220), startRadius: 0,
        endCenter: CGPoint(x: 780, y: 220), endRadius: 440,
        options: [.drawsBeforeStartLocation]
    )

    // 3. Subtle precision circuit grid lines
    ctx.saveGState()
    ctx.setStrokeColor(rgba(255, 255, 255, 0.055))
    ctx.setLineWidth(2.0)
    for step in stride(from: 172, through: 852, by: 68) {
        let pos = CGFloat(step)
        ctx.move(to: CGPoint(x: pos, y: 100))
        ctx.addLine(to: CGPoint(x: pos, y: 924))
        ctx.move(to: CGPoint(x: 100, y: pos))
        ctx.addLine(to: CGPoint(x: 924, y: pos))
    }
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Silicon Memory Chip Pins (5 pins on each of the 4 sides)
    let pinGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(186, 230, 253, 0.95), rgba(56, 189, 248, 0.80)] as CFArray,
        locations: [0.0, 1.0]
    )!
    let pinOffsets: [CGFloat] = [-128, -64, 0, 64, 128]
    let pinThickness: CGFloat = 24
    let pinLength: CGFloat = 58
    let chipHalf: CGFloat = 205

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 14, color: rgba(56, 189, 248, 0.45))
    for offset in pinOffsets {
        let rects = [
            // Top pins
            CGRect(x: 512 + offset - pinThickness / 2, y: 512 + chipHalf - 6, width: pinThickness, height: pinLength),
            // Bottom pins
            CGRect(x: 512 + offset - pinThickness / 2, y: 512 - chipHalf - pinLength + 6, width: pinThickness, height: pinLength),
            // Left pins
            CGRect(x: 512 - chipHalf - pinLength + 6, y: 512 + offset - pinThickness / 2, width: pinLength, height: pinThickness),
            // Right pins
            CGRect(x: 512 + chipHalf - 6, y: 512 + offset - pinThickness / 2, width: pinLength, height: pinThickness)
        ]
        for r in rects {
            let p = CGPath(roundedRect: r, cornerWidth: 9, cornerHeight: 9, transform: nil)
            ctx.saveGState()
            ctx.addPath(p)
            ctx.clip()
            ctx.drawLinearGradient(
                pinGradient,
                start: CGPoint(x: r.minX, y: r.maxY),
                end: CGPoint(x: r.maxX, y: r.minY),
                options: []
            )
            ctx.restoreGState()
        }
    }
    ctx.restoreGState()

    // 5. Central Frosted Obsidian-Glass Silicon Die
    let chipRect = CGRect(x: 512 - chipHalf, y: 512 - chipHalf, width: chipHalf * 2, height: chipHalf * 2)
    let chipPath = CGPath(roundedRect: chipRect, cornerWidth: 78, cornerHeight: 78, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: rgba(3, 8, 22, 0.58))
    ctx.setFillColor(rgba(9, 20, 44, 0.88))
    ctx.addPath(chipPath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(chipPath)
    ctx.clip()
    let chipBg = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(20, 40, 82, 0.94), rgba(8, 18, 40, 0.96)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        chipBg,
        start: CGPoint(x: chipRect.minX, y: chipRect.maxY),
        end: CGPoint(x: chipRect.maxX, y: chipRect.minY),
        options: []
    )
    ctx.restoreGState()

    // Chip luminous border
    ctx.saveGState()
    ctx.addPath(chipPath)
    ctx.setLineWidth(5.5)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let chipRim = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(165, 243, 252, 0.85), rgba(56, 189, 248, 0.35), rgba(52, 211, 153, 0.78)] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
        chipRim,
        start: CGPoint(x: chipRect.minX, y: chipRect.maxY),
        end: CGPoint(x: chipRect.maxX, y: chipRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 6. Luminous Memory-Sweep Gauge Arc inside Chip
    let center = CGPoint(x: 512, y: 512)
    let arcRadius: CGFloat = 132

    // Subtle background track ring
    ctx.saveGState()
    ctx.setStrokeColor(rgba(148, 163, 184, 0.16))
    ctx.setLineWidth(24)
    ctx.addArc(center: center, radius: arcRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // Active glowing sweep arc (from 220° counter-clockwise to -35°)
    let startAngle = CGFloat(145.0 * .pi / 180.0)
    let endAngle = CGFloat(-45.0 * .pi / 180.0)

    let arcPath = CGMutablePath()
    arcPath.addArc(center: center, radius: arcRadius, startAngle: startAngle, endAngle: endAngle, clockwise: true)

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 18, color: rgba(52, 211, 153, 0.55))
    ctx.addPath(arcPath)
    ctx.setLineCap(.round)
    ctx.setLineWidth(24)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let arcGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(56, 189, 248), rgba(45, 212, 191), rgba(110, 231, 183), rgba(240, 253, 250)] as CFArray,
        locations: [0.0, 0.45, 0.82, 1.0]
    )!
    ctx.drawLinearGradient(
        arcGrad,
        start: CGPoint(x: 370, y: 610),
        end: CGPoint(x: 645, y: 410),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 7. Central Crisp Lightning-Sweep Emblem (Clean + Instant Reclaim)
    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: 534, y: 604))
    bolt.addLine(to: CGPoint(x: 446, y: 504))
    bolt.addLine(to: CGPoint(x: 506, y: 504))
    bolt.addLine(to: CGPoint(x: 488, y: 416))
    bolt.addLine(to: CGPoint(x: 580, y: 520))
    bolt.addLine(to: CGPoint(x: 520, y: 520))
    bolt.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 20, color: rgba(56, 189, 248, 0.70))
    ctx.addPath(bolt)
    ctx.setFillColor(rgba(255, 255, 255, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bolt)
    ctx.clip()
    let boltGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(255, 255, 255), rgba(224, 242, 254), rgba(167, 243, 208)] as CFArray,
        locations: [0.0, 0.65, 1.0]
    )!
    ctx.drawLinearGradient(
        boltGrad,
        start: CGPoint(x: 512, y: 608),
        end: CGPoint(x: 512, y: 414),
        options: []
    )
    ctx.restoreGState()

    // Four tiny sparkle dots in chip corners (silicon screws / clean sparkles)
    ctx.saveGState()
    ctx.setFillColor(rgba(186, 230, 253, 0.45))
    for dx in [-150.0, 150.0] {
        for dy in [-150.0, 150.0] {
            ctx.fillEllipse(in: CGRect(x: 512 + dx - 6, y: 512 + dy - 6, width: 12, height: 12))
        }
    }
    ctx.restoreGState()

    // 8. Outer Squircle Glass Specular Rim
    let insetRect = bodyRect.insetBy(dx: 2.5, dy: 2.5)
    let rimPath = CGPath(roundedRect: insetRect, cornerWidth: cornerRadius - 2, cornerHeight: cornerRadius - 2, transform: nil)
    ctx.saveGState()
    ctx.addPath(rimPath)
    ctx.setLineWidth(4.5)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let outerRimGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [rgba(255, 255, 255, 0.46), rgba(255, 255, 255, 0.12), rgba(52, 211, 153, 0.25)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        outerRimGrad,
        start: CGPoint(x: 200, y: 924),
        end: CGPoint(x: 824, y: 100),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState() // end squircle clip
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
let iconsetDir = outDir.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconsetDir)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let specs: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for spec in specs {
    let rep = drawIcon(size: spec.px)
    let png = rep.representation(using: .png, properties: [:])!
    try png.write(to: iconsetDir.appendingPathComponent(spec.name))
}
print("Generated iconset at \(iconsetDir.path)")
