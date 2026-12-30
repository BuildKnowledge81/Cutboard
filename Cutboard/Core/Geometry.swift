import Foundation

struct PixelSize: Hashable, Sendable {
    var width: Double, height: Double
}

/// Where a clip's frame lands on the canvas. The renderer and the on-screen handles both use this,
/// which is what keeps a box drawn over a face on that face in the exported file.
struct Placement: Hashable, Sendable {
    /// Oriented source frame in canvas units (0...1, top-left origin). May extend past the canvas.
    var frame: NRect
    /// The part of `frame` left after cropping, in canvas units.
    var visible: NRect
    var quarterTurns: Int
    var flipped: Bool

    /// The upright source filling its own space, for the crop screen.
    static func oriented(turns: Int, flipped: Bool) -> Placement {
        Placement(frame: .full, visible: .full, quarterTurns: ((turns % 4) + 4) % 4, flipped: flipped)
    }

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

extension CanvasAspect {
    /// Width / height; nil follows the first clip.
    var ratio: Double? {
        switch self {
        case .portrait: return 9.0 / 16
        case .landscape: return 16.0 / 9
        case .square: return 1
        case .feed: return 4.0 / 5
        case .original: return nil
        }
    }
}

extension Project {
    /// Width / height of the canvas.
    var canvasRatio: Double {
        if let ratio = aspect.ratio { return ratio }
        guard let c = clips.first, c.sourceWidth > 0, c.sourceHeight > 0 else { return 9.0 / 16 }
        return c.croppedRatio
    }

    /// Even pixel dimensions (encoders need them) with the given shorter side.
    func renderSize(shortSide: Double) -> PixelSize {
        func even(_ v: Double) -> Double { max(2, (v / 2).rounded() * 2) }
        let r = canvasRatio
        return r >= 1 ? PixelSize(width: even(shortSide * r), height: even(shortSide))
                      : PixelSize(width: even(shortSide), height: even(shortSide / r))
    }

    func placement(of c: Clip) -> Placement {
        var result = Placement.oriented(turns: c.quarterTurns, flipped: c.flipped)
        let crop = result.toCanvas(c.crop)
        // Size relative to the canvas, where the canvas is `canvasRatio` wide and 1 tall.
        let relative = c.croppedRatio / canvasRatio
        var w = 1.0, h = 1.0
        if (relative > 1) != fillsCanvas { h = 1 / relative } else { w = relative }
        let scale = c.zoom * (1 - 2 * (frame?.padding ?? 0))
        w *= scale
        h *= scale
        let shown = NRect(x: 0.5 - w / 2 + c.offsetX, y: 0.5 - h / 2 + c.offsetY, w: w, h: h)
        result.visible = shown
        let fullW = w / crop.w, fullH = h / crop.h
        result.frame = NRect(x: shown.x - crop.x * fullW, y: shown.y - crop.y * fullH, w: fullW, h: fullH)
        return result
    }

    /// Where a dragged clip lands: its index once lifted out, given the finger's timeline time.
    func dropIndex(moving index: Int, to time: Double) -> Int {
        let all = spans
        return all.indices.filter { $0 != index && (all[$0].start + all[$0].end) / 2 < time }.count
    }
}

extension Clip {
    /// Width / height as shown, after rotating and cropping.
    var croppedRatio: Double {
        let r = (sourceWidth * crop.w) / max(sourceHeight * crop.h, 1e-6)
        return quarterTurns % 2 == 0 ? r : 1 / r
    }
}

/// Which sides of the crop box a finger is holding. All false moves the whole box.
struct CropGrip: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let left = CropGrip(rawValue: 1), right = CropGrip(rawValue: 2)
    static let top = CropGrip(rawValue: 4), bottom = CropGrip(rawValue: 8)
}

enum CropMath {
    static let smallest = 0.08

    /// Drags a crop box inside the unit square. `ratio` (box width / height, in normalized units)
    /// keeps the shape fixed and applies to corner grips.
    static func drag(_ r: NRect, _ grip: CropGrip, dx: Double, dy: Double, ratio: Double? = nil) -> NRect {
        func limit(_ v: Double, _ a: Double, _ b: Double) -> Double { min(max(v, a), max(a, b)) }
        if grip.isEmpty { return NRect(x: limit(r.x + dx, 0, 1 - r.w), y: limit(r.y + dy, 0, 1 - r.h), w: r.w, h: r.h) }
        var x0 = r.x, x1 = r.x + r.w, y0 = r.y, y1 = r.y + r.h
        if grip.contains(.left) { x0 = limit(x0 + dx, 0, x1 - smallest) }
        if grip.contains(.right) { x1 = limit(x1 + dx, x0 + smallest, 1) }
        if grip.contains(.top) { y0 = limit(y0 + dy, 0, y1 - smallest) }
        if grip.contains(.bottom) { y1 = limit(y1 + dy, y0 + smallest, 1) }
        guard let ratio else { return NRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0) }
        // The opposite corner stays put; grow with whichever direction moved further.
        let roomW = grip.contains(.left) ? r.x + r.w : 1 - r.x, roomH = grip.contains(.top) ? r.y + r.h : 1 - r.y
        let wanted = max(x1 - x0, (y1 - y0) * ratio)
        let w = min(max(wanted, smallest * max(1, ratio)), roomW, roomH * ratio), h = w / ratio
        return NRect(x: grip.contains(.left) ? r.x + r.w - w : r.x, y: grip.contains(.top) ? r.y + r.h - h : r.y, w: w, h: h)
    }

    /// The largest box of a shape, centered on the current one as far as the edges allow.
    static func fitted(ratio: Double, around r: NRect) -> NRect {
        let w = min(1, ratio), h = w / ratio
        return NRect(x: min(max(r.midX - w / 2, 0), 1 - w), y: min(max(r.midY - h / 2, 0), 1 - h), w: w, h: h)
    }
}
