import Foundation

/// Short sounds made from scratch, so there's nothing to license or download.
enum SoundEffect: String, CaseIterable, Sendable {
    case whoosh, pop, ding, click, boom, riser, sparkle, bleep, buzzer, shutter
    static let rate = 48_000.0

    var length: Double {
        switch self {
        case .whoosh: return 0.6
        case .pop: return 0.15
        case .ding: return 1.6
        case .click: return 0.06
        case .boom: return 1.4
        case .riser: return 2
        case .sparkle: return 1.2
        case .bleep: return 0.8
        case .buzzer: return 0.7
        case .shutter: return 0.25
        }
    }

    func samples() -> [Float] {
        let count = Int(length * Self.rate)
        var result: [Double] = []
        result.reserveCapacity(count)
        var phase = 0.0, low = 0.0, band = 0.0
        /// Adds to a running phase, so gliding tones never click.
        func tone(_ hertz: Double) -> Double {
            phase += hertz / Self.rate
            return sin(2 * .pi * phase)
        }
        /// Noise around a pitch.
        func breath(_ n: Int, _ hertz: Double, _ narrow: Double) -> Double {
            let f = 2 * sin(.pi * min(hertz, 7000) / Self.rate)
            let noise = Chance.value(n, 7) * 2 - 1
            low += f * band
            let high = noise - low - narrow * band
            band += f * high
            return band
        }
        for n in 0..<count {
            let t = Double(n) / Self.rate, p = t / length
            let v: Double
            switch self {
            case .whoosh:
                let shape = pow(sin(.pi * p), 2)
                v = breath(n, 400 + 3200 * shape, 0.6) * shape
            case .pop:
                v = tone(900 * exp(-t * 14) + 180) * exp(-t * 34)
            case .ding:
                let a = sin(2 * .pi * 1318.5 * t) * exp(-t * 3.2)
                let b = sin(2 * .pi * 2637 * t) * exp(-t * 5) * 0.4
                let c = sin(2 * .pi * 5290 * t) * exp(-t * 9) * 0.15
                v = a + b + c
            case .click:
                v = breath(n, 3500, 0.5) * exp(-t * 160)
            case .boom:
                let body = tone(42 + 90 * exp(-t * 16)) * exp(-t * 3.4)
                v = body + breath(n, 500, 1) * exp(-t * 22) * 0.5
            case .riser:
                let grow = p * p
                v = (breath(n, 300 + 5500 * grow, 0.4) * 0.8 + tone(180 + 1100 * grow) * 0.35) * grow
            case .sparkle:
                var sum = 0.0
                for (i, hertz) in [1568.0, 2093, 2637, 3136, 4186].enumerated() {
                    let at = t - Double(i) * 0.09
                    if at > 0 { sum += sin(2 * .pi * hertz * at) * exp(-at * 7) * 0.5 }
                }
                v = sum
            case .bleep:
                v = tone(1000)
            case .buzzer:
                v = tanh(3 * tone(130)) * 0.8 + tanh(2 * sin(2 * .pi * 137 * t)) * 0.4
            case .shutter:
                let second = t - 0.11
                v = breath(n, 2600, 0.7) * (exp(-t * 120) + (second > 0 ? 0.8 * exp(-second * 90) : 0))
            }
            // Never starts or stops with a click.
            result.append(v * min(1, t / 0.002, (length - t) / 0.01))
        }
        let peak = max(result.map(abs).max() ?? 1, 1e-6)
        return result.map { Float($0 / peak * 0.8) }
    }
}

enum VoiceKind: String, Codable, CaseIterable, Sendable {
    case deep, high, robot, echo, phone, cave
}

/// Changes a voice while keeping it exactly in time with the picture.
final class VoiceChanger {
    private struct Channel {
        var memory: [Float]
        var low = 0.0, high = 0.0, last = 0.0
        init(_ size: Int) { memory = [Float](repeating: 0, count: size) }
    }
    private let kind: VoiceKind
    private let rate: Double
    private let size: Int
    private var channels: [Channel]
    private var position = 0
    private var grain = 0.0

    init(_ kind: VoiceKind, rate: Double = 48_000) {
        self.kind = kind
        self.rate = rate
        size = Int(rate / 2)
        channels = [Channel(size), Channel(size)]
    }

    func process(_ left: [Float], _ right: [Float]) -> (left: [Float], right: [Float]) {
        var l = left, r = right
        for i in l.indices {
            step()
            l[i] = Float(sample(Double(left[i]), 0))
            r[i] = Float(sample(Double(right[i]), 1))
            position += 1
        }
        return (l, r)
    }

    private var window: Double { rate * 0.045 }

    private func step() {
        let ratio: Double
        switch kind {
        case .deep: ratio = 0.76
        case .high: ratio = 1.5
        default: return
        }
        // Reading faster or slower than writing changes the pitch; the read point wraps within the window.
        grain += (1 - ratio) / window
        grain -= grain.rounded(.down)
    }

    private func past(_ c: Int, _ delay: Double) -> Double {
        let whole = Int(delay), part = delay - Double(whole)
        let a = channels[c].memory[((position - whole) % size + size) % size]
        let b = channels[c].memory[((position - whole - 1) % size + size) % size]
        return Double(a) * (1 - part) + Double(b) * part
    }

    private func soft(_ v: Double) -> Double { abs(v) < 0.6 ? v : (v < 0 ? -1 : 1) * (0.6 + 0.4 * tanh((abs(v) - 0.6) / 0.4)) }

    private func sample(_ v: Double, _ c: Int) -> Double {
        let slot = position % size
        switch kind {
        case .deep, .high:
            channels[c].memory[slot] = Float(v)
            // Two read points half a window apart, each fading out as it wraps.
            let other = grain < 0.5 ? grain + 0.5 : grain - 0.5
            let a = past(c, grain * window) * pow(sin(.pi * grain), 2)
            let b = past(c, other * window) * pow(sin(.pi * other), 2)
            return soft(a + b)
        case .robot:
            let t = Double(position) / rate
            channels[c].memory[slot] = Float(v)
            let comb = v + past(c, rate * 0.008) * 0.7
            return soft(comb * (0.35 + 0.65 * sin(2 * .pi * 55 * t)) * 1.1)
        case .echo:
            let out = v + past(c, rate * 0.28) * 0.45
            channels[c].memory[slot] = Float(out)
            return soft(out)
        case .cave:
            var wet = 0.0
            for (delay, level) in [(0.037, 0.32), (0.061, 0.27), (0.097, 0.22), (0.149, 0.16)] { wet += past(c, rate * delay) * level }
            channels[c].memory[slot] = Float(v + wet * 0.72)
            return soft(v * 0.75 + wet)
        case .phone:
            let a = 1 - exp(-2 * .pi * 3000 / rate), b = 1 - exp(-2 * .pi * 420 / rate)
            channels[c].low += a * (v - channels[c].low)
            channels[c].high += b * (channels[c].low - channels[c].high)
            return tanh((channels[c].low - channels[c].high) * 4) * 0.5
        }
    }
}
