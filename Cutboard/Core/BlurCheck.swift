import Foundation

/// A word read in one frame, in source-normalized coordinates.
struct SeenWord: Hashable, Sendable {
    var text: String
    var rect: NRect
}

/// What the detectors found in one frame of the untouched source video.
struct SeenFrame: Sendable {
    var time: Double
    /// When the next frame takes over. Screen recordings can hold one frame for a long time.
    var until: Double
    var faces: [NRect] = []
    /// Nil when this frame wasn't searched for words.
    var words: [SeenWord]?
}

/// A moment where something shows that probably shouldn't.
struct BlurGap: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case face            // hidden at another moment
        case word(String)    // hidden at another moment
        case otherFace       // never hidden
    }
    var id = UUID()
    var clip: UUID
    var kind: Kind
    /// Source time.
    var start: Double
    var end: Double
    var path: [BlurKeyframe]
    var isSlip: Bool { kind != .otherFace }
}

/// Compares what's in the picture with what the blurs cover.
enum BlurChecker {
    struct Result: Sendable {
        var gaps: [BlurGap]
        /// Blurs over something other than a face or readable words, which can't be judged.
        var unjudged: Int
    }

    private struct Sighting {
        var frame: Int
        var rect: NRect
        /// False when worked out from the sightings around it.
        var exact = true
    }
    private struct Track {
        var text: String?
        var sightings: [Sighting]
    }

    static func check(_ clip: Clip, _ frames: [SeenFrame]) -> Result {
        let faces = tracks(frames) { $0.faces.map { SeenWord(text: "", rect: $0) } }
        let words = tracks(frames) { ($0.words ?? []).filter { worthHiding($0.text) } }
        var hiddenWords: [String] = [], facesHidden = false, judged: Set<UUID> = []

        func shown(_ s: Sighting, oval: Bool) -> Double {
            let f = frames[s.frame], last = max(f.time, f.until - 0.003)
            // The blur can move on while one frame is held, so look at the whole time it's up.
            return [f.time, (f.time + last) / 2, last].map { visible(s.rect, in: clip, at: $0, oval: oval) }.max() ?? 0
        }
        func note(_ s: Sighting) {
            let t = frames[s.frame].time
            for b in clip.blurs where b.isActive(at: t) && covers(b, x: s.rect.midX, y: s.rect.midY, at: t) { judged.insert(b.id) }
        }

        let faceShown = faces.map { track in track.sightings.map { shown($0, oval: true) } }
        let wordShown = words.map { track in track.sightings.map { shown($0, oval: false) } }
        var faceWasHidden = [Bool](repeating: false, count: faces.count)
        for (n, track) in faces.enumerated() {
            for (s, v) in zip(track.sightings, faceShown[n]) where s.exact && v <= 0.1 {
                faceWasHidden[n] = true
                facesHidden = true
                note(s)
            }
        }
        for (n, track) in words.enumerated() {
            guard let text = track.text else { continue }
            var hidden = false
            for (s, v) in zip(track.sightings, wordShown[n]) where s.exact && v <= 0.1 {
                hidden = true
                note(s)
            }
            if hidden { hiddenWords.append(text) }
        }

        var gaps: [BlurGap] = []
        for (n, track) in faces.enumerated() {
            guard faceWasHidden[n] || facesHidden && track.sightings.filter(\.exact).count > 1 else { continue }
            gaps += runs(track, faceShown[n], limit: 0.25, frames, clip.id, faceWasHidden[n] ? .face : .otherFace)
        }
        for (n, track) in words.enumerated() {
            guard let text = track.text, hiddenWords.contains(where: { similar($0, text) }) else { continue }
            gaps += runs(track, wordShown[n], limit: 0.15, frames, clip.id, .word(text))
        }
        gaps.sort { ($0.isSlip ? 0 : 1, $0.start) < ($1.isSlip ? 0 : 1, $1.start) }
        let inUse = clip.blurs.filter { $0.end > clip.trimStart && $0.start < clip.trimEnd }
        return Result(gaps: gaps, unjudged: inUse.filter { !judged.contains($0.id) }.count)
    }

    /// A blur that hides the gap, in the style of the blur closest to it.
    static func cover(_ gap: BlurGap, in clip: Clip) -> BlurRegion {
        var face = true
        if case .word = gap.kind { face = false }
        func distance(_ b: BlurRegion) -> Double { max(b.start - gap.end, gap.start - b.end, 0) }
        let like = clip.blurs.min { distance($0) < distance($1) }
        // Words are looked for less often than faces, so reach a little further.
        let lead = face ? 0.1 : 0.25
        let path = gap.path.map { k -> BlurKeyframe in
            let r = k.rect
            let grown = face ? NRect(x: r.x - r.w * 0.15, y: r.y - r.h * 0.3, w: r.w * 1.3, h: r.h * 1.45)
                : NRect(x: r.x - r.w * 0.1, y: r.y - r.h * 0.25, w: r.w * 1.2, h: r.h * 1.5)
            return BlurKeyframe(time: k.time, rect: grown)
        }
        return BlurRegion(style: like?.style ?? .blur, shape: face ? .ellipse : .rectangle, strength: like?.strength ?? 0.8, margin: 0.2,
                          start: max(gap.start - lead, clip.trimStart), end: min(gap.end + lead, clip.trimEnd), keyframes: path)
    }

    // MARK: Parts

    /// Links the same thing from frame to frame, and fills in frames where it wasn't noticed.
    private static func tracks(_ frames: [SeenFrame], _ things: (SeenFrame) -> [SeenWord]) -> [Track] {
        var done: [Track] = [], live: [Track] = []
        for (n, frame) in frames.enumerated() {
            let seen = things(frame)
            var i = 0
            while i < live.count {
                let last = live[i].sightings[live[i].sightings.count - 1]
                if frame.time - frames[last.frame].until > 0.5 { done.append(live.remove(at: i)) } else { i += 1 }
            }
            guard !seen.isEmpty else { continue }
            // Closest pairs first, so two people passing each other don't swap.
            var pairs: [(track: Int, thing: Int, distance: Double)] = []
            for (a, track) in live.enumerated() {
                let old = track.sightings[track.sightings.count - 1].rect
                for (b, thing) in seen.enumerated() {
                    if let text = track.text, !similar(text, thing.text) { continue }
                    let dx = (thing.rect.midX - old.midX) / max(old.w, thing.rect.w, 0.001)
                    let dy = (thing.rect.midY - old.midY) / max(old.h, thing.rect.h, 0.001)
                    let away = (dx * dx + dy * dy).squareRoot()
                    // Words can scroll far between looks; their spelling already says they're the same.
                    if away < (track.text == nil ? 1.0 : 8.0) { pairs.append((a, b, away)) }
                }
            }
            pairs.sort { $0.distance < $1.distance }
            var usedTracks: Set<Int> = [], usedThings: Set<Int> = []
            for pair in pairs where !usedTracks.contains(pair.track) && !usedThings.contains(pair.thing) {
                usedTracks.insert(pair.track)
                usedThings.insert(pair.thing)
                let last = live[pair.track].sightings[live[pair.track].sightings.count - 1]
                let new = seen[pair.thing].rect, from = frames[last.frame].time
                for m in (last.frame + 1)..<max(n, last.frame + 1) {
                    let p = (frames[m].time - from) / max(frame.time - from, 1e-9)
                    live[pair.track].sightings.append(Sighting(frame: m, rect: .lerp(last.rect, new, p), exact: false))
                }
                live[pair.track].sightings.append(Sighting(frame: n, rect: new))
            }
            for (b, thing) in seen.enumerated() where !usedThings.contains(b) {
                live.append(Track(text: thing.text.isEmpty ? nil : thing.text, sightings: [Sighting(frame: n, rect: thing.rect)]))
            }
        }
        return done + live
    }

    private static func runs(_ track: Track, _ shown: [Double], limit: Double, _ frames: [SeenFrame],
                             _ clip: UUID, _ kind: BlurGap.Kind) -> [BlurGap] {
        var gaps: [BlurGap] = []
        for (s, v) in zip(track.sightings, shown) where v > (s.exact ? limit : 0.5) {
            let f = frames[s.frame]
            var path = [BlurKeyframe(time: f.time, rect: s.rect)]
            if f.until - f.time > 0.05 { path.append(BlurKeyframe(time: f.until - 0.002, rect: s.rect)) }
            if let last = gaps.last, f.time - last.end < 0.3 {
                gaps[gaps.count - 1].end = f.until
                gaps[gaps.count - 1].path += path
            } else {
                gaps.append(BlurGap(clip: clip, kind: kind, start: f.time, end: f.until, path: path))
            }
        }
        return gaps
    }

    /// The part of a box that can be seen, 0...1. The soft edge doesn't count as cover.
    static func visible(_ rect: NRect, in clip: Clip, at t: Double, oval: Bool) -> Double {
        let active = clip.blurs.filter { $0.isActive(at: t) }, crop = clip.crop
        var total = 0, seen = 0
        for a in 0..<9 {
            for b in 0..<9 {
                let u = (Double(a) + 0.5) / 4.5 - 1, v = (Double(b) + 0.5) / 4.5 - 1
                if oval, u * u + v * v > 0.85 { continue }
                total += 1
                let x = rect.midX + u * rect.w / 2, y = rect.midY + v * rect.h / 2
                let inside = x >= max(crop.x, 0) && x <= min(crop.x + crop.w, 1) && y >= max(crop.y, 0) && y <= min(crop.y + crop.h, 1)
                if inside, !active.contains(where: { covers($0, x: x, y: y, at: t) }) { seen += 1 }
            }
        }
        return Double(seen) / Double(max(total, 1))
    }

    /// Same shape the renderer hides completely.
    private static func covers(_ blur: BlurRegion, x: Double, y: Double, at t: Double) -> Bool {
        let r = blur.rect(at: t), grow = 1 + blur.margin
        let u = (x - r.midX) / max(r.w * grow / 2, 1e-9), v = (y - r.midY) / max(r.h * grow / 2, 1e-9)
        return blur.shape == .ellipse ? u * u + v * v <= 1 : abs(u) <= 1 && abs(v) <= 1
    }

    private static func letters(_ text: String) -> [Character] { text.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 } }

    /// Short everyday words turn up everywhere and would only cause false alarms.
    static func worthHiding(_ text: String) -> Bool {
        let l = letters(text)
        return l.count >= 4 || l.count >= 3 && l.contains(where: \.isNumber)
    }

    /// Whether two readings are the same word, allowing for a misread letter in longer ones.
    static func similar(_ a: String, _ b: String) -> Bool {
        let x = letters(a), y = letters(b)
        if x == y { return true }
        let allowed = min(x.count, y.count) / 5
        guard allowed > 0, abs(x.count - y.count) <= allowed else { return false }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var corner = row[0]
            row[0] = i
            for j in 1...y.count {
                let change = corner + (x[i - 1] == y[j - 1] ? 0 : 1)
                corner = row[j]
                row[j] = min(change, row[j] + 1, row[j - 1] + 1)
            }
        }
        return row[y.count] <= allowed
    }
}
