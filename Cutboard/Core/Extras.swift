import Foundation

// MARK: Speed curves

/// Speed multipliers spread evenly over a stretch of the source. Anchored to source time, so
/// splitting or trimming the clip doesn't change how the rest of it plays.
struct SpeedCurve: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var rates: [Double]
}

enum CurvePreset: String, CaseIterable, Sendable {
    case none, montage, hero, bullet, jump, rampUp, rampDown

    var label: String {
        switch self {
        case .rampUp: return "Ramp up"
        case .rampDown: return "Ramp down"
        default: return rawValue.capitalized
        }
    }
    var rates: [Double] {
        switch self {
        case .none: return []
        case .montage: return [2, 2, 1.5, 1, 0.5, 0.4, 0.4, 0.5, 1, 1.5, 2, 2]
        case .hero: return [2, 2, 1.5, 1, 0.5, 0.3, 0.3, 0.3, 0.5, 1, 1.5, 2]
        case .bullet: return [4, 4, 3, 1.5, 0.4, 0.25, 0.25, 0.4, 1.5, 3, 4, 4]
        case .jump: return [0.6, 0.6, 0.8, 2, 4, 5, 5, 4, 2, 0.8, 0.6, 0.6]
        case .rampUp: return [0.5, 0.5, 0.6, 0.8, 1, 1.2, 1.5, 1.8, 2.2, 2.6, 3, 3]
        case .rampDown: return [3, 3, 2.6, 2.2, 1.8, 1.5, 1.2, 1, 0.8, 0.6, 0.5, 0.5]
        }
    }
}

/// A stretch of a clip that plays at one constant speed. `local` counts from the start of the clip.
struct SpeedPiece: Hashable, Sendable {
    var sourceStart: Double, sourceEnd: Double
    var localStart: Double, localEnd: Double
}

extension Clip {
    var pieces: [SpeedPiece] {
        var edges = [trimStart, trimEnd]
        if let c = curve, !c.rates.isEmpty, c.end > c.start {
            let width = (c.end - c.start) / Double(c.rates.count)
            for i in 0...c.rates.count {
                let edge: Double = c.start + Double(i) * width
                if edge > trimStart + 1e-6, edge < trimEnd - 1e-6 { edges.append(edge) }
            }
            edges.sort()
        }
        var result: [SpeedPiece] = [], local = 0.0
        for (a, b) in zip(edges, edges.dropFirst()) where b > a {
            let length = (b - a) / rate(atSource: (a + b) / 2)
            result.append(SpeedPiece(sourceStart: a, sourceEnd: b, localStart: local, localEnd: local + length))
            local += length
        }
        return result
    }

    func rate(atSource s: Double) -> Double {
        guard let c = curve, !c.rates.isEmpty, s >= c.start, s < c.end else { return speed }
        let i = Int((s - c.start) / (c.end - c.start) * Double(c.rates.count))
        return speed * c.rates[min(max(i, 0), c.rates.count - 1)]
    }

    /// The same clip playing backwards from a file that holds only the trimmed part, reversed.
    func reversed(fileName: String, sourceDuration newDuration: Double) -> Clip {
        var c = self
        let end = trimEnd, length = min(trimEnd - trimStart, newDuration)
        c.fileName = fileName
        c.sourceDuration = newDuration
        c.trimStart = 0
        c.trimEnd = length
        if let v = curve { c.curve = SpeedCurve(start: end - v.end, end: end - v.start, rates: v.rates.reversed()) }
        c.blurs = blurs.filter { $0.end > trimStart && $0.start < trimEnd }.map { blur in
            var b = blur
            b.start = end - blur.end
            b.end = end - blur.start
            b.keyframes = blur.keyframes.reversed().map { BlurKeyframe(time: end - $0.time, rect: $0.rect) }
            return b
        }
        c.zooms = zooms.filter { $0.end > trimStart && $0.start < trimEnd }.map {
            ZoomMoment(start: end - $0.end, end: end - $0.start, rect: $0.rect)
        }
        c.steady = steady?.reversed(end: end)
        c.focus = focus?.reversed(end: end)
        c.cleanSound = nil // reversed files have no sound
        c.voice = nil
        c.voiceSound = nil
        return c
    }
}

// MARK: Cutouts

enum CutoutMode: String, Codable, CaseIterable, Sendable { case none, greenScreen, person }

struct Cutout: Codable, Hashable, Sendable {
    var mode: CutoutMode = .none
    var colorHex = "00FF00"
    var tolerance = 0.35
    var softness = 0.2

    /// Color with the key color made transparent and its spill removed. Channels are 0...1.
    func key(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double, a: Double) {
        let v = Int(colorHex, radix: 16) ?? 0x00FF00
        let kr = Double(v >> 16 & 255) / 255, kg = Double(v >> 8 & 255) / 255, kb = Double(v & 255) / 255
        // Compare hue only (chroma plane), so shadows on the screen still key out.
        func chroma(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double) {
            (-0.169 * r - 0.331 * g + 0.5 * b, 0.5 * r - 0.419 * g - 0.081 * b)
        }
        let (cb, cr) = chroma(r, g, b), (kcb, kcr) = chroma(kr, kg, kb)
        let length = max((kcb * kcb + kcr * kcr).squareRoot(), 0.05)
        let distance = ((cb - kcb) * (cb - kcb) + (cr - kcr) * (cr - kcr)).squareRoot() / length
        let edge = tolerance + 0.2
        let alpha = min(max((distance - edge) / max(softness * 0.5, 0.01), 0), 1)
        var g = g, b = b
        if kg > kr, kg > kb { g = min(g, max(r, b)) } else if kb > kr, kb > kg { b = min(b, max(r, g)) }
        return (r, g, b, alpha)
    }
}

// MARK: Overlays

/// Position of an overlay. `scale` 1 fits it inside the canvas; rotation is clockwise degrees.
struct Pose: Codable, Hashable, Sendable {
    var x = 0.5, y = 0.5, scale = 0.45, rotation = 0.0

    static func lerp(_ a: Pose, _ b: Pose, _ p: Double) -> Pose {
        Pose(x: a.x + (b.x - a.x) * p, y: a.y + (b.y - a.y) * p,
             scale: a.scale + (b.scale - a.scale) * p, rotation: a.rotation + (b.rotation - a.rotation) * p)
    }
}

struct PoseKeyframe: Codable, Hashable, Sendable {
    var time: Double
    var pose: Pose
}

/// A video, photo or sticker on top of the main clips. Keyframes use the overlay's source time.
struct OverlayItem: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var fileName: String
    var isStill: Bool
    var sourceDuration: Double
    var sourceWidth: Double
    var sourceHeight: Double
    var start: Double
    var trimStart = 0.0
    var length: Double
    var opacity = 1.0
    var volume = 1.0
    var flipped = false
    var cutout = Cutout()
    /// Never empty, sorted by time.
    var keyframes = [PoseKeyframe(time: 0, pose: Pose())]
    var style: OverlayStyle {
        get { styleValues ?? OverlayStyle() }
        set { styleValues = newValue == OverlayStyle() ? nil : newValue }
    }
    private(set) var styleValues: OverlayStyle?

    var end: Double { start + length }
    func isActive(at t: Double) -> Bool { t >= start && t < end }
    func sourceTime(at t: Double) -> Double { trimStart + t - start }

    func pose(at s: Double) -> Pose {
        guard let first = keyframes.first else { return Pose() }
        guard let next = keyframes.firstIndex(where: { $0.time > s }) else { return keyframes[keyframes.count - 1].pose }
        if next == 0 { return first.pose }
        let a = keyframes[next - 1], b = keyframes[next]
        // Ease in and out between keyframes.
        let p = (s - a.time) / max(b.time - a.time, 1e-9)
        return .lerp(a.pose, b.pose, p * p * (3 - 2 * p))
    }

    mutating func setPose(_ pose: Pose, at s: Double) {
        if keyframes.count > 1 { addKeyframe(at: s, pose: pose) } else {
            keyframes = [PoseKeyframe(time: keyframes.first?.time ?? s, pose: pose)]
        }
    }
    mutating func addKeyframe(at s: Double, pose: Pose? = nil) {
        let value = pose ?? self.pose(at: s)
        keyframes.removeAll { abs($0.time - s) < BlurRegion.keyframeTolerance }
        keyframes.append(PoseKeyframe(time: s, pose: value))
        keyframes.sort { $0.time < $1.time }
    }

    /// Moves or retimes the item. Changing only the start cuts into the media instead of sliding it.
    mutating func retime(start newStart: Double, end newEnd: Double) {
        let moved = abs((newEnd - newStart) - length) < 1e-6
        if !moved, abs(newStart - start) > 1e-6 {
            let cut = isStill ? newStart - start : max(newStart - start, -trimStart)
            start += cut
            if !isStill { trimStart += cut }
            length -= cut
        } else {
            start = newStart
            length = isStill ? newEnd - newStart : min(newEnd - newStart, sourceDuration - trimStart)
        }
    }
}

extension Project {
    /// Size of an overlay as fractions of the canvas width and height.
    func overlaySize(_ item: OverlayItem, scale: Double) -> (w: Double, h: Double) {
        let relative = item.sourceWidth / max(item.sourceHeight, 1) / canvasRatio
        return relative > 1 ? (scale, scale / relative) : (scale * relative, scale)
    }

    /// Replaces clip `index` with only the given source ranges of it.
    mutating func keep(_ ranges: [ClosedRange<Double>], ofClip index: Int) {
        let source = clips[index]
        var parts: [Clip] = ranges.compactMap { range in
            let a = max(range.lowerBound, source.trimStart), b = min(range.upperBound, source.trimEnd)
            guard b - a >= Clip.minimumDuration * source.speed else { return nil }
            var part = source.duplicated()
            part.trimStart = a
            part.trimEnd = b
            part.transition = .none
            return part
        }
        guard !parts.isEmpty else { return }
        parts[parts.count - 1].transition = source.transition
        clips.replaceSubrange(index...index, with: parts)
    }
}

// MARK: Captions and silence

struct SpokenWord: Hashable, Sendable {
    var text: String
    var start: Double
    var end: Double
    /// For a whole line: when each of its words starts.
    var wordStarts: [Double] = []
}

enum SpeechTools {
    /// Groups words into short on-screen lines, breaking at pauses and sentence ends.
    static func lines(_ words: [SpokenWord], maxCharacters: Int = 26, maxGap: Double = 0.6) -> [SpokenWord] {
        var result: [SpokenWord] = []
        var fresh = true
        for word in words where !word.text.isEmpty {
            if !fresh, let last = result.last, word.start - last.end <= maxGap,
               last.text.count + 1 + word.text.count <= maxCharacters {
                result[result.count - 1].text += " " + word.text
                result[result.count - 1].end = max(last.end, word.end)
                result[result.count - 1].wordStarts.append(word.start)
            } else {
                result.append(word)
                result[result.count - 1].wordStarts = [word.start]
            }
            fresh = word.text.last.map { ".?!".contains($0) } ?? false
        }
        // Hold each line briefly so it doesn't flicker, without running into the next one.
        for i in result.indices {
            let next = i + 1 < result.count ? result[i + 1].start : .infinity
            result[i].end = min(max(result[i].end + 0.25, result[i].start + 0.6), max(next, result[i].start + 0.1))
        }
        return result
    }

    /// Parts worth keeping, given loudness samples `step` seconds apart. Nil when there's nothing to cut.
    static func loudRanges(_ levels: [Double], step: Double, offset: Double,
                           minimumSilence: Double = 0.5, padding: Double = 0.12) -> [ClosedRange<Double>]? {
        guard !levels.isEmpty else { return nil }
        let sorted = levels.sorted()
        let loud = sorted[min(Int(Double(sorted.count) * 0.95), sorted.count - 1)]
        guard loud > 0.003 else { return nil } // no sound at all
        let threshold = max(loud * 0.08, 0.002), end = offset + Double(levels.count) * step
        var ranges: [ClosedRange<Double>] = []
        for (i, level) in levels.enumerated() where level >= threshold {
            let a = max(offset + Double(i) * step - padding, offset), b = min(offset + Double(i + 1) * step + padding, end)
            if let last = ranges.last, a - last.upperBound < minimumSilence - 2 * padding {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, b)
            } else {
                ranges.append(a...b)
            }
        }
        let kept = ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        return kept < end - offset - 0.3 ? ranges : nil
    }
}
