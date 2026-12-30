import Foundation

// MARK: Cutting by what was said

/// One word of a clip's speech, with source times.
struct TranscriptWord: Hashable, Identifiable, Sendable {
    var clip: UUID
    var index: Int
    var word: SpokenWord
    var id: String { "\(clip)-\(index)" }
}

extension SpeechTools {
    /// Splits words into sentences at punctuation, or at a clear pause.
    static func sentences(_ words: [SpokenWord], pause: Double = 0.9) -> [Range<Int>] {
        var result: [Range<Int>] = [], start = 0
        for i in words.indices {
            let ends = words[i].text.last.map { ".?!".contains($0) } ?? false
            let gap = i + 1 < words.count && words[i + 1].start - words[i].end > pause
            if ends || gap || i == words.count - 1 {
                result.append(start..<(i + 1))
                start = i + 1
            }
        }
        return result
    }

    /// Source ranges left once the removed words are gone. Cuts land in the gaps around them.
    static func kept(_ words: [SpokenWord], removing: Set<Int>, in range: ClosedRange<Double>) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = [], from = range.lowerBound, i = 0
        while i < words.count {
            guard removing.contains(i) else { i += 1; continue }
            var last = i
            while removing.contains(last + 1) { last += 1 }
            var a = words[i].start, b = words[last].end
            if i > 0 {
                a = min(max((words[i - 1].end + a) / 2, a - 0.1), a)
            } else {
                a = max(a - 0.3, range.lowerBound)
            }
            if last + 1 < words.count {
                b = max(b, words[last + 1].start - 0.08)
            }
            if a > from { result.append(from...min(a, range.upperBound)) }
            from = max(b, from)
            i = last + 1
        }
        if range.upperBound > from { result.append(from...range.upperBound) }
        return result.filter { $0.upperBound - $0.lowerBound > 0.05 }
    }

    /// Parts with a voice in them, for lowering music. `levels` are `step` seconds apart, from 0.
    static func talking(_ levels: [Double], step: Double) -> [ClosedRange<Double>] {
        guard !levels.isEmpty else { return [] }
        let sorted = levels.sorted()
        let loud = sorted[min(Int(Double(sorted.count) * 0.95), sorted.count - 1)]
        guard loud > 0.005 else { return [] }
        var ranges: [ClosedRange<Double>] = []
        for (i, level) in levels.enumerated() where level > loud * 0.15 {
            let a = max(Double(i) * step - 0.1, 0), b = Double(i + 1) * step + 0.2
            if let last = ranges.last, a - last.upperBound < 0.8 {
                ranges[ranges.count - 1] = last.lowerBound...max(b, last.upperBound)
            } else { ranges.append(a...b) }
        }
        return ranges
    }

    static func merged(_ ranges: [ClosedRange<Double>], gap: Double) -> [ClosedRange<Double>] {
        ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { result, r in
            if let last = result.last, r.lowerBound - last.upperBound < gap {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else { result.append(r) }
        }
    }
}

extension Project {
    /// Keeps only the given source ranges of the listed clips. Text and overlays move along with
    /// the footage under them; ones that sat entirely on removed footage go too. Music stays put.
    mutating func cut(keeping plan: [UUID: [ClosedRange<Double>]]) {
        let old = self
        var origin: [Int] = [] // old index of each new clip
        var made: [Clip] = []
        for (i, clip) in old.clips.enumerated() {
            guard let ranges = plan[clip.id] else {
                made.append(clip)
                origin.append(i)
                continue
            }
            var parts = ranges.compactMap { range -> Clip? in
                let a = max(range.lowerBound, clip.trimStart), b = min(range.upperBound, clip.trimEnd)
                guard b - a >= Clip.minimumDuration * clip.speed else { return nil }
                var part = clip.duplicated()
                part.trimStart = a
                part.trimEnd = b
                part.transition = .none
                return part
            }
            if !parts.isEmpty { parts[parts.count - 1].transition = clip.transition }
            made += parts
            origin += parts.map { _ in i }
        }
        clips = made
        let oldSpans = old.spans, newSpans = spans
        func moved(_ t: Double) -> Double {
            guard let i = old.clipIndex(at: t) else { return t }
            if t > oldSpans[i].end { return t - oldSpans[i].end + (newSpans.last?.end ?? 0) }
            let s = old.clips[i].sourceTime(atLocal: t - oldSpans[i].start)
            for (j, clip) in made.enumerated() {
                if origin[j] > i || (origin[j] == i && s < clip.trimStart) { return newSpans[j].start }
                if origin[j] == i, s <= clip.trimEnd { return newSpans[j].start + clip.localTime(atSource: s) }
            }
            return newSpans.last?.end ?? 0
        }
        texts = texts.compactMap { text in
            var t = text
            t.start = moved(text.start)
            t.end = moved(text.end)
            // Words were cut out of it, so their old timing no longer fits.
            if abs((t.end - t.start) - (text.end - text.start)) > 0.05 { t.wordTimes = nil }
            return t.end - t.start > 0.1 ? t : nil
        }
        overlays = overlays.compactMap { item in
            var o = item
            o.start = moved(item.start)
            o.length = min(item.length, moved(item.end) - o.start)
            return o.length > 0.1 ? o : nil
        }
    }
}

// MARK: Lowering music under speech

enum VolumeCurve {
    /// Points to draw straight volume lines between, combining fades with dips under speech.
    static func points(from: Double, to: Double, volume: Double, fadeIn: Double, fadeOut: Double,
                       dips: [ClosedRange<Double>], depth: Double = 0.2, ramp: Double = 0.35) -> [(time: Double, volume: Double)] {
        let near = SpeechTools.merged(dips.filter { $0.upperBound > from - ramp && $0.lowerBound < to + ramp }, gap: ramp * 2 + 0.1)
        func level(_ t: Double) -> Double {
            var v = volume
            if fadeIn > 0.01 { v *= min(max((t - from) / fadeIn, 0), 1) }
            if fadeOut > 0.01 { v *= min(max((to - t) / fadeOut, 0), 1) }
            for d in near where t > d.lowerBound - ramp && t < d.upperBound + ramp {
                let away = max(max(d.lowerBound - t, t - d.upperBound), 0) / ramp
                v *= depth + (1 - depth) * away
            }
            return v
        }
        var times = [from, to, from + fadeIn, to - fadeOut]
        for d in near { times += [d.lowerBound - ramp, d.lowerBound, d.upperBound, d.upperBound + ramp] }
        var result: [(time: Double, volume: Double)] = []
        for t in times.sorted() where t >= from && t <= to {
            if let last = result.last, t - last.time < 0.005 { continue }
            result.append((t, level(t)))
        }
        return result
    }
}

// MARK: Beats

enum BeatFinder {
    /// Beat times from loudness samples `step` seconds apart. Nil when there's no clear rhythm.
    static func beats(_ levels: [Double], step: Double) -> [Double]? {
        guard Double(levels.count) * step > 3, let peak = levels.max(), peak > 0.003 else { return nil }
        // Sudden rises in loudness, which is where drums hit.
        let logs = levels.map { log(1 + 50 * $0 / peak) }
        var rise = [0.0] + zip(logs.dropFirst(), logs).map { max($0 - $1, 0) }
        let raw = rise
        for i in raw.indices {
            let before: Double = raw[max(i - 1, 0)], after: Double = raw[min(i + 1, raw.count - 1)]
            rise[i] = (before + 2 * raw[i] + after) / 4
        }
        let mean = rise.reduce(0, +) / Double(rise.count)
        guard mean > 1e-6 else { return nil }
        let sharp = rise.map { max($0 - mean, 0) }

        var best = (score: 0.0, lag: 0)
        for lag in Int(0.3 / step)...Int(1.0 / step) where lag * 2 < sharp.count {
            var sum = 0.0
            for i in lag..<sharp.count {
                // Half credit for a near miss, since real tempos fall between samples.
                let before: Double = i > lag ? sharp[i - lag - 1] : 0
                let near: Double = max(before, sharp[i - lag + 1])
                sum += sharp[i] * (sharp[i - lag] + 0.5 * near)
            }
            // Prefer ordinary tempos over half or double time.
            let octaves = log2(Double(lag) * step / 0.5)
            let score = sum / Double(sharp.count - lag) * exp(-octaves * octaves / 1.5)
            if score > best.score { best = (score, lag) }
        }
        guard best.lag > 0 else { return nil }
        let lag = best.lag
        var phase = 0, strongest = -1.0
        for start in 0..<lag {
            var sum = 0.0
            for i in stride(from: start, to: sharp.count, by: lag) { sum += sharp[i] }
            if sum > strongest { (strongest, phase) = (sum, start) }
        }
        // Walk along, nudging onto nearby hits so the grid doesn't drift.
        var result: [Double] = [], at = phase, strength = 0.0
        let reach = max(lag / 10, 1)
        while at < sharp.count {
            let near = max(at - reach, 0)...min(at + reach, sharp.count - 1)
            if let hit = near.max(by: { sharp[$0] < sharp[$1] }), sharp[hit] > mean { at = hit }
            result.append(Double(at) * step)
            strength += rise[at]
            at += lag
        }
        return strength / Double(result.count) > mean * 3 ? result : nil
    }
}

extension Project {
    /// Trims clips so each cut lands on the closest beat. Returns how many cuts moved.
    mutating func snapCuts(to beats: [Double]) -> Int {
        var moved = 0
        for i in clips.indices.dropLast() {
            let span = spans[i], half = span.overlapOut / 2, cut = span.end - half
            let options = beats.sorted { abs($0 - cut) < abs($1 - cut) }.prefix(4)
            for beat in options {
                if abs(beat - cut) < 0.01 { break }
                let length = beat + half - span.start
                guard length > 0.3 else { continue }
                let end = clips[i].sourceTime(atLocal: length)
                guard end <= clips[i].sourceDuration, end > clips[i].trimStart + Clip.minimumDuration * clips[i].speed else { continue }
                clips[i].trimEnd = end
                moved += 1
                break
            }
        }
        return moved
    }
}

// MARK: Text in the picture

enum TextFinder {
    /// Short, no lowercase, with digits: most licence plates, and few other things.
    static func looksLikePlate(_ text: String) -> Bool {
        let letters = text.filter { $0.isLetter || $0.isNumber }
        return (4...8).contains(letters.count) && letters.contains(where: \.isNumber) && letters == letters.uppercased()
            && text.count - letters.count <= 2 && text.allSatisfy { $0.isLetter || $0.isNumber || " -·•.".contains($0) }
    }
}

// MARK: Fitting

enum PatternSearch {
    /// Tries each value a step up and down, keeps what helps, and halves the steps when stuck.
    static func minimize(_ start: [Double], steps: [Double], bounds: [ClosedRange<Double>], rounds: Int = 12,
                         _ error: ([Double]) -> Double) -> [Double] {
        var best = start, score = error(start), steps = steps
        for _ in 0..<rounds {
            var improved = false
            for i in best.indices {
                for direction in [1.0, -1.0] {
                    var next = best
                    next[i] = min(max(best[i] + direction * steps[i], bounds[i].lowerBound), bounds[i].upperBound)
                    let e = error(next)
                    if e < score - 1e-9 {
                        (best, score, improved) = (next, e, true)
                        break
                    }
                }
            }
            if !improved { steps = steps.map { $0 / 2 } }
        }
        return best
    }
}
