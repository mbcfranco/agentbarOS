// MenuIcon.swift
//
// The Cursor provider's menu bar image. It deliberately does NOT reproduce
// Cursor's logo: it draws the neutral SF Symbol "cursorarrow.rays", tinted and
// animated by session state like the other providers (working floats at 2fps,
// waiting blinks at 2fps, idle/done static), as an 18pt-high NSImage.

import AppKit
import Foundation

enum MenuIcon {
    static let symbolName = "cursorarrow.rays"

    static func image(
        state: SessionState,
        text: String = "",
        tint: NSColor,
        phase: Int,
        minWidth: CGFloat = 0
    ) -> NSImage {
        let height: CGFloat = 18
        let glyphSide: CGFloat = 15
        let gap: CGFloat = text.isEmpty ? 0 : 4

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: tint,
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let textSize = text.isEmpty ? .zero : attrText.size()
        let width = max(ceil(glyphSide + gap + textSize.width + 2), ceil(minWidth))

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Cursor")?
            .withSymbolConfiguration(config)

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

            if let symbol = symbol {
                // Fit the glyph in a square box, centered vertically.
                let s = symbol.size
                let k = min(glyphSide / max(s.width, 1), glyphSide / max(s.height, 1), 1.2)
                let w = s.width * k, h = s.height * k
                let rect = NSRect(x: (glyphSide - w) / 2, y: (height - h) / 2 + lift, width: w, height: h)

                // Draw the glyph as a mask and fill it with `tint`, so
                // `labelColor` resolves against the menu bar's appearance.
                ctx.saveGState()
                ctx.setAlpha(alpha)
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                symbol.draw(in: rect)
                tint.setFill()
                rect.fill(using: .sourceIn)
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            }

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
