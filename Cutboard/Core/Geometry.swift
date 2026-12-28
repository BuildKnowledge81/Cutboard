import Foundation

struct PixelSize: Hashable, Sendable {
    var width: Double, height: Double
}

/// Where a clip's frame lands on the canvas. The renderer and the on-screen handles both use this,
/// which is what keeps a box drawn over a face on that face in the exported file.
struct Placement: Hashable, Sendable {
    /// Oriented source frame in canvas units (0...1, top-left origin). May extend past the canvas.
    var frame: NRect
    var quarterTurns: Int
    var flipped: Bool

    /// Source-normalized rect -> canvas-normalized rect.
    func toCanvas(_ r: NRect) -> NRect {
        var o = r
        for _ in 0..<quarterTurns { o = NRect(x: 1 - o.y - o.h, y: o.x, w: o.h, h: o.w) }
        if flipped { o.x = 1 - o.x - o.w }
        return NRect(x: frame.x + o.x * frame.w, y: frame.y + o.y * frame.h, w: o.w * frame.w, h: o.h * frame.h)
    }

    /// Canvas-normalized rect -> source-normalized rect.
    func toSource(_ r: NRect) -> NRect {
        var o = NRect(x: (r.x - frame.x) / frame.w, y: (r.y - frame.y) / frame.h, w: r.w / frame.w, h: r.h / frame.h)
        if flipped { o.x = 1 - o.x - o.w }
        for _ in 0..<quarterTurns { o = NRect(x: o.y, y: 1 - o.x - o.w, w: o.h, h: o.w) }
        return o
    }
}

extension Project {
    /// Width / height of the canvas.
    var canvasRatio: Double {
        switch aspect {
        case .portrait: return 9.0 / 16
        case .landscape: return 16.0 / 9
        case .square: return 1
        case .feed: return 4.0 / 5
        case .original:
            guard let c = clips.first, c.sourceWidth > 0, c.sourceHeight > 0 else { return 9.0 / 16 }
            let r = c.sourceWidth / c.sourceHeight
            return c.quarterTurns % 2 == 0 ? r : 1 / r
        }
    }

    /// Even pixel dimensions (encoders need them) with the given shorter side.
    func renderSize(shortSide: Double) -> PixelSize {
        func even(_ v: Double) -> Double { max(2, (v / 2).rounded() * 2) }
        let r = canvasRatio
        return r >= 1 ? PixelSize(width: even(shortSide * r), height: even(shortSide))
                      : PixelSize(width: even(shortSide), height: even(shortSide / r))
    }

    func placement(of c: Clip) -> Placement {
        let turns = ((c.quarterTurns % 4) + 4) % 4
        let sourceRatio = c.sourceWidth / max(c.sourceHeight, 1)
        // Size relative to the canvas, where the canvas is `canvasRatio` wide and 1 tall.
        let ratio = turns % 2 == 0 ? sourceRatio : 1 / max(sourceRatio, 1e-6)
        let relative = ratio / canvasRatio
        var w = 1.0, h = 1.0
        if (relative > 1) != fillsCanvas { h = 1 / relative } else { w = relative }
        w *= c.zoom
        h *= c.zoom
        return Placement(frame: NRect(x: 0.5 - w / 2 + c.offsetX, y: 0.5 - h / 2 + c.offsetY, w: w, h: h),
                         quarterTurns: turns, flipped: c.flipped)
    }
}
