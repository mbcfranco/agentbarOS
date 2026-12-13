// make-icon.swift
//
// Generates the agentbarOS.iconset PNGs from pure Core Graphics vector geometry
// matching the four provider menu bar icons (Claude, Codex, Antigravity, Cursor)
// arranged in a 2x2 gray grid on an all-black macOS squircle.
//
// Usage:
//   swift scripts/make-icon.swift <output-dir.iconset> [preview.png]

import AppKit
import Foundation

private let iconGray = NSColor(srgbRed: 0.66, green: 0.66, blue: 0.69, alpha: 1.0)

// MARK: - Provider vector marks (exact geometry from Providers/*/Sources)

private func drawClaude(in ctx: CGContext, rect: CGRect, tint: NSColor) {
    let scale = min(rect.width / 14.0, rect.height / 14.0)
    let bodyW = 10.6 * scale
    let bodyH = 11.2 * scale
    let nub = bodyW * 0.126
    let cx = rect.midX
    let cy = rect.midY
    let body = CGRect(x: cx - bodyW / 2, y: cy - bodyH / 2, width: bodyW, height: bodyH)

    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

    tint.setFill()
    NSBezierPath(roundedRect: body, xRadius: 1.1 * scale, yRadius: 1.1 * scale).fill()

    let nubH = bodyH * 0.26
    let nubY = body.maxY - bodyH * 0.197 - nubH
    for x in [body.minX - nub + 0.2 * scale, body.maxX - 0.2 * scale] {
        NSBezierPath(
            roundedRect: NSRect(x: x, y: nubY, width: nub, height: nubH),
            xRadius: 0.4 * scale, yRadius: 0.4 * scale
        ).fill()
    }

    NSGraphicsContext.current?.compositingOperation = .clear
    NSColor.black.setFill()
    NSColor.black.setStroke()

    for (fx, fw, fh) in [(0.090, 0.130, 0.280), (0.780, 0.130, 0.280), (0.350, 0.300, 0.206)] {
        NSBezierPath(
            rect: NSRect(x: body.minX + bodyW * fx, y: body.minY,
                         width: bodyW * fw, height: bodyH * fh)
        ).fill()
    }

    let eyeW = bodyW * 0.17
    let eyeH = bodyH * 0.21
    let eyeTop = body.maxY - bodyH * 0.21
    for side in [CGFloat(-1), 1] {
        let back = side < 0 ? body.minX + bodyW * 0.15 : body.maxX - bodyW * 0.15
        let path = NSBezierPath()
        path.lineWidth = 0.85 * scale
        path.lineJoinStyle = .miter
        let tip = back - side * eyeW
        path.move(to: NSPoint(x: back, y: eyeTop))
        path.line(to: NSPoint(x: tip, y: eyeTop - eyeH / 2))
        path.line(to: NSPoint(x: back, y: eyeTop - eyeH))
        path.stroke()
    }

    NSGraphicsContext.restoreGraphicsState()
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

private func drawCodex(in ctx: CGContext, rect: CGRect, tint: NSColor) {
    let cx = rect.midX
    let cy = rect.midY
    let size = min(rect.width, rect.height)
    let r = size * 0.5
    let lobeR = r * 0.465
    let centerDist = r - lobeR
    let startAngle: CGFloat = 103.0 * .pi / 180.0

    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    ctx.setFillColor(tint.cgColor)
    let coreR = centerDist * 1.15
    ctx.fillEllipse(in: CGRect(x: cx - coreR, y: cy - coreR, width: coreR * 2, height: coreR * 2))
    for k in 0..<6 {
        let a = startAngle - CGFloat(k) * (.pi / 3.0)
        let lx = cx + centerDist * cos(a)
        let ly = cy + centerDist * sin(a)
        ctx.fillEllipse(in: CGRect(x: lx - lobeR, y: ly - lobeR, width: lobeR * 2, height: lobeR * 2))
    }

    let originX = cx - size / 2
    let originY = cy - size / 2
    func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
        CGPoint(x: originX + u * size, y: originY + (1.0 - v) * size)
    }

    ctx.setBlendMode(.clear)
    ctx.setStrokeColor(NSColor.black.cgColor)
    ctx.setLineWidth(max(1.45, size * 0.088))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.beginPath()
    ctx.move(to: pt(0.275, 0.375))
    ctx.addLine(to: pt(0.360, 0.505))
    ctx.addLine(to: pt(0.275, 0.635))
    ctx.strokePath()

    ctx.beginPath()
    ctx.move(to: pt(0.535, 0.635))
    ctx.addLine(to: pt(0.720, 0.635))
    ctx.strokePath()

    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

private func drawAntigravity(in ctx: CGContext, rect: CGRect, tint: NSColor) {
    let w: CGFloat = 11.4
    let h: CGFloat = 10.0
    let scale = min(rect.width / w, rect.height / h)
    let drawW = w * scale
    let drawH = h * scale
    let origin = CGPoint(x: rect.midX - drawW / 2, y: rect.midY - drawH / 2)

    func pt(_ u: CGFloat, _ v: CGFloat) -> NSPoint {
        NSPoint(x: origin.x + u * drawW, y: origin.y + (1 - v) * drawH)
    }

    let p = NSBezierPath()
    p.move(to: pt(0.010, 0.960))
    p.curve(to: pt(0.230, 0.500), controlPoint1: pt(0.100, 0.900), controlPoint2: pt(0.190, 0.680))
    p.curve(to: pt(0.500, 0.000), controlPoint1: pt(0.272, 0.320), controlPoint2: pt(0.345, 0.000))
    p.curve(to: pt(0.770, 0.500), controlPoint1: pt(0.655, 0.000), controlPoint2: pt(0.728, 0.320))
    p.curve(to: pt(0.990, 0.960), controlPoint1: pt(0.810, 0.680), controlPoint2: pt(0.900, 0.900))
    p.curve(to: pt(0.935, 1.000), controlPoint1: pt(1.012, 0.978), controlPoint2: pt(0.970, 1.010))
    p.curve(to: pt(0.650, 0.640), controlPoint1: pt(0.860, 0.975), controlPoint2: pt(0.740, 0.760))
    p.curve(to: pt(0.500, 0.545), controlPoint1: pt(0.600, 0.580), controlPoint2: pt(0.560, 0.545))
    p.curve(to: pt(0.350, 0.640), controlPoint1: pt(0.440, 0.545), controlPoint2: pt(0.400, 0.580))
    p.curve(to: pt(0.065, 1.000), controlPoint1: pt(0.260, 0.760), controlPoint2: pt(0.140, 0.975))
    p.curve(to: pt(0.010, 0.960), controlPoint1: pt(0.030, 1.010), controlPoint2: pt(-0.012, 0.978))
    p.close()

    ctx.saveGState()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    tint.setFill()
    p.fill()
    NSGraphicsContext.restoreGraphicsState()
    ctx.restoreGState()
}

private let cursorBrandSize = CGSize(width: 466.73, height: 532.09)
private let cursorCubePath: CGPath = {
    let path = CGMutablePath()

    path.move(to: CGPoint(x: 457.43, y: 125.94))
    path.addLine(to: CGPoint(x: 244.42, y: 2.96))
    path.addCurve(to: CGPoint(x: 222.30, y: 2.96),
                  control1: CGPoint(x: 237.58, y: -0.99), control2: CGPoint(x: 229.14, y: -0.99))
    path.addLine(to: CGPoint(x: 9.30, y: 125.94))
    path.addCurve(to: CGPoint(x: 0, y: 142.05),
                  control1: CGPoint(x: 3.55, y: 129.26), control2: CGPoint(x: 0, y: 135.40))
    path.addLine(to: CGPoint(x: 0, y: 390.04))
    path.addCurve(to: CGPoint(x: 9.30, y: 406.15),
                  control1: CGPoint(x: 0, y: 396.69), control2: CGPoint(x: 3.55, y: 402.83))
    path.addLine(to: CGPoint(x: 222.31, y: 529.13))
    path.addCurve(to: CGPoint(x: 244.43, y: 529.13),
                  control1: CGPoint(x: 229.15, y: 533.08), control2: CGPoint(x: 237.59, y: 533.08))
    path.addLine(to: CGPoint(x: 457.44, y: 406.15))
    path.addCurve(to: CGPoint(x: 466.74, y: 390.04),
                  control1: CGPoint(x: 463.19, y: 402.83), control2: CGPoint(x: 466.74, y: 396.69))
    path.addLine(to: CGPoint(x: 466.74, y: 142.05))
    path.addCurve(to: CGPoint(x: 457.44, y: 125.94),
                  control1: CGPoint(x: 466.74, y: 135.40), control2: CGPoint(x: 463.19, y: 129.26))
    path.closeSubpath()

    path.move(to: CGPoint(x: 444.05, y: 151.99))
    path.addLine(to: CGPoint(x: 238.42, y: 508.15))
    path.addCurve(to: CGPoint(x: 233.36, y: 506.79),
                  control1: CGPoint(x: 237.03, y: 510.55), control2: CGPoint(x: 233.36, y: 509.57))
    path.addLine(to: CGPoint(x: 233.36, y: 273.58))
    path.addCurve(to: CGPoint(x: 226.83, y: 262.27),
                  control1: CGPoint(x: 233.36, y: 268.92), control2: CGPoint(x: 230.87, y: 264.61))
    path.addLine(to: CGPoint(x: 24.87, y: 145.67))
    path.addCurve(to: CGPoint(x: 26.23, y: 140.61),
                  control1: CGPoint(x: 22.47, y: 144.28), control2: CGPoint(x: 23.45, y: 140.61))
    path.addLine(to: CGPoint(x: 437.49, y: 140.61))
    path.addCurve(to: CGPoint(x: 444.06, y: 152),
                  control1: CGPoint(x: 443.33, y: 140.61), control2: CGPoint(x: 446.98, y: 146.94))
    path.closeSubpath()

    return path
}()

private func drawCursor(in ctx: CGContext, rect: CGRect, tint: NSColor) {
    let scale = min(rect.width / cursorBrandSize.width, rect.height / cursorBrandSize.height)
    let drawW = cursorBrandSize.width * scale
    let drawH = cursorBrandSize.height * scale

    ctx.saveGState()
    ctx.translateBy(x: rect.midX - drawW / 2, y: rect.midY + drawH / 2)
    ctx.scaleBy(x: scale, y: -scale)
    ctx.setFillColor(tint.cgColor)
    ctx.addPath(cursorCubePath)
    ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()
}

// MARK: - Render 1024-unit canvas into any pixel size

private func renderIcon(pixelSize: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Work in normalized 1024x1024 coordinates (AppKit/CG y-up).
    let s = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: s, y: s)

    // macOS squircle silhouette matching Grok Build's proportions (824x824 inset 100).
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let radius: CGFloat = 185
    let squircle = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Pure black background
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle hairline edge so the all-black icon reads cleanly on dark wallpapers
    ctx.saveGState()
    let borderRect = tile.insetBy(dx: 2, dy: 2)
    let borderPath = CGPath(roundedRect: borderRect, cornerWidth: radius - 2, cornerHeight: radius - 2, transform: nil)
    ctx.addPath(borderPath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()

    // 2x2 balanced icon grid inside the squircle:
    //   Top row:    Claude (left)      Codex (right)
    //   Bottom row: Antigravity (left) Cursor (right)
    let colLeft: CGFloat = 368
    let colRight: CGFloat = 656
    let rowTop: CGFloat = 656
    let rowBottom: CGFloat = 368

    func centeredRect(cx: CGFloat, cy: CGFloat, size: CGFloat) -> CGRect {
        CGRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)
    }

    // Optically matched sizes so all four silhouettes feel identical in weight.
    drawClaude(in: ctx, rect: centeredRect(cx: colLeft, cy: rowTop, size: 228), tint: iconGray)
    drawCodex(in: ctx, rect: centeredRect(cx: colRight, cy: rowTop, size: 214), tint: iconGray)
    drawAntigravity(in: ctx, rect: centeredRect(cx: colLeft, cy: rowBottom, size: 214), tint: iconGray)
    drawCursor(in: ctx, rect: centeredRect(cx: colRight, cy: rowBottom, size: 222), tint: iconGray)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

// MARK: - CLI

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("usage: make-icon.swift <output.iconset> [preview.png]\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let specs: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

var largestData: Data?
for spec in specs {
    guard let data = renderIcon(pixelSize: spec.pixels) else {
        fputs("Failed to render \(spec.name)\n", stderr)
        exit(1)
    }
    try data.write(to: outDir.appendingPathComponent(spec.name))
    if spec.pixels == 1024 { largestData = data }
}

if args.count >= 3, let data = largestData {
    try data.write(to: URL(fileURLWithPath: args[2]))
}
