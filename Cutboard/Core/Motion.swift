import Foundation

/// Zooms in so a part of the picture fills the screen, then back out. In source time and source
/// coordinates, like blurs, so it survives trimming and splitting.
struct ZoomMoment: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var start: Double
    var end: Double
    var rect: NRect

    func isActive(at s: Double) -> Bool { s >= start && s < end }

    /// 0 when zoomed out, 1 when fully zoomed in. `rate` is source seconds per screen second.
    func progress(at s: Double, rate: Double) -> Double {
        let ramp = min(0.5 * rate, (end - start) / 3)
        guard isActive(at: s), ramp > 0 else { return 0 }
        let p = min(max(min((s - start) / ramp, (end - s) / ramp), 0), 1)
        return p * p * (3 - 2 * p)
    }
}

/// How far to shift each frame to cancel camera shake. Kept as whole numbers to stay small on disk.
struct Steady: Codable, Hashable, Sendable {
    private static let unit = 10_000.0
    /// Frame times, and shifts as fractions of the upright source frame.
    private var times: [Int]
    private var xs: [Int]
    private var ys: [Int]
    /// Largest shift in either direction; the picture is enlarged just enough to hide it.
    private(set) var margin: Double

    /// `x` and `y` say how far the picture has drifted since the first frame.
    init?(times: [Double], x: [Double], y: [Double], limit: Double = 0.06, window: Double = 0.5) {
        guard times.count > 2, x.count == times.count, y.count == times.count else { return nil }
        let dx = Steady.correction(times, x, window), dy = Steady.correction(times, y, window)
        let peak = max(dx.map(abs).max() ?? 0, dy.map(abs).max() ?? 0)
        let margin = min(peak, limit)
        self.margin = margin
        self.times = times.map { Int(($0 * Self.unit).rounded()) }
        xs = dx.map { Int((min(max($0, -margin), margin) * Self.unit).rounded()) }
        ys = dy.map { Int((min(max($0, -margin), margin) * Self.unit).rounded()) }
    }

    /// Distance from each point to a smoothed version of the path.
    private static func correction(_ times: [Double], _ path: [Double], _ window: Double) -> [Double] {
        var first = 0, result: [Double] = []
        for (i, t) in times.enumerated() {
            while times[first] < t - 3 * window { first += 1 }
            var sum = 0.0, weight = 0.0, j = first
            while j < times.count, times[j] <= t + 3 * window {
                let d = (times[j] - t) / window, w = exp(-d * d / 2)
                sum += path[j] * w
                weight += w
                j += 1
            }
            result.append(sum / weight - path[i])
        }
        return result
    }

    /// Shift for the frame on screen at `s`, which is the last one that started by then.
    func offset(at s: Double) -> (x: Double, y: Double) {
        let t = Int((s * Self.unit).rounded()) + 10
        var lo = 0, hi = times.count
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if times[mid] <= t { lo = mid } else { hi = mid }
        }
        return (Double(xs[lo]) / Self.unit, Double(ys[lo]) / Self.unit)
    }

    /// For the same frames played backwards from `end`.
    func reversed(end: Double) -> Steady {
        var r = self
        let frame = times.count > 1 ? (times[times.count - 1] - times[0]) / (times.count - 1) : 0
        r.times = times.reversed().map { max(0, Int(end * Self.unit) - $0 - frame) }
        r.xs = xs.reversed()
        r.ys = ys.reversed()
        return r
    }
}

/// Finds how far the picture moved between two frames from their brightness averaged along
/// columns and rows. Light on the phone, and unbothered by small things moving in the shot.
enum MotionEstimator {
    /// Removes slow brightness changes so only detail is compared.
    static func detail(_ profile: [Float]) -> [Float] {
        let reach = max(profile.count / 16, 2)
        var sums: [Float] = [0]
        for v in profile { sums.append(sums[sums.count - 1] + v) }
        return profile.indices.map { i in
            let a = max(0, i - reach), b = min(profile.count, i + reach + 1)
            return profile[i] - (sums[b] - sums[a]) / Float(b - a)
        }
    }

    /// How many samples the content moved from `a` to `b`. Both need `detail` applied first.
    static func shift(from a: [Float], to b: [Float], reach: Int) -> Double {
        let n = min(a.count, b.count)
        guard n > reach * 2 + 8, a.contains(where: { abs($0) > 0.3 }) else { return 0 }
        var errors: [Float] = []
        errors.reserveCapacity(reach * 2 + 1)
        a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in
                for s in -reach...reach {
                    var sum: Float = 0
                    var i = max(0, -s)
                    let end = min(n, n - s)
                    let count = end - i
                    while i < end {
                        let d = a[i] - b[i + s]
                        sum += d * d
                        i += 1
                    }
                    errors.append(sum / Float(count))
                }
            }
        }
        let best = errors.indices.min { errors[$0] < errors[$1] } ?? reach
        var result = Double(best - reach)
        if best > 0, best < errors.count - 1 {
            let l = Double(errors[best - 1]), m = Double(errors[best]), r = Double(errors[best + 1])
            let curve = l - 2 * m + r
            if curve > 1e-9 { result += 0.5 * (l - r) / curve }
        }
        return result
    }
}

extension Placement {
    /// Shifts the picture behind its window, enlarging it so no edge shows.
    func steadied(_ d: (x: Double, y: Double), margin: Double) -> Placement {
        guard margin > 0 else { return self }
        var p = self
        let s = 1 / (1 - 2 * margin), cx = visible.midX, cy = visible.midY
        p.frame = NRect(x: cx + (frame.x - cx) * s, y: cy + (frame.y - cy) * s, w: frame.w * s, h: frame.h * s)
        let a = p.toCanvas(NRect(x: 0, y: 0, w: 0, h: 0)), b = p.toCanvas(NRect(x: d.x, y: d.y, w: 0, h: 0))
        p.frame.x = min(max(p.frame.x + b.x - a.x, visible.x + visible.w - p.frame.w), visible.x)
        p.frame.y = min(max(p.frame.y + b.y - a.y, visible.y + visible.h - p.frame.h), visible.y)
        return p
    }

    /// Enlarges toward `rect` (source coordinates). Never uncovers canvas that was covered before.
    func zoomed(to rect: NRect, progress: Double) -> Placement {
        let box = toCanvas(rect)
        let full = min(max(min(1 / max(box.w, 0.01), 1 / max(box.h, 0.01)), 1), 8)
        let k = 1 + (full - 1) * progress
        func move(_ center: Double, _ from: Double, _ size: Double) -> Double {
            min(max(0.5 - center * full, (from + size) * (1 - full)), from * (1 - full)) * progress
        }
        let dx = move(box.midX, visible.x, visible.w), dy = move(box.midY, visible.y, visible.h)
        func apply(_ r: NRect) -> NRect { NRect(x: r.x * k + dx, y: r.y * k + dy, w: r.w * k, h: r.h * k) }
        var p = self
        p.frame = apply(frame)
        p.visible = apply(visible)
        return p
    }
}

extension Clip {
    /// Adds everything that moves over time to a clip's resting place on the canvas.
    func moving(_ rest: Placement, at s: Double) -> Placement {
        var p = rest
        if let focus { p = p.focused(on: focus.point(at: s)) }
        if let steady { p = p.steadied(steady.offset(at: s), margin: steady.margin) }
        if let zoom = zooms.first(where: { $0.isActive(at: s) }) {
            p = p.zoomed(to: zoom.rect, progress: zoom.progress(at: s, rate: rate(atSource: s)))
        }
        return p
    }
}

extension Project {
    /// Where the clip's frame is at source time `s`, with zooms and steadying.
    func placement(of c: Clip, at s: Double) -> Placement { c.moving(placement(of: c), at: s) }
}
