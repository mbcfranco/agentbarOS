// MenuIcon.swift
//
// The official 2D Cursor cube, drawn in the current menu bar or panel ink.

import AppKit
import Foundation

enum MenuIcon {
    // Cursor brand kit (cursor.com/brand), General Logos/Cube/SVG/CUBE_2D_DARK.svg.
    private static let brandSize = CGSize(width: 466.73, height: 532.09)
    private static let cube: CGPath = {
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

    static func image(
        state: SessionState,
        text: String = "",
        tint: NSColor,
        phase: Int,
        minWidth: CGFloat = 0
    ) -> NSImage {
        let height: CGFloat = 18
        let glyphSide: CGFloat = 16
        let gap: CGFloat = text.isEmpty ? 0 : 4

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: tint,
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let textSize = text.isEmpty ? .zero : attrText.size()
        let width = max(ceil(glyphSide + gap + textSize.width + 2), ceil(minWidth))

        let img = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            var lift: CGFloat = 0
            var alpha: CGFloat = 1
            switch state {
            case .working:
                let lifts: [CGFloat] = [0, 0.5, 1.0, 0.5]
                lift = lifts[phase % 4]
            case .waiting:
                alpha = (phase % 2 == 1) ? 0.35 : 1.0
            case .done, .idle:
                break
            }

            ctx.saveGState()
            let scale = glyphSide / brandSize.height
            ctx.translateBy(x: (glyphSide - brandSize.width * scale) / 2,
                            y: (height + glyphSide) / 2 + lift)
            ctx.scaleBy(x: scale, y: -scale)
            ctx.setAlpha(alpha)
            tint.setFill()
            ctx.addPath(cube)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            if !text.isEmpty {
                let ty = (height - textSize.height) / 2 - 0.5
                attrText.draw(at: NSPoint(x: glyphSide + gap, y: ty))
            }
            return true
        }
        img.cacheMode = .never
        img.isTemplate = false
        return img
    }
}
