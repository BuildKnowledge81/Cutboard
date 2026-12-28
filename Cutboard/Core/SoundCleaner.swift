import Foundation

/// In-place FFT. Two real channels fit in one transform: left in `re`, right in `im`.
final class FFT {
    let size: Int
    private var cosines: [Float], sines: [Float], swaps: [Int]

    init(size: Int) {
        precondition(size > 1 && size & (size - 1) == 0)
        self.size = size
        cosines = []
        sines = []
        swaps = []
        for i in 0..<size / 2 {
            let angle: Double = 2 * Double.pi * Double(i) / Double(size)
            cosines.append(Float(cos(angle)))
            sines.append(Float(-sin(angle)))
        }
        let bits = size.trailingZeroBitCount
        for i in 0..<size {
            var flipped = 0
            for b in 0..<bits where i >> b & 1 == 1 { flipped |= 1 << (bits - 1 - b) }
            swaps.append(flipped)
        }
    }

    func forward(_ re: inout [Float], _ im: inout [Float]) {
        for i in 0..<size where swaps[i] > i {
            re.swapAt(i, swaps[i])
            im.swapAt(i, swaps[i])
        }
        re.withUnsafeMutableBufferPointer { re in
            im.withUnsafeMutableBufferPointer { im in
                cosines.withUnsafeBufferPointer { cosines in
                    sines.withUnsafeBufferPointer { sines in
                        var half = 1
                        while half < size {
                            let step = size / (half * 2)
                            var start = 0
                            while start < size {
                                for k in 0..<half {
                                    let c = cosines[k * step], s = sines[k * step], a = start + k, b = a + half
                                    let tr = re[b] * c - im[b] * s, ti = re[b] * s + im[b] * c
                                    re[b] = re[a] - tr
                                    im[b] = im[a] - ti
                                    re[a] += tr
                                    im[a] += ti
                                }
                                start += half * 2
                            }
                            half *= 2
                        }
                    }
                }
            }
        }
    }

    func inverse(_ re: inout [Float], _ im: inout [Float]) {
        forward(&im, &re)
        let k = 1 / Float(size)
        for i in 0..<size {
            re[i] *= k
            im[i] *= k
        }
    }
}

/// What the first listen learns: the steady background noise and how loud each moment is.
struct SoundProfile: Sendable {
    static let window = 2048, hop = 512
    var noise: [Float]
    var gains: [Float]
    /// Samples covered by each gain.
    var step: Int
}

private let analysisWindow: [Float] = (0..<SoundProfile.window).map { i -> Float in
    let angle: Double = 2 * Double.pi * Double(i) / Double(SoundProfile.window)
    return Float((0.5 - 0.5 * cos(angle)).squareRoot())
}

private func windowed(_ samples: [Float], from: Int) -> [Float] {
    var result = analysisWindow
    for i in result.indices { result[i] *= samples[from + i] }
    return result
}

/// Combined power of both channels, averaged over neighbouring bins.
private func power(_ re: [Float], _ im: [Float]) -> [Float] {
    let n = re.count, half = n / 2
    var raw = [Float](repeating: 0, count: half + 1), result = raw
    for k in 0...half {
        let m = (n - k) % n
        let a: Float = re[k] * re[k] + im[k] * im[k]
        let b: Float = re[m] * re[m] + im[m] * im[m]
        raw[k] = a + b
    }
    for k in 0...half {
        let sum: Float = raw[max(k - 1, 0)] + raw[k] + raw[min(k + 1, half)]
        result[k] = sum / 3
    }
    return result
}

final class SoundProfiler {
    private let fft = FFT(size: SoundProfile.window)
    private let step: Int
    private var left: [Float] = [], right: [Float] = []
    private var frames: [[Float]] = [], stride = 4, index = 0
    private var levels: [Float] = [], sum: Float = 0, count = 0

    init(rate: Double) { step = Int(rate * 0.05) }

    func add(_ l: [Float], _ r: [Float]) {
        for i in l.indices {
            sum += (l[i] * l[i] + r[i] * r[i]) / 2
            count += 1
            if count == step {
                levels.append((sum / Float(step)).squareRoot())
                sum = 0
                count = 0
            }
        }
        left += l
        right += r
        let n = SoundProfile.window
        var at = 0
        while at + n <= left.count {
            // A spread of a few hundred frames is enough to know the background.
            if index % stride == 0 {
                var re = windowed(left, from: at), im = windowed(right, from: at)
                fft.forward(&re, &im)
                let p = power(re, im)
                if p.contains(where: { $0 > 1e-9 }) { frames.append(p) } // digital silence says nothing about noise
                if frames.count == 800 {
                    frames = frames.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
                    stride *= 2
                }
            }
            index += 1
            at += SoundProfile.hop
        }
        left.removeFirst(at)
        right.removeFirst(at)
    }

    func finish() -> SoundProfile {
        if count > 0 { levels.append((sum / Float(count)).squareRoot()) }
        let bins = SoundProfile.window / 2 + 1
        let noise = (0..<bins).map { k -> Float in
            let all = frames.map { $0[k] }.sorted()
            return all.isEmpty ? 0 : all[all.count / 5]
        }
        return SoundProfile(noise: noise, gains: Self.gains(levels), step: step)
    }

    /// Brings quiet and loud speech toward the same level. Pauses follow their neighbours, so
    /// background noise isn't turned up between words.
    static func gains(_ levels: [Float], target: Float = 0.1) -> [Float] {
        guard !levels.isEmpty else { return [] }
        let sorted = levels.sorted()
        let quiet = sorted[sorted.count / 10], loud = sorted[min(sorted.count * 95 / 100, sorted.count - 1)]
        guard loud > 0.003 else { return levels.map { _ in 1 } }
        // With no real pauses to compare against, only the loud end tells what's speech.
        let floor = min(max(quiet * 2.5, loud * 0.06), loud * 0.5)
        var sum = [Double](repeating: 0, count: levels.count), weight = sum
        let reach = 24 // 1.2 s each way
        for (i, level) in levels.enumerated() where level > floor {
            let wanted = log(Double(min(max(target / level, 0.5), 4)))
            for j in max(0, i - reach)...min(levels.count - 1, i + reach) {
                let d = Double(i - j) / 8, w = exp(-d * d / 2)
                sum[j] += wanted * w
                weight[j] += w
            }
        }
        var last: Float?
        var result = levels.indices.map { i -> Float in
            if weight[i] > 1e-3 { last = Float(exp(sum[i] / weight[i])) }
            return last ?? 0
        }
        if let first = result.first(where: { $0 > 0 }) { result = result.map { $0 > 0 ? $0 : first } }
        return result.map { $0 > 0 ? $0 : 1 }
    }
}

/// Second pass: removes steady noise and applies the gains. Output lines up with the input exactly.
final class SoundCleaner {
    private let profile: SoundProfile
    private let fft = FFT(size: SoundProfile.window)
    private var left: [Float], right: [Float]
    private var outL: [Float], outR: [Float]
    private var held: [Float]
    private var skip: Int, written = 0, received = 0

    init(profile: SoundProfile) {
        self.profile = profile
        // Lead-in, so the first samples get full overlap.
        skip = SoundProfile.window - SoundProfile.hop
        left = [Float](repeating: 0, count: skip)
        right = left
        outL = [Float](repeating: 0, count: SoundProfile.window)
        outR = outL
        held = [Float](repeating: 0, count: SoundProfile.window / 2 + 1)
    }

    func process(_ l: [Float], _ r: [Float]) -> (left: [Float], right: [Float]) {
        received += l.count
        return run(l, r)
    }

    func finish() -> (left: [Float], right: [Float]) {
        let zeros = [Float](repeating: 0, count: SoundProfile.window * 2)
        let expected = received - written
        let tail = run(zeros, zeros)
        return (Array(tail.left.prefix(expected)), Array(tail.right.prefix(expected)))
    }

    private func run(_ l: [Float], _ r: [Float]) -> (left: [Float], right: [Float]) {
        left += l
        right += r
        let n = SoundProfile.window, hop = SoundProfile.hop
        var doneL: [Float] = [], doneR: [Float] = [], at = 0
        while at + n <= left.count {
            var re = windowed(left, from: at), im = windowed(right, from: at)
            fft.forward(&re, &im)
            let p = power(re, im)
            for k in 0...n / 2 {
                let g = max(0.12, 1 - 4 * profile.noise[k] / max(p[k], 1e-12))
                held[k] = max(g, held[k] * 0.7) // fades out instead of flickering
                re[k] *= held[k]
                im[k] *= held[k]
                if k > 0, k < n / 2 {
                    re[n - k] *= held[k]
                    im[n - k] *= held[k]
                }
            }
            fft.inverse(&re, &im)
            for i in 0..<n {
                outL[i] += re[i] * analysisWindow[i] / 2
                outR[i] += im[i] * analysisWindow[i] / 2
            }
            doneL += outL[0..<hop]
            doneR += outR[0..<hop]
            outL = Array(outL[hop...]) + [Float](repeating: 0, count: hop)
            outR = Array(outR[hop...]) + [Float](repeating: 0, count: hop)
            at += hop
        }
        left.removeFirst(at)
        right.removeFirst(at)
        let drop = min(skip, doneL.count)
        skip -= drop
        doneL.removeFirst(drop)
        doneR.removeFirst(drop)
        for i in doneL.indices {
            let g = gain(at: written + i)
            doneL[i] = Self.limit(doneL[i] * g)
            doneR[i] = Self.limit(doneR[i] * g)
        }
        written += doneL.count
        return (doneL, doneR)
    }

    private func gain(at sample: Int) -> Float {
        guard !profile.gains.isEmpty else { return 1 }
        let x = Float(sample) / Float(profile.step) - 0.5
        let i = min(max(Int(x.rounded(.down)), 0), profile.gains.count - 1), j = min(i + 1, profile.gains.count - 1)
        return profile.gains[i] + (profile.gains[j] - profile.gains[i]) * min(max(x - Float(i), 0), 1)
    }

    /// Rounds off peaks that would otherwise distort.
    private static func limit(_ v: Float) -> Float {
        let a = abs(v)
        guard a > 0.8 else { return v }
        let rounded: Float = 0.8 + 0.19 * Float(tanh(Double((a - 0.8) / 0.19)))
        return v < 0 ? -rounded : rounded
    }
}
