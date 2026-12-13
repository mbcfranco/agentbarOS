// MenuIcon.swift
//
// Core Graphics renderer for the Codex 6-lobe cloud + `>_` prompt emblem +
// monospaced metric text, delivered as an 18pt NSImage so AppKit aligns it
// vertically with neighboring menu bar items.
//
// Icon motion follows session state (working floats at 2fps, waiting blinks at
// 2fps, idle/done static). Color (`tint`) is shared by BOTH the emblem and the
// adjacent metric text so quota thresholds and session events read as one unit.

import AppKit
import Foundation

enum CodexLogo {
    /// Square design box in points at scale 1.0 (~15.0 x 15.0pt in the 18pt menu bar).
    static let designSize: CGFloat = 15.0

    /// Draws the Codex 6-lobe solid cloud silhouette with a crisp transparent `>_`
    /// terminal prompt cutout inside `rect`.
    static func draw(in ctx: CGContext, rect: CGRect, tint: NSColor) {
        let cx = rect.midX
        let cy = rect.midY
        let size = min(rect.width, rect.height)
        let r = size * 0.5

        // 6 overlapping circles spaced by 60° starting at 103° (top-left lobe just
        // left of 12 o'clock) matching the Codex cloud silhouette.
        let lobeR = r * 0.465
        let centerDist = r - lobeR
        let startAngle: CGFloat = 103.0 * .pi / 180.0

        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        // 1. Solid 6-lobe cloud + core in `tint`.
        ctx.setFillColor(tint.cgColor)
        let coreR = centerDist * 1.15
        ctx.fillEllipse(in: CGRect(x: cx - coreR, y: cy - coreR, width: coreR * 2, height: coreR * 2))
        for k in 0..<6 {
            let a = startAngle - CGFloat(k) * (.pi / 3.0)
            let lx = cx + centerDist * cos(a)
            let ly = cy + centerDist * sin(a)
            ctx.fillEllipse(in: CGRect(x: lx - lobeR, y: ly - lobeR, width: lobeR * 2, height: lobeR * 2))
        }

        // 2. Transparent `>_` prompt cutout (normalized top-down coordinates -> AppKit y up).
        func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + u * size, y: rect.minY + (1.0 - v) * size)
        }

        ctx.setBlendMode(.clear)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineWidth(max(1.45, size * 0.088))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Chevron `>`
        ctx.beginPath()
        ctx.move(to: pt(0.275, 0.375))
        ctx.addLine(to: pt(0.360, 0.505))
        ctx.addLine(to: pt(0.275, 0.635))
        ctx.strokePath()

        // Underscore `_`
        ctx.beginPath()
        ctx.move(to: pt(0.535, 0.635))
        ctx.addLine(to: pt(0.720, 0.635))
        ctx.strokePath()

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

enum MenuIcon {
    static func image(
        state: SessionState,
        text: String,
        tint: NSColor,
        phase: Int,
        minWidth: CGFloat = 0
    ) -> NSImage {
        let height: CGFloat = 18
        let logoSize = CodexLogo.designSize
        let gap: CGFloat = text.isEmpty ? 0 : 4.5

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: tint,
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let textSize = text.isEmpty ? .zero : attrText.size()
        // `minWidth` lets the caller keep the status item from shrinking while
        // the panel is open so the anchored popover never shifts sideways.
        let width = max(ceil(logoSize + gap + textSize.width + 2), ceil(minWidth))

        let img = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            var lift: CGFloat = 0
            var alpha: CGFloat = 1
            switch state {
            case .working:
                // Four discrete poses at 2fps: the knot floats up and back down.
                let lifts: [CGFloat] = [0, 0.5, 1.0, 0.5]
                lift = lifts[phase % 4]
            case .waiting:
                // Blink every half second: reads as "needs you" without extra shapes.
                alpha = (phase % 2 == 1) ? 0.35 : 1.0
            case .done, .idle:
                break
            }

            ctx.saveGState()
            ctx.setAlpha(alpha)
            let baseY = (height - logoSize) / 2 + lift
            let logoRect = CGRect(x: 0.5, y: baseY, width: logoSize, height: logoSize)
            CodexLogo.draw(in: ctx, rect: logoRect, tint: tint)
            ctx.restoreGState()

            if !text.isEmpty {
                let ty = (height - textSize.height) / 2 - 0.5
                attrText.draw(at: NSPoint(x: logoSize + gap, y: ty))
            }
            return true
        }
        img.cacheMode = .never
        img.isTemplate = false
        return img
    }
}
