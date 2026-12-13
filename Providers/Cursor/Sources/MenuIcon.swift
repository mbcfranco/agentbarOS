// MenuIcon.swift
//
// The Cursor cube and dot, drawn as a monochrome vector for the menu bar and panel.

import AppKit
import Foundation

enum MenuIcon {
    private static let glyphSize: CGFloat = 32
    private static let badge = CGRect(x: 19, y: 20, width: 12, height: 12)

    // Faces of the cube use the same ink. The open face and the gap around the
    // badge are transparent so the icon works against any menu bar background.
    private static let cube: CGPath = {
        let path = CGMutablePath()

        path.move(to: CGPoint(x: 1, y: 8))
        path.addLine(to: CGPoint(x: 13.9, y: 0.6))
        path.addQuadCurve(to: CGPoint(x: 16.1, y: 0.6), control: CGPoint(x: 15, y: -0.5))
        path.addLine(to: CGPoint(x: 29, y: 8))
        path.closeSubpath()

        path.move(to: CGPoint(x: 1, y: 8))
        path.addLine(to: CGPoint(x: 15, y: 16))
        path.addLine(to: CGPoint(x: 15, y: 32))
        path.addQuadCurve(to: CGPoint(x: 13.9, y: 31.7), control: CGPoint(x: 14.5, y: 32))
        path.addLine(to: CGPoint(x: 2.1, y: 24.7))
        path.addQuadCurve(to: CGPoint(x: 1, y: 23), control: CGPoint(x: 1, y: 24.1))
        path.closeSubpath()

        path.move(to: CGPoint(x: 29, y: 8))
        path.addLine(to: CGPoint(x: 29, y: 23))
        path.addQuadCurve(to: CGPoint(x: 27.9, y: 24.7), control: CGPoint(x: 29, y: 24.1))
        path.addLine(to: CGPoint(x: 16.1, y: 31.7))
        path.addQuadCurve(to: CGPoint(x: 15, y: 32), control: CGPoint(x: 15.5, y: 32))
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
            ctx.translateBy(x: 0, y: (height + glyphSide) / 2 + lift - 0.25)
            let scale = glyphSide / glyphSize
            ctx.scaleBy(x: scale, y: -scale)
            ctx.setAlpha(alpha)
            tint.setFill()

            ctx.saveGState()
            ctx.addRect(CGRect(x: 0, y: 0, width: glyphSize, height: glyphSize))
            ctx.addEllipse(in: badge.insetBy(dx: -3.2, dy: -3.2))
            ctx.clip(using: .evenOdd)
            ctx.addPath(cube)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.fillEllipse(in: badge)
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
