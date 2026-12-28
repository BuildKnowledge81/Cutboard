import AVFoundation
import SwiftUI

/// Small frames for the clip strip, made once per file.
@MainActor
final class ThumbnailStore: ObservableObject {
    struct Strip { var step: Double; var images: [Int: UIImage] }
    @Published private(set) var strips: [String: Strip] = [:]

    func load(_ clip: Clip, project: UUID) async {
        guard strips[clip.fileName] == nil else { return }
        let step = clip.isStill ? clip.sourceDuration : max(1, clip.sourceDuration / 40)
        strips[clip.fileName] = Strip(step: step, images: [:])
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: MediaStore.url(clip.fileName, in: project)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        let count = max(1, Int((clip.sourceDuration / step).rounded(.up)))
        var made: [Int: UIImage] = [:]
        for n in 0..<count {
            if let image = try? await generator.image(at: (Double(n) * step).cmTime).image { made[n] = UIImage(cgImage: image) }
            // Show them in batches; redrawing for every single one makes scrolling stutter.
            if n == 0 || n % 10 == 9 || n == count - 1 { strips[clip.fileName]?.images = made }
        }
    }

    func image(_ clip: Clip, at source: Double) -> UIImage? {
        guard let strip = strips[clip.fileName] else { return nil }
        let n = Int(source / strip.step)
        return strip.images[n] ?? strip.images[max(n - 1, 0)]
    }
}

struct TimelineStrip: View {
    @ObservedObject var model: EditorModel
    @StateObject private var thumbs = ThumbnailStore()
    @State private var scale: CGFloat = 60 // points per second
    @State private var lift: Lift?

    /// A clip being carried to a new place.
    private struct Lift {
        var clip: Clip
        var from: Int
        var target: Int
        var point: CGPoint
    }

    private let rulerHeight: CGFloat = 14
    private let spacing: CGFloat = 6
    private let clipHeight: CGFloat = 54
    private let barHeight: CGFloat = 26

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color(white: 0.08)
                TimelineScroller(model: model, scale: $scale, width: max(CGFloat(model.duration) * scale, 1),
                                 clipRow: (rulerHeight + spacing)...(rulerHeight + spacing + clipHeight), onLift: carry) {
                    VStack(alignment: .leading, spacing: spacing) {
                        ruler
                        clipLane
                        blurLane
                        if model.project.clips.contains(where: { !$0.zooms.isEmpty }) { zoomLane }
                        overlayLane
                        textLane
                        audioLane
                    }
                    .frame(width: max(CGFloat(model.duration) * scale, 1), alignment: .topLeading)
                    .preferredColorScheme(.dark)
                    .tint(.yellow)
                }
                Rectangle().fill(Color.white).frame(width: 2)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .allowsHitTesting(false)
                if let lift { carried(lift) }
            }
            .clipped()
        }
        .task(id: model.project.clips.map(\.fileName)) {
            for clip in model.project.clips { await thumbs.load(clip, project: model.project.id) }
        }
    }

    private func carried(_ lift: Lift) -> some View {
        Group {
            if let image = thumbs.image(lift.clip, at: lift.clip.trimStart) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(white: 0.3)
            }
        }
        .frame(width: 84, height: clipHeight)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.yellow, lineWidth: 2))
        .shadow(radius: 8)
        .scaleEffect(1.1)
        .position(lift.point)
        .allowsHitTesting(false)
    }

    private func carry(_ event: LiftEvent) {
        switch event {
        case .began(let time, let point):
            guard let i = model.project.clipIndex(at: time) else { return }
            lift = Lift(clip: model.project.clips[i], from: i, target: i, point: point)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .moved(let time, let point):
            guard var now = lift else { return }
            let target = model.project.dropIndex(moving: now.from, to: time)
            if target != now.target { UISelectionFeedbackGenerator().selectionChanged() }
            guard target != now.target || point != now.point else { return }
            now.target = target
            now.point = point
            lift = now
        case .ended(let cancelled):
            if let lift, !cancelled { model.moveClip(lift.clip.id, to: lift.target) }
            lift = nil
        }
    }

    // MARK: Lanes

    private var ruler: some View {
        let step = [0.5, 1, 2, 5, 10, 30, 60, 120, 300].first { CGFloat($0) * scale >= 56 } ?? 600
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(0..<(Int(model.duration / step) + 1), id: \.self) { n in
                Text(timecode(Double(n) * step))
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: CGFloat(Double(n) * step) * scale)
            }
        }
        .frame(height: rulerHeight)
    }

    private var clipLane: some View {
        let clips = model.project.clips, spans = model.project.spans
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(clips.enumerated()), id: \.element.id) { i, clip in
                ClipCell(model: model, thumbs: thumbs, clip: clip, scale: scale, height: clipHeight)
                    .frame(width: max(CGFloat(clip.duration) * scale - 1, 2), height: clipHeight)
                    .opacity(lift?.from == i ? 0.3 : 1)
                    .offset(x: CGFloat(spans[i].start) * scale)
            }
            if let lift, lift.target != lift.from {
                // Marks the gap the clip will drop into.
                let spot = lift.target < lift.from ? spans[lift.target].start : spans[lift.target].end
                Capsule().fill(Color.yellow).frame(width: 4, height: clipHeight + 6)
                    .offset(x: CGFloat(spot) * scale - 2, y: -3)
            }
        }
        .frame(height: clipHeight)
    }

    /// Blurs of every clip, one row per overlapping blur within a clip.
    private var blurLane: some View {
        let clips = model.project.clips, spans = model.project.spans
        let rows = clips.map(\.blurs.count).max() ?? 0
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(clips.enumerated()), id: \.element.id) { i, clip in
                ForEach(Array(clip.blurs.enumerated()), id: \.element.id) { row, blur in
                    blurBar(clip, spans[i], blur).offset(y: CGFloat(row) * (barHeight + 3))
                }
            }
        }
        .frame(height: CGFloat(rows) * (barHeight + 3))
    }

    private var zoomLane: some View {
        let clips = model.project.clips, spans = model.project.spans
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(clips.enumerated()), id: \.element.id) { i, clip in
                ForEach(clip.zooms) { zoomBar(clip, spans[i], $0) }
            }
        }
        .frame(height: barHeight)
    }

    @ViewBuilder
    private func zoomBar(_ clip: Clip, _ span: ClipSpan, _ zoom: ZoomMoment) -> some View {
        let from = max(zoom.start, clip.trimStart), to = min(zoom.end, clip.trimEnd)
        if to > from {
            let id = Selection.zoom(clip: clip.id, zoom: zoom.id)
            RangeBar(start: span.start + clip.localTime(atSource: from), end: span.start + clip.localTime(atSource: to),
                     limit: span.start...span.end, scale: scale, height: barHeight, color: .blue,
                     label: "Zoom", selected: model.selection == id) {
                model.selection = id
            } onChange: { start, end in
                model.updateZoom(undoable: false) {
                    let s = clip.sourceTime(atLocal: start - span.start), e = clip.sourceTime(atLocal: end - span.start)
                    if abs(s - from) > 1e-6 { $0.start = s }
                    if abs(e - to) > 1e-6 { $0.end = e }
                }
            } onBegin: { model.checkpoint() }
        }
    }

    @ViewBuilder
    private func blurBar(_ clip: Clip, _ span: ClipSpan, _ blur: BlurRegion) -> some View {
        let from = max(blur.start, clip.trimStart), to = min(blur.end, clip.trimEnd)
        if to > from {
            let id = Selection.blur(clip: clip.id, blur: blur.id)
            RangeBar(start: span.start + clip.localTime(atSource: from), end: span.start + clip.localTime(atSource: to),
                     limit: span.start...span.end, scale: scale, height: barHeight, color: .purple,
                     label: blur.isAnimated ? "Blur · moving" : "Blur", selected: model.selection == id) {
                model.selection = id
            } onChange: { start, end in
                model.updateBlur(undoable: false) {
                    // Leave an edge alone unless it moved, so a blur reaching past a trim keeps doing so.
                    let s = clip.sourceTime(atLocal: start - span.start), e = clip.sourceTime(atLocal: end - span.start)
                    if abs(s - from) > 1e-6 { $0.start = s }
                    if abs(e - to) > 1e-6 { $0.end = e }
                }
            } onBegin: { model.checkpoint() }
        }
    }

    private var overlayLane: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(model.project.overlays.enumerated()), id: \.element.id) { row, item in
                RangeBar(start: item.start, end: item.end, limit: 0...max(model.duration, item.end), scale: scale,
                         height: barHeight, color: .orange, label: item.isStill ? "Photo" : "Video",
                         selected: model.selection == .overlay(item.id)) {
                    model.selection = .overlay(item.id)
                } onChange: { start, end in
                    model.apply { p in
                        guard let i = p.overlays.firstIndex(where: { $0.id == item.id }) else { return }
                        p.overlays[i].retime(start: start, end: end)
                    }
                } onBegin: { model.checkpoint() }
                .offset(y: CGFloat(row) * (barHeight + 3))
            }
        }
        .frame(height: CGFloat(model.project.overlays.count) * (barHeight + 3))
    }

    /// Captions share the first row; other texts get a row each.
    private var textRows: [(row: Int, text: TextOverlay)] {
        var next = model.project.texts.contains { $0.isCaption } ? 1 : 0
        return model.project.texts.map { text in
            if text.isCaption { return (0, text) }
            defer { next += 1 }
            return (next, text)
        }
    }

    private var textLane: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(textRows, id: \.text.id) { row, text in
                RangeBar(start: text.start, end: text.end, limit: 0...max(model.duration, text.end), scale: scale,
                         height: barHeight, color: .teal, label: text.text, selected: model.selection == .text(text.id)) {
                    model.selection = .text(text.id)
                } onChange: { start, end in
                    model.apply { p in
                        guard let i = p.texts.firstIndex(where: { $0.id == text.id }) else { return }
                        p.texts[i].start = start
                        p.texts[i].end = end
                    }
                } onBegin: { model.checkpoint() }
                .offset(y: CGFloat(row) * (barHeight + 3))
            }
        }
        .frame(height: CGFloat((textRows.map(\.row).max() ?? -1) + 1) * (barHeight + 3))
    }

    private var audioLane: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(model.project.audio.enumerated()), id: \.element.id) { row, item in
                audioBar(item).offset(y: CGFloat(row) * (barHeight + 3))
            }
        }
        .frame(height: CGFloat(model.project.audio.count) * (barHeight + 3))
    }

    private func audioBar(_ item: AudioItem) -> some View {
        RangeBar(start: item.start, end: item.end, limit: 0...max(model.duration, item.end), scale: scale,
                 height: barHeight, color: .green, label: item.title, selected: model.selection == .audio(item.id)) {
            model.selection = .audio(item.id)
        } onChange: { start, end in
            model.apply { p in
                guard let i = p.audio.firstIndex(where: { $0.id == item.id }) else { return }
                let moved = abs((end - start) - item.length) < 1e-6
                if !moved, abs(start - item.start) > 1e-6 {
                    // Left handle: cut into the sound instead of sliding it.
                    let cut = max(start - item.start, -item.trimStart)
                    p.audio[i].start = item.start + cut
                    p.audio[i].trimStart = item.trimStart + cut
                    p.audio[i].length = item.length - cut
                } else {
                    p.audio[i].start = start
                    p.audio[i].length = min(end - start, item.sourceDuration - item.trimStart)
                }
            }
        } onBegin: { model.checkpoint() }
    }
}

/// One clip: frames, selection border and trim handles.
private struct ClipCell: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var thumbs: ThumbnailStore
    let clip: Clip
    let scale: CGFloat
    let height: CGFloat
    @State private var base: Clip?

    private var selected: Bool { model.selection == .clip(clip.id) }

    var body: some View {
        GeometryReader { geo in
            // Long clips get wider tiles instead of more of them.
            let tileWidth = max(height, geo.size.width / 120)
            let count = max(Int((geo.size.width / tileWidth).rounded(.up)), 1)
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { n in
                    tile(clip.sourceTime(atLocal: Double(CGFloat(n) * tileWidth / scale)), width: tileWidth)
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
        }
        .overlay(alignment: .bottomLeading) {
            if clip.speed != 1 || clip.curve != nil || clip.volume == 0 {
                HStack(spacing: 3) {
                    if clip.speed != 1 { Text("\(clip.speed.formatted())×") }
                    if clip.curve != nil { Image(systemName: "point.topleft.down.to.point.bottomright.curvepath") }
                    if clip.volume == 0 { Image(systemName: "speaker.slash.fill") }
                }
                .font(.system(size: 9, weight: .bold))
                .padding(3).background(Color.black.opacity(0.6))
            }
        }
        .overlay(alignment: .trailing) {
            if clip.transition != .none {
                Image(systemName: "rectangle.on.rectangle").font(.caption2).padding(3).background(Color.black.opacity(0.6))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { model.selection = selected ? .none : .clip(clip.id) }
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 6).stroke(Color.yellow, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) { if selected { handle(isStart: true) } }
        .overlay(alignment: .trailing) { if selected { handle(isStart: false) } }
    }

    private func tile(_ source: Double, width: CGFloat) -> some View {
        Group {
            if let image = thumbs.image(clip, at: source) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(white: 0.2)
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }

    private func handle(isStart: Bool) -> some View {
        TrimHandle(color: .yellow, height: height)
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { g in
                    RangeBar.isDragging = true // from touch-down, so the timeline doesn't scroll instead
                    if g.translation == .zero { base = nil }
                    guard g.translation != .zero || base != nil else { return }
                    if base == nil {
                        base = clip
                        model.pause()
                        model.checkpoint()
                    }
                    guard let base else { return }
                    let delta = Double(g.translation.width / scale) * base.speed
                    model.apply(render: false) { p in
                        guard let i = p.clipIndex(id: base.id) else { return }
                        if isStart { p.clips[i].trim(start: base.trimStart + delta) } else { p.clips[i].trim(end: base.trimEnd + delta) }
                    }
                }
                .onEnded { _ in
                    base = nil
                    RangeBar.isDragging = false
                    model.seek(to: model.time)
                    model.refresh()
                })
            .accessibilityLabel(isStart ? "Trim start" : "Trim end")
    }
}

private struct TrimHandle: View {
    let color: Color
    let height: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: 3).fill(color)
            .frame(width: 12, height: height)
            .overlay(Capsule().fill(Color.black.opacity(0.6)).frame(width: 2, height: height * 0.4))
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
    }
}

/// A labelled time range. Once selected, drag the ends to retime it, or hold the middle to move it.
struct RangeBar: View {
    /// Stops the timeline from scrubbing while a handle is being dragged.
    @MainActor static var isDragging = false

    let start: Double
    let end: Double
    let limit: ClosedRange<Double>
    let scale: CGFloat
    let height: CGFloat
    let color: Color
    let label: String
    let selected: Bool
    let onTap: () -> Void
    let onChange: (Double, Double) -> Void
    let onBegin: () -> Void

    private enum Part { case left, right }
    @State private var base: (start: Double, end: Double)?

    var body: some View {
        let width = max(CGFloat(end - start) * scale, 4)
        RoundedRectangle(cornerRadius: 5).fill(color.opacity(selected ? 0.9 : 0.55))
            .overlay(alignment: .leading) {
                Text(label).font(.caption2).lineLimit(1).padding(.leading, selected ? 22 : 6)
            }
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 5).stroke(Color.white, lineWidth: 1.5) }
            }
            .frame(width: width, height: height)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .background {
                // Holding is handled by the scroll view: a SwiftUI hold here would swallow plain slides.
                if selected { BarAnchor(start: start, end: end, limit: limit, onBegin: onBegin, onChange: onChange) }
            }
            .overlay(alignment: .leading) {
                if selected { TrimHandle(color: .white, height: height).highPriorityGesture(drag(.left)) }
            }
            .overlay(alignment: .trailing) {
                if selected { TrimHandle(color: .white, height: height).highPriorityGesture(drag(.right)) }
            }
            .offset(x: CGFloat(start) * scale)
    }

    private func change(_ part: Part, by distance: CGFloat) {
        guard let base else { return }
        let delta = Double(distance / scale), shortest = 0.1
        switch part {
        case .left:
            onChange(max(min(base.start + delta, base.end - shortest), limit.lowerBound), base.end)
        case .right:
            onChange(base.start, min(max(base.end + delta, base.start + shortest), limit.upperBound))
        }
    }

    private func drag(_ part: Part) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { g in
                Self.isDragging = true // from touch-down, so the timeline doesn't scroll instead
                if g.translation == .zero { base = nil }
                guard g.translation != .zero || base != nil else { return }
                if base == nil {
                    base = (start, end)
                    onBegin()
                }
                change(part, by: g.translation.width)
            }
            .onEnded { _ in
                base = nil
                Self.isDragging = false
            }
    }
}

/// Lets the scroll view find the selected bar and move it after a hold.
struct BarAnchor: UIViewRepresentable {
    let start: Double
    let end: Double
    let limit: ClosedRange<Double>
    let onBegin: () -> Void
    let onChange: (Double, Double) -> Void

    final class Anchor: UIView {
        var bar: BarAnchor?
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.bar = self
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) { view.bar = self }
}
