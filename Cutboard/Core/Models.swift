import Foundation

/// Rectangle in normalized coordinates (0...1), origin at the TOP-left.
struct NRect: Codable, Hashable, Sendable {
    var x: Double, y: Double, w: Double, h: Double
    var midX: Double { x + w / 2 }
    var midY: Double { y + h / 2 }

    static let full = NRect(x: 0, y: 0, w: 1, h: 1)

    /// Keeps the size sane and at least part of the box on the frame.
    func clamped(minSize: Double = 0.02) -> NRect {
        let cw = min(max(w, minSize), 1), ch = min(max(h, minSize), 1)
        return NRect(x: min(max(x, -cw / 2), 1 - cw / 2),
                     y: min(max(y, -ch / 2), 1 - ch / 2), w: cw, h: ch)
    }

    static func lerp(_ a: NRect, _ b: NRect, _ p: Double) -> NRect {
        NRect(x: a.x + (b.x - a.x) * p, y: a.y + (b.y - a.y) * p,
              w: a.w + (b.w - a.w) * p, h: a.h + (b.h - a.h) * p)
    }
}

struct BlurKeyframe: Codable, Hashable, Sendable {
    var time: Double
    var rect: NRect
}

enum BlurStyle: String, Codable, CaseIterable, Sendable { case blur, pixelate, solid }
enum BlurShape: String, Codable, CaseIterable, Sendable { case rectangle, ellipse }

/// A hidden area. Times are in the SOURCE video's clock and rects are relative to the source
/// frame, so a blur stays glued to what it covers when the clip is trimmed, split, moved,
/// sped up, zoomed or rotated.
struct BlurRegion: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var style: BlurStyle = .blur
    var shape: BlurShape = .ellipse
    var strength: Double = 0.6
    var feather: Double = 0.15
    /// Extra coverage around the box, as a fraction of its size.
    var margin: Double = 0.1
    var start: Double
    var end: Double
    /// Never empty, sorted by time.
    var keyframes: [BlurKeyframe]

    static let keyframeTolerance = 0.04

    var isAnimated: Bool { keyframes.count > 1 }
    func isActive(at t: Double) -> Bool { t >= start && t < end }

    func rect(at t: Double) -> NRect {
        guard let first = keyframes.first, let last = keyframes.last else {
            return NRect(x: 0, y: 0, w: 1, h: 1)
        }
        if t <= first.time { return first.rect }
        if t >= last.time { return last.rect }
        var lo = 0, hi = keyframes.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if keyframes[mid].time <= t { lo = mid } else { hi = mid }
        }
        let a = keyframes[lo], b = keyframes[hi]
        return .lerp(a.rect, b.rect, (t - a.time) / max(b.time - a.time, 1e-9))
    }

    /// Moves the box. A still box moves for its whole duration; an animated one gets a keyframe.
    mutating func setRect(_ rect: NRect, at t: Double) {
        if isAnimated { addKeyframe(at: t, rect: rect) } else {
            keyframes = [BlurKeyframe(time: keyframes.first?.time ?? t, rect: rect)]
        }
    }

    mutating func addKeyframe(at t: Double, rect: NRect? = nil) {
        let value = rect ?? self.rect(at: t)
        keyframes.removeAll { abs($0.time - t) < Self.keyframeTolerance }
        keyframes.append(BlurKeyframe(time: t, rect: value))
        keyframes.sort { $0.time < $1.time }
    }

    /// Replaces motion from `t` on with tracked motion; earlier motion is kept.
    mutating func applyTracking(_ tracked: [BlurKeyframe], from t: Double) {
        guard !tracked.isEmpty else { return }
        let hold = isAnimated ? keyframes.filter { $0.time < t - Self.keyframeTolerance } : []
        keyframes = hold + tracked.sorted { $0.time < $1.time }
    }

    mutating func clearMotion(at t: Double) {
        keyframes = [BlurKeyframe(time: t, rect: rect(at: t))]
    }
}

struct Adjustments: Codable, Hashable, Sendable {
    var exposure = 0.0      // -2...2 stops
    var brightness = 0.0    // -0.5...0.5
    var contrast = 1.0      // 0.5...1.5
    var saturation = 1.0    // 0...2
    var warmth = 0.0        // -1...1
    var sharpness = 0.0     // 0...1
    var vignette = 0.0      // 0...1
}

enum FilterPreset: String, Codable, CaseIterable, Sendable {
    case none, vivid, chrome, fade, instant, process, transfer, sepia, mono, noir
    case golden, frost, teal, matte, rose, dusk, punch
}

enum TransitionKind: String, Codable, CaseIterable, Sendable {
    case none, dissolve, black, slide, wipe
    case white, push, zoom, blur, spin, circle, glitch

    var label: String {
        switch self {
        case .black: return "Fade to black"
        case .white: return "Flash"
        case .push: return "Slide up"
        default: return rawValue.capitalized
        }
    }
}

struct Clip: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var fileName: String
    var isStill = false
    var sourceDuration: Double
    /// Upright display size of the source.
    var sourceWidth: Double
    var sourceHeight: Double

    var trimStart = 0.0
    var trimEnd: Double
    var speed = 1.0
    var curve: SpeedCurve?
    var volume = 1.0

    /// Part of the source frame that is shown.
    /// Stored as an optional so projects saved before cropping existed still open.
    var crop: NRect {
        get { cropBox ?? .full }
        set { cropBox = newValue == .full ? nil : newValue }
    }
    private(set) var cropBox: NRect?
    var quarterTurns = 0
    var flipped = false
    var zoom = 1.0
    var offsetX = 0.0
    var offsetY = 0.0

    var preset: FilterPreset = .none
    var adjustments = Adjustments()
    var blurs: [BlurRegion] = []
    var cutout = Cutout()

    // Added after the first release, so optional on disk.
    var zooms: [ZoomMoment] {
        get { zoomMoments ?? [] }
        set { zoomMoments = newValue.isEmpty ? nil : newValue }
    }
    private(set) var zoomMoments: [ZoomMoment]?
    /// Set when shake reduction is on.
    var steady: Steady?
    /// Cleaned copy of the clip's sound, on the same clock as the source.
    var cleanSound: String?
    /// How much of the filter shows; nil means all of it.
    var presetStrength: Double?
    var tone: Tone {
        get { toneValues ?? Tone() }
        set { toneValues = newValue == Tone() ? nil : newValue }
    }
    var toneValues: Tone?
    /// An imported color look (.cube) in the media folder.
    var lutFile: String?
    var effect: ClipEffect?
    var voice: VoiceKind?
    /// Copy of the clip's sound with the voice changed, on the same clock as the source.
    var voiceSound: String?
    /// Keeps the action in view when the picture is wider or taller than the canvas.
    var focus: FocusPath?

    /// Transition into the NEXT clip.
    var transition: TransitionKind = .none
    var transitionDuration = 0.5

    init(fileName: String, sourceDuration: Double, sourceWidth: Double, sourceHeight: Double, isStill: Bool = false) {
        self.fileName = fileName
        self.sourceDuration = sourceDuration
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.isStill = isStill
        trimEnd = isStill ? min(3, sourceDuration) : sourceDuration
    }

    var duration: Double { pieces.last?.localEnd ?? 0 }
}

enum TextAnimation: String, Codable, CaseIterable, Sendable { case none, fade, pop, slide, bounce, zoom, typewriter }

enum TextFont: String, Codable, CaseIterable, Sendable { case standard, rounded, serif, mono }

struct TextOverlay: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var text = "Your text"
    var start: Double
    var end: Double
    var x = 0.5
    var y = 0.8
    /// Fraction of the canvas' shorter side.
    var size = 0.08
    var colorHex = "FFFFFF"
    var font: TextFont = .rounded
    var hasBackground = false
    var hasOutline = false
    var animation: TextAnimation = .fade
    /// Made by auto captions, so all of them can be styled together.
    var isCaption = false
    // Added after the first release, so optional on disk.
    var glow: Bool?
    var wordStyle: WordStyle?
    var highlightHex: String?
    /// When each word is spoken, in seconds from `start`.
    var wordTimes: [Double]?

    func opacity(at t: Double) -> Double {
        guard t >= start, t < end else { return 0 }
        return animation == .none || animation == .typewriter ? 1 : progress(at: t)
    }

    private var rampLength: Double { min(isCaption ? 0.12 : 0.3, (end - start) / 3) }

    /// First moment the text is fully on screen. At `start` itself an animated text is still invisible.
    var settledTime: Double {
        animation == .typewriter ? start + (end - start) * 0.7 : start + rampLength + 0.02
    }

    /// 0 when entering or leaving, 1 while fully shown.
    func progress(at t: Double) -> Double {
        let ramp = rampLength
        return ramp <= 0 ? 1 : min(max(min((t - start) / ramp, (end - t) / ramp), 0), 1)
    }

    /// Takes everything but the words and timing from another text.
    mutating func copyStyle(from o: TextOverlay) {
        (x, y, size, colorHex, font) = (o.x, o.y, o.size, o.colorHex, o.font)
        (hasBackground, hasOutline, animation) = (o.hasBackground, o.hasOutline, o.animation)
        (glow, wordStyle, highlightHex) = (o.glow, o.wordStyle, o.highlightHex)
    }
}

struct AudioItem: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var fileName: String
    var title: String
    var sourceDuration: Double
    var start: Double
    var trimStart = 0.0
    var length: Double
    var volume = 0.8
    var fadeIn = 0.0
    var fadeOut = 0.0
    // Added after the first release, so optional on disk.
    /// Turns down while someone talks.
    var ducks: Bool?
    /// The untouched recording, when this one was cleaned up.
    var originalFile: String?
    var end: Double { start + length }
}

enum CanvasAspect: String, Codable, CaseIterable, Sendable {
    case original, portrait, landscape, square, feed
    var label: String {
        switch self {
        case .original: return "Original"
        case .portrait: return "9:16"
        case .landscape: return "16:9"
        case .square: return "1:1"
        case .feed: return "4:5"
        }
    }
}

enum CanvasBackground: String, Codable, CaseIterable, Sendable { case black, white, blurred, sunset, ocean, forest, candy, night }

struct Project: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var modified = Date()
    var clips: [Clip] = []
    var texts: [TextOverlay] = []
    var audio: [AudioItem] = []
    var overlays: [OverlayItem] = []
    var aspect: CanvasAspect = .original
    var background: CanvasBackground = .black
    var fillsCanvas = false
    /// Set when the picture sits on the backdrop with round corners.
    var frame: ScreenFrame?
}
