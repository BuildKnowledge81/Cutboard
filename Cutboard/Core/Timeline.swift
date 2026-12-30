import Foundation

struct ClipSpan: Hashable, Sendable {
    var start: Double
    var duration: Double
    /// Seconds shared with the previous / next clip because of a transition.
    var overlapIn: Double
    var overlapOut: Double
    var end: Double { start + duration }
}

extension Clip {
    static let minimumDuration = 0.1

    func sourceTime(atLocal t: Double) -> Double {
        let all = pieces
        guard let p = all.first(where: { t < $0.localEnd }) ?? all.last else { return trimStart }
        return p.sourceStart + (t - p.localStart) * (p.sourceEnd - p.sourceStart) / (p.localEnd - p.localStart)
    }
    func localTime(atSource s: Double) -> Double {
        let all = pieces
        guard let p = all.first(where: { s < $0.sourceEnd }) ?? all.last else { return 0 }
        return p.localStart + (s - p.sourceStart) * (p.localEnd - p.localStart) / (p.sourceEnd - p.sourceStart)
    }

    mutating func trim(start newStart: Double) {
        trimStart = min(max(newStart, 0), trimEnd - Clip.minimumDuration * speed)
    }
    mutating func trim(end newEnd: Double) {
        trimEnd = max(min(newEnd, sourceDuration), trimStart + Clip.minimumDuration * speed)
    }

    /// Copy with fresh identifiers.
    func duplicated() -> Clip {
        var c = self
        c.id = UUID()
        for i in c.blurs.indices { c.blurs[i].id = UUID() }
        for i in c.zooms.indices { c.zooms[i].id = UUID() }
        return c
    }
}

extension Project {
    var spans: [ClipSpan] {
        var result: [ClipSpan] = []
        var cursor = 0.0, overlapIn = 0.0
        for (i, clip) in clips.enumerated() {
            var overlapOut = 0.0
            if clip.transition != .none, i + 1 < clips.count {
                overlapOut = min(clip.transitionDuration, clip.duration / 2, clips[i + 1].duration / 2)
            }
            let start = cursor - overlapIn
            result.append(ClipSpan(start: start, duration: clip.duration, overlapIn: overlapIn, overlapOut: overlapOut))
            cursor = start + clip.duration
            overlapIn = overlapOut
        }
        return result
    }

    var duration: Double { spans.last?.end ?? 0 }

    func clipIndex(id: UUID) -> Int? { clips.firstIndex { $0.id == id } }

    /// During a transition the incoming clip wins.
    func clipIndex(at t: Double) -> Int? {
        guard !clips.isEmpty else { return nil }
        return spans.lastIndex { $0.start <= t + 1e-6 } ?? 0
    }

    /// Source time of clip `index` at timeline time `t`, clamped to its trimmed range.
    func sourceTime(clip index: Int, at t: Double) -> Double {
        let c = clips[index]
        return min(max(c.sourceTime(atLocal: t - spans[index].start), c.trimStart), c.trimEnd)
    }

    /// Splits clip `index` at timeline time `t`. Returns the right half's id, or nil when too close to an edge.
    @discardableResult
    mutating func split(clip index: Int, at t: Double) -> UUID? {
        let c = clips[index]
        let s = c.sourceTime(atLocal: t - spans[index].start)
        let margin = Clip.minimumDuration * c.speed
        guard s >= c.trimStart + margin, s <= c.trimEnd - margin else { return nil }
        var right = c.duplicated()
        right.trimStart = s
        clips[index].trimEnd = s
        clips[index].transition = .none
        clips.insert(right, at: index + 1)
        return right.id
    }

    mutating func moveClip(from: Int, to: Int) {
        guard clips.indices.contains(from), clips.indices.contains(to), from != to else { return }
        clips.insert(clips.remove(at: from), at: to)
    }

    /// Splits at `t` and inserts a still of that frame, keeping whatever was blurred there blurred.
    @discardableResult
    mutating func insertFreeze(clip index: Int, at t: Double, fileName: String, stillDuration: Double) -> UUID {
        let source = clips[index]
        let s = sourceTime(clip: index, at: t)
        var still = source.duplicated()
        still.fileName = fileName
        still.isStill = true
        still.sourceDuration = stillDuration
        still.trimStart = 0
        still.trimEnd = min(2, stillDuration)
        still.speed = 1
        still.curve = nil
        still.transition = .none
        still.cleanSound = nil
        still.voice = nil
        still.voiceSound = nil
        // The frozen frame keeps looking where the video was looking.
        still.focus = still.focus.flatMap {
            let point = $0.point(at: s)
            return FocusPath(times: [0], xs: [point.x], ys: [point.y])
        }
        still.steady = nil
        // Freezing mid-zoom stays zoomed in.
        still.zooms = still.zooms.filter { $0.isActive(at: s) }.map {
            ZoomMoment(start: -10, end: stillDuration + 10, rect: $0.rect)
        }
        still.blurs = still.blurs.filter { $0.isActive(at: s) }.map { blur in
            var b = blur
            b.keyframes = [BlurKeyframe(time: 0, rect: blur.rect(at: s))]
            b.start = 0
            b.end = stillDuration
            return b
        }
        let didSplit = split(clip: index, at: t) != nil
        let afterMiddle = s > (source.trimStart + source.trimEnd) / 2
        clips.insert(still, at: didSplit || afterMiddle ? index + 1 : index)
        return still.id
    }

    /// Changes whenever the underlying media layout changes. Purely visual edits leave it alone,
    /// so the preview can update without reloading the player.
    var structure: [String] {
        zip(clips, spans).map { c, s in
            "\(c.fileName)|\(c.soundFile)|\(c.trimStart)|\(c.trimEnd)|\(c.speed)|\(c.curve?.start ?? 0)|\(c.curve?.end ?? 0)|\(c.curve?.rates ?? [])|\(s.start)|\(s.overlapIn)|\(s.overlapOut)"
        } + audio.map { "\($0.fileName)|\($0.trimStart)|\($0.start)|\($0.length)" }
          + overlays.filter { !$0.isStill }.map { "\($0.fileName)|\($0.trimStart)|\($0.start)|\($0.length)|over" }
    }
}
