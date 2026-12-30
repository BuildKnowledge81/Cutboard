import Foundation

// MARK: Effects

enum EffectKind: String, Codable, CaseIterable, Sendable {
    case glow, dream, grain, oldFilm, vhs, glitch, colorSplit, shake, pulse, flash, mirror, kaleidoscope, comic, pixels

    var label: String {
        switch self {
        case .oldFilm: return "Old film"
        case .vhs: return "VHS"
        case .colorSplit: return "Color split"
        default: return rawValue.capitalized
        }
    }
}

struct ClipEffect: Codable, Hashable, Sendable {
    var kind: EffectKind
    var strength = 0.6
}

/// Repeatable randomness, so the preview and the export show the same glitch at the same moment.
enum Chance {
    /// 0..<1, always the same for the same step and salt.
    static func value(_ step: Int, _ salt: Int = 0) -> Double {
        var x = UInt64(bitPattern: Int64(step)) &* 0x9E37_79B9_7F4A_7C15
        x ^= UInt64(bitPattern: Int64(salt)) &* 0xC2B2_AE3D_27D4_EB4F
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return Double(x >> 11) / Double(1 << 53)
    }
}

// MARK: Color

/// Finer color settings, added after the first release.
struct Tone: Codable, Hashable, Sendable {
    var highlights = 0.0    // -1...1
    var shadows = 0.0       // -1...1
    var tint = 0.0          // -1 green ... 1 pink
    var fade = 0.0          // 0...1 lifts the blacks
    var grain = 0.0         // 0...1
}

/// A color table from a .cube file, the format other editors and cameras use for looks.
struct ColorTable: Hashable, Sendable {
    var size: Int
    /// Red, green, blue, alpha for every step, red changing fastest.
    var values: [Float]

    init?(cube text: String) {
        var size = 0, low = [0.0, 0.0, 0.0], high = [1.0, 1.0, 1.0]
        var values: [Float] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            switch parts[0] {
            case "LUT_3D_SIZE":
                guard parts.count > 1, let n = Int(parts[1]), (2...64).contains(n) else { return nil }
                size = n
                values.reserveCapacity(n * n * n * 4)
            case "LUT_1D_SIZE": return nil
            case "DOMAIN_MIN": low = parts.dropFirst().compactMap { Double($0) }
            case "DOMAIN_MAX": high = parts.dropFirst().compactMap { Double($0) }
            default:
                guard parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else { continue }
                guard r.isFinite, g.isFinite, b.isFinite else { return nil }
                values.append(min(max(r, 0), 1))
                values.append(min(max(g, 0), 1))
                values.append(min(max(b, 0), 1))
                values.append(1)
            }
        }
        guard size > 0, values.count == size * size * size * 4,
              low == [0, 0, 0], high == [1, 1, 1] else { return nil }
        self.size = size
        self.values = values
    }
}

extension Clip {
    /// Everything about color and effects from another clip.
    mutating func copyLook(from o: Clip) {
        preset = o.preset
        presetStrength = o.presetStrength
        adjustments = o.adjustments
        toneValues = o.toneValues
        lutFile = o.lutFile
        effect = o.effect
    }

    /// The file this clip's sound comes from.
    var soundFile: String { voiceSound ?? cleanSound ?? fileName }
}

// MARK: Backdrop and frame

/// Shrinks the picture onto a backdrop with round corners and a shadow, as screen recordings are often shown.
struct ScreenFrame: Codable, Hashable, Sendable {
    /// Space around the picture, as a fraction of the canvas.
    var padding = 0.08
    /// Fraction of the picture's shorter side.
    var corner = 0.06
    var shadow = true
}

extension CanvasBackground {
    /// Top-left and bottom-right colors.
    var gradient: (String, String)? {
        switch self {
        case .black, .white, .blurred: return nil
        case .sunset: return ("FF7A59", "B5179E")
        case .ocean: return ("3BC9F5", "2746D8")
        case .forest: return ("9BE15D", "00806B")
        case .candy: return ("FFA6D9", "8A7CFF")
        case .night: return ("39406B", "0B0D1C")
        }
    }
    var label: String { rawValue.capitalized }
}

// MARK: Following the action when the shape changes

/// Where the interesting part of the picture is over time, in source time and source coordinates.
struct FocusPath: Codable, Hashable, Sendable {
    private(set) var times: [Double]
    private(set) var xs: [Double]
    private(set) var ys: [Double]

    /// Smooths the raw path so the picture glides instead of twitching.
    init?(times: [Double], xs: [Double], ys: [Double], window: Double = 0.7) {
        guard !times.isEmpty, times.count == xs.count, times.count == ys.count else { return nil }
        func smooth(_ path: [Double]) -> [Double] {
            // Small wobbles hold still; only real moves count.
            var held = path[0]
            let calm = path.map { v -> Double in
                if abs(v - held) > 0.06 { held = v }
                return held
            }
            return times.map { t -> Double in
                var sum = 0.0, weight = 0.0
                for (i, u) in times.enumerated() where abs(u - t) < 3 * window {
                    let d = (u - t) / window
                    let w = exp(-d * d / 2)
                    sum += calm[i] * w
                    weight += w
                }
                return sum / weight
            }
        }
        self.times = times
        self.xs = smooth(xs).map { ($0 * 10_000).rounded() / 10_000 }
        self.ys = smooth(ys).map { ($0 * 10_000).rounded() / 10_000 }
    }

    func point(at t: Double) -> (x: Double, y: Double) {
        guard let next = times.firstIndex(where: { $0 > t }) else { return (xs[xs.count - 1], ys[ys.count - 1]) }
        if next == 0 { return (xs[0], ys[0]) }
        let p = (t - times[next - 1]) / max(times[next] - times[next - 1], 1e-9)
        return (xs[next - 1] + (xs[next] - xs[next - 1]) * p, ys[next - 1] + (ys[next] - ys[next - 1]) * p)
    }

    /// For the same frames played backwards from `end`.
    func reversed(end: Double) -> FocusPath {
        var r = self
        r.times = times.reversed().map { end - $0 }
        r.xs = xs.reversed()
        r.ys = ys.reversed()
        return r
    }
}

extension Placement {
    /// Slides an oversized picture so `point` (source coordinates) is as central as possible, never uncovering an edge.
    func focused(on point: (x: Double, y: Double)) -> Placement {
        let at = toCanvas(NRect(x: point.x, y: point.y, w: 0, h: 0))
        func shift(_ center: Double, _ from: Double, _ size: Double) -> Double {
            guard size > 1.0001, from <= 0.0001, from + size >= 0.9999 else { return 0 }
            return min(max(0.5 - center, 1 - from - size), -from)
        }
        let dx = shift(at.x, visible.x, visible.w), dy = shift(at.y, visible.y, visible.h)
        var p = self
        p.frame.x += dx
        p.visible.x += dx
        p.frame.y += dy
        p.visible.y += dy
        return p
    }
}

// MARK: Overlay styling

enum OverlayShape: String, Codable, CaseIterable, Sendable { case square, rounded, circle }

enum BlendKind: String, Codable, CaseIterable, Sendable {
    case normal, screen, multiply, soft
    var label: String { self == .soft ? "Soft light" : rawValue.capitalized }
}

/// How an overlay comes in, and goes out again.
enum EntranceKind: String, Codable, CaseIterable, Sendable { case none, fade, pop, slide, spin }

struct OverlayStyle: Codable, Hashable, Sendable {
    var shape = OverlayShape.square
    var border = false
    var shadow = false
    var blend = BlendKind.normal
    var entrance = EntranceKind.none
    /// Recolors drawn shapes.
    var tintHex: String?
}

extension OverlayItem {
    /// 0 when entering or leaving, 1 while fully shown.
    func entranceProgress(at t: Double) -> Double {
        let ramp = min(0.35, length / 3)
        guard style.entrance != .none, ramp > 0 else { return 1 }
        let p = min(max(min((t - start) / ramp, (end - t) / ramp), 0), 1)
        return 1 - (1 - p) * (1 - p)
    }
}

/// Simple drawings to point at things.
enum ShapeKind: String, CaseIterable, Sendable {
    case arrow, circle, box, line, check, cross, star, heart
    var icon: String {
        switch self {
        case .arrow: return "arrow.right"
        case .circle: return "circle"
        case .box: return "square"
        case .line: return "line.diagonal"
        case .check: return "checkmark"
        case .cross: return "xmark"
        case .star: return "star.fill"
        case .heart: return "heart.fill"
        }
    }
}

// MARK: Text styling

/// How the words of a text react to being spoken.
enum WordStyle: String, Codable, CaseIterable, Sendable {
    case highlight, reveal
    var label: String { self == .highlight ? "Highlight" : "One by one" }
}

/// One-tap text designs.
enum TextPreset: String, CaseIterable, Sendable {
    case plain, bold, label, neon, spoken, typewriter
    var label: String {
        switch self {
        case .spoken: return "Word by word"
        default: return rawValue.capitalized
        }
    }
}

extension TextOverlay {
    mutating func apply(_ preset: TextPreset) {
        (colorHex, font, hasBackground, hasOutline, animation) = ("FFFFFF", .rounded, false, false, .fade)
        (glow, wordStyle, highlightHex) = (nil, nil, nil)
        switch preset {
        case .plain: break
        case .bold: (colorHex, hasOutline, animation) = ("FFD60A", true, .pop)
        case .label: (font, hasBackground, animation) = (.standard, true, .slide)
        case .neon: (colorHex, glow) = ("5CF2FF", true)
        case .spoken: (hasOutline, wordStyle, highlightHex, animation) = (true, .highlight, "FFD60A", .pop)
        case .typewriter: (font, animation) = (.mono, .typewriter)
        }
    }

    /// Ranges of the words inside `text`.
    var wordRanges: [Range<String.Index>] {
        text.split(whereSeparator: \.isWhitespace).map { $0.startIndex..<$0.endIndex }
    }

    /// Index of the word being spoken at timeline time `t`. Spread evenly when the real timing isn't known
    /// or no longer fits because the words were edited.
    func spokenWord(at t: Double) -> Int {
        let count = wordRanges.count
        guard count > 0 else { return 0 }
        if let wordTimes, wordTimes.count == count {
            return max((wordTimes.lastIndex { $0 <= t - start + 0.02 } ?? 0), 0)
        }
        return min(max(Int((t - start) / max(end - start, 0.01) * Double(count)), 0), count - 1)
    }

    /// Number of characters a typewriter has typed by `t`.
    func typed(at t: Double) -> Int {
        let time = min(Double(text.count) / 18, (end - start) * 0.6)
        guard time > 0 else { return text.count }
        return min(max(Int((t - start) / time * Double(text.count)) + 1, 0), text.count)
    }
}

// MARK: Export

enum ExportPlan {
    /// H.264 stops here; bigger pictures need HEVC.
    static let longestH264Side = 4096.0

    static func needsHEVC(_ size: PixelSize) -> Bool { max(size.width, size.height) > longestH264Side }

    static func videoBitrate(_ size: PixelSize, fps: Int, hevc: Bool) -> Double {
        let pixels = size.width * size.height * 30 * pow(Double(fps) / 30, 0.7)
        return min(max(pixels * (hevc ? 0.075 : 0.14), 800_000), hevc ? 60_000_000 : 100_000_000)
    }

    static func bytes(_ size: PixelSize, fps: Int, hevc: Bool, duration: Double) -> Double {
        (videoBitrate(size, fps: fps, hevc: hevc) + 192_000) / 8 * duration
    }
}
