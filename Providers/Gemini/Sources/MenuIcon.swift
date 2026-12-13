// MenuIcon.swift
//
// Core Graphics renderer for the Antigravity arch (a smooth vector trace of the
// 12x10 pixel logo the `agy` CLI draws on startup) + monospaced metric text,
// delivered as an 18pt NSImage so AppKit aligns it vertically with neighboring
// menu bar items.
//
// Icon motion follows session state (working floats at 2fps, waiting blinks at
// 2fps, idle/done static). Color (`tint`) is shared by BOTH the arch and the
// adjacent metric text so quota thresholds and session events read as one unit.

import AppKit
import Foundation

enum AntigravityLogo {
    /// Design box (y grows downward), traced from the Antigravity app icon:
    /// a bell-shaped arch with a rounded peak, legs that sweep outward and
    /// taper into rounded feet, and a round inner opening at ~54% height.
    static let designWidth: CGFloat = 11.4
    static let designHeight: CGFloat = 10

    /// Smooth arch path scaled by `scale`, bottom-left at `origin` (AppKit, y up).
    static func path(origin: CGPoint, scale: CGFloat) -> NSBezierPath {
        let w = designWidth, h = designHeight
        // Normalized (0...1) design coordinates -> AppKit points.
        func pt(_ u: CGFloat, _ v: CGFloat) -> NSPoint {
            NSPoint(x: origin.x + u * w * scale, y: origin.y + (1 - v) * h * scale)
        }
        let p = NSBezierPath()
        // Outer contour: left foot tip -> shoulder -> rounded peak -> shoulder -> right foot tip.
        p.move(to: pt(0.010, 0.960))
        p.curve(to: pt(0.230, 0.500), controlPoint1: pt(0.100, 0.900), controlPoint2: pt(0.190, 0.680))
        p.curve(to: pt(0.500, 0.000), controlPoint1: pt(0.272, 0.320), controlPoint2: pt(0.345, 0.000))
        p.curve(to: pt(0.770, 0.500), controlPoint1: pt(0.655, 0.000), controlPoint2: pt(0.728, 0.320))
        p.curve(to: pt(0.990, 0.960), controlPoint1: pt(0.810, 0.680), controlPoint2: pt(0.900, 0.900))
        // Right foot: rounded cap.
        p.curve(to: pt(0.935, 1.000), controlPoint1: pt(1.012, 0.978), controlPoint2: pt(0.970, 1.010))
        // Inner contour: right leg -> rounded inner opening -> left leg.
        p.curve(to: pt(0.650, 0.640), controlPoint1: pt(0.860, 0.975), controlPoint2: pt(0.740, 0.760))
        p.curve(to: pt(0.500, 0.545), controlPoint1: pt(0.600, 0.580), controlPoint2: pt(0.560, 0.545))
        p.curve(to: pt(0.350, 0.640), controlPoint1: pt(0.440, 0.545), controlPoint2: pt(0.400, 0.580))
        p.curve(to: pt(0.065, 1.000), controlPoint1: pt(0.260, 0.760), controlPoint2: pt(0.140, 0.975))
        // Left foot: rounded cap back to the start.
        p.curve(to: pt(0.010, 0.960), controlPoint1: pt(0.030, 1.010), controlPoint2: pt(-0.012, 0.978))
        p.close()
        return p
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
        let scale: CGFloat = 1.35 // ~15.4 x 13.5pt arch (10% smaller than the first 18 x 15pt version)
        let logoWidth = AntigravityLogo.designWidth * scale
        let logoHeight = AntigravityLogo.designHeight * scale
        let gap: CGFloat = text.isEmpty ? 0 : 4

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: tint,
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let textSize = text.isEmpty ? .zero : attrText.size()
        // `minWidth` lets the caller keep the status item from shrinking while
        // the panel is open (the panel is anchored to the item, so a narrower
        // item would slide the whole window sideways). Content stays left-aligned.
        let width = max(ceil(logoWidth + gap + textSize.width + 2), ceil(minWidth))

        let img = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            var lift: CGFloat = 0
            var alpha: CGFloat = 1
            switch state {
            case .working:
                // Four discrete poses at 2fps: the arch floats up and back down.
                let lifts: [CGFloat] = [0, 0.5, 1.0, 0.5]
                lift = lifts[phase % 4]
            case .waiting:
                // Blink every half second: reads as "needs you" without extra shapes.
                alpha = (phase % 2 == 1) ? 0.35 : 1.0
            case .done, .idle:
                break
            }

            // Use `tint` as-is: `labelColor` preserves macOS's subtle translucency
            // so monochrome items match neighboring menu bar icons.
            ctx.saveGState()
            ctx.setAlpha(alpha)
            tint.setFill()
            let baseY = (height - logoHeight) / 2 + lift
            AntigravityLogo.path(origin: CGPoint(x: 0, y: baseY), scale: scale).fill()
            ctx.restoreGState()

            if !text.isEmpty {
                let ty = (height - textSize.height) / 2 - 0.5
                attrText.draw(at: NSPoint(x: logoWidth + gap, y: ty))
            }
            return true
        }
        // The handler runs on every draw, so `labelColor` resolves against the
        // menu bar's current appearance (light/dark) instead of a cached bitmap.
        img.cacheMode = .never
        img.isTemplate = false
        return img
    }
}
