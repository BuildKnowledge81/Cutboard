import SwiftUI

/// Slider whose whole drag is a single undo step.
struct EditSlider: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    var format: (Double) -> String = { String(format: "%.0f%%", $0 * 100) }
    let model: EditorModel
    let onChange: (Double) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.caption).frame(width: 78, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { if $0 != value { onChange($0) } }), in: range) {
                Text(title)
            } onEditingChanged: { began in
                if began { model.checkpoint() }
            }
            Text(format(value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }
    }
}

struct PanelScaffold<Content: View>: View {
    let title: String
    var onDelete: (() -> Void)?
    let onDone: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let onDelete {
                    Button("Delete", systemImage: "trash", role: .destructive, action: onDelete).labelStyle(.iconOnly).tint(.red)
                }
                Text(title).font(.subheadline.bold())
                Spacer()
                Button("Done", action: onDone).font(.subheadline.bold())
            }
            .padding(.horizontal).padding(.vertical, 10)
            ScrollView { VStack(alignment: .leading, spacing: 10) { content }.padding(.horizontal).padding(.bottom, 12) }
        }
    }
}

/// Keeps the less common settings out of sight until asked for.
struct MoreOptions<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var open = false

    var body: some View {
        DisclosureGroup("More options", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 10) { content }.padding(.top, 10)
        }
        .font(.caption)
    }
}

/// Horizontal row of choices.
struct Chips<T: Hashable>: View {
    let options: [T]
    let selected: T
    let label: (T) -> String
    let onPick: (T) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options, id: \.self) { option in
                    let on = option == selected
                    Button(label(option)) { onPick(option) }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(on ? Color.yellow : Color(white: 0.2), in: Capsule())
                        .foregroundStyle(on ? Color.black : Color.white)
                        .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: Clip and canvas panels

struct PanelView: View {
    @ObservedObject var model: EditorModel
    let panel: Panel
    let onDone: () -> Void

    var body: some View {
        PanelScaffold(title: panel.rawValue.capitalized, onDone: onDone) {
            if panel == .canvas {
                canvas
            } else if let i = model.selectedClipIndex {
                clipContent(i, model.project.clips[i])
            }
        }
    }

    @ViewBuilder
    private func clipContent(_ i: Int, _ clip: Clip) -> some View {
        switch panel {
        case .filters:
            Chips(options: FilterPreset.allCases, selected: clip.preset, label: { $0.rawValue.capitalized }) { preset in
                model.edit { $0.clips[i].preset = preset }
            }
            applyToAll { $0.preset = clip.preset }
        case .adjust:
            adjust(i, clip)
        case .speed:
            Chips(options: [0.25, 0.5, 1, 1.5, 2, 4, 8], selected: clip.speed, label: { "\($0.formatted())×" }) { speed in
                model.edit { $0.clips[i].speed = speed }
            }
            Text("Curve").font(.caption)
            Chips(options: CurvePreset.allCases, selected: CurvePreset.allCases.first { $0.rates == (clip.curve?.rates ?? []) } ?? CurvePreset.none,
                  label: { $0.label }) { preset in
                model.edit {
                    $0.clips[i].curve = preset == .none ? nil
                        : SpeedCurve(start: clip.trimStart, end: clip.trimEnd, rates: preset.rates)
                }
            }
            Text("Now \(timecode(clip.duration)) long. Voices keep their pitch.").font(.caption).foregroundStyle(.secondary)
        case .volume:
            EditSlider(title: "Volume", value: clip.volume, range: 0...1, model: model) { v in
                model.apply { $0.clips[i].volume = v }
            }
            Button(clip.volume == 0 ? "Unmute" : "Mute") { model.edit { $0.clips[i].volume = clip.volume == 0 ? 1 : 0 } }
            applyToAll { $0.volume = clip.volume }
        case .frame:
            reframe(i, clip)
        case .cutout:
            CutoutControls(cutout: clip.cutout, model: model) { undoable, change in
                if undoable { model.checkpoint() }
                model.apply { change(&$0.clips[i].cutout) }
            }
            Text("Whatever is removed shows the canvas background. To put a person over another video, add them as an overlay instead.")
                .font(.caption).foregroundStyle(.secondary)
        case .transition:
            transitionContent(i, clip)
        case .canvas:
            EmptyView()
        }
    }

    private func applyToAll(_ change: @escaping (inout Clip) -> Void) -> some View {
        Button("Apply to all clips") {
            model.edit { p in for i in p.clips.indices { change(&p.clips[i]) } }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func adjust(_ i: Int, _ clip: Clip) -> some View {
        let a = clip.adjustments
        slider(i, "Exposure", a.exposure, -2...2, \.exposure)
        slider(i, "Contrast", a.contrast, 0.5...1.5, \.contrast)
        slider(i, "Saturation", a.saturation, 0...2, \.saturation)
        slider(i, "Warmth", a.warmth, -1...1, \.warmth)
        MoreOptions {
            slider(i, "Brightness", a.brightness, -0.5...0.5, \.brightness)
            slider(i, "Sharpness", a.sharpness, 0...1, \.sharpness)
            slider(i, "Vignette", a.vignette, 0...1, \.vignette)
        }
        HStack {
            Button("Reset") { model.edit { $0.clips[i].adjustments = Adjustments() } }.font(.caption)
            Spacer()
            applyToAll { $0.adjustments = a }
        }
    }

    private func slider(_ i: Int, _ title: String, _ value: Double, _ range: ClosedRange<Double>,
                        _ key: WritableKeyPath<Adjustments, Double>) -> some View {
        EditSlider(title: title, value: value, range: range, model: model) { v in
            model.apply { $0.clips[i].adjustments[keyPath: key] = v }
        }
    }

    @ViewBuilder
    private func reframe(_ i: Int, _ clip: Clip) -> some View {
        HStack(spacing: 20) {
            Button("Rotate", systemImage: "rotate.right") { model.edit { $0.clips[i].quarterTurns = (clip.quarterTurns + 1) % 4 } }
            Button("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                model.edit { $0.clips[i].flipped.toggle() }
            }
            Button("Reset") {
                model.edit {
                    $0.clips[i].zoom = 1
                    $0.clips[i].offsetX = 0
                    $0.clips[i].offsetY = 0
                    $0.clips[i].quarterTurns = 0
                    $0.clips[i].flipped = false
                }
            }
        }
        .font(.caption)
        EditSlider(title: "Zoom", value: clip.zoom, range: 0.2...6, model: model) { v in
            model.apply { $0.clips[i].zoom = v }
        }
        Text("You can also drag and pinch the picture.").font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func transitionContent(_ i: Int, _ clip: Clip) -> some View {
        if i + 1 < model.project.clips.count {
            Chips(options: TransitionKind.allCases, selected: clip.transition,
                  label: { $0 == .black ? "Fade to black" : $0.rawValue.capitalized }) { kind in
                model.edit { $0.clips[i].transition = kind }
            }
            if clip.transition != .none {
                EditSlider(title: "Length", value: clip.transitionDuration, range: 0.1...2,
                           format: { String(format: "%.1fs", $0) }, model: model) { v in
                    model.apply { $0.clips[i].transitionDuration = v }
                }
            }
        } else {
            Text("This is the last clip. Transitions play into the clip that follows.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var canvas: some View {
        Chips(options: CanvasAspect.allCases, selected: model.project.aspect, label: { $0.label }) { aspect in
            model.edit { $0.aspect = aspect }
        }
        Chips(options: [false, true], selected: model.project.fillsCanvas, label: { $0 ? "Fill (crop)" : "Fit" }) { fill in
            model.edit { $0.fillsCanvas = fill }
        }
        Chips(options: CanvasBackground.allCases, selected: model.project.background,
              label: { "\($0.rawValue.capitalized) bars" }) { background in
            model.edit { $0.background = background }
        }
    }
}

// MARK: Blur

struct BlurPanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        if let (i, j) = model.selectedBlur {
            let clip = model.project.clips[i], blur = clip.blurs[j]
            let s = model.project.sourceTime(clip: i, at: model.time)
            PanelScaffold(title: "Blur", onDelete: { model.deleteSelection() }, onDone: { model.selection = .none }) {
                if !blur.isActive(at: s) || model.project.clipIndex(at: model.time) != i {
                    Text("Move the playhead inside the purple bar to see and move the box.")
                        .font(.caption).foregroundStyle(.orange)
                }
                HStack(spacing: 8) {
                    Button("Follow", systemImage: "scope") { model.followSelectedBlur() }
                        .buttonStyle(.borderedProminent).foregroundStyle(.black)
                        .disabled(clip.isStill)
                    Chips(options: BlurStyle.allCases, selected: blur.style, label: { $0.rawValue.capitalized }) { style in
                        model.updateBlur { $0.style = style }
                    }
                }
                .font(.caption)
                if blur.style != .solid {
                    EditSlider(title: "Strength", value: blur.strength, range: 0...1, model: model) { v in
                        model.updateBlur(undoable: false) { $0.strength = v }
                    }
                }
                MoreOptions {
                    Chips(options: BlurShape.allCases, selected: blur.shape, label: { $0 == .ellipse ? "Oval" : "Box" }) { shape in
                        model.updateBlur { $0.shape = shape }
                    }
                    EditSlider(title: "Extra cover", value: blur.margin, range: 0...1, model: model) { v in
                        model.updateBlur(undoable: false) { $0.margin = v }
                    }
                    EditSlider(title: "Soft edge", value: blur.feather, range: 0...1, model: model) { v in
                        model.updateBlur(undoable: false) { $0.feather = v }
                    }
                    HStack(spacing: 16) {
                        Button("Start here") { model.updateBlur { if s < $0.end - 0.1 { $0.start = s } } }
                        Button("End here") { model.updateBlur { if s > $0.start + 0.1 { $0.end = s } } }
                        Button("Add keyframe") { model.updateBlur { $0.addKeyframe(at: s) } }
                        if blur.isAnimated {
                            Button("Clear motion") { model.updateBlur { $0.clearMotion(at: s) } }
                        }
                    }
                }
            }
        }
    }
}

// MARK: Text and sound

struct TextPanel: View {
    @ObservedObject var model: EditorModel
    @FocusState private var focused: Bool
    private let colors = ["FFFFFF", "000000", "FFD60A", "FF453A", "30D158", "0A84FF", "FF375F", "BF5AF2"]

    var body: some View {
        if let i = model.selectedTextIndex {
            let text = model.project.texts[i]
            PanelScaffold(title: "Text", onDelete: { model.deleteSelection() }, onDone: {
                focused = false
                model.selection = .none
            }) {
                TextField("Text", text: Binding(get: { text.text }, set: { v in
                    if v != text.text { model.apply { $0.texts[i].text = v } }
                }), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onChange(of: focused) { _, on in if on { model.checkpoint() } }
                HStack(spacing: 10) {
                    ForEach(colors, id: \.self) { hex in
                        Circle().fill(Color(uiColor: UIColor(hex: hex))).frame(width: 28, height: 28)
                            .overlay(Circle().stroke(text.colorHex == hex ? Color.yellow : Color.gray, lineWidth: text.colorHex == hex ? 3 : 1))
                            .onTapGesture { model.edit { $0.texts[i].colorHex = hex } }
                    }
                }
                EditSlider(title: "Size", value: text.size, range: 0.02...0.5, model: model) { v in
                    model.apply { $0.texts[i].size = v }
                }
                if text.isCaption {
                    HStack(spacing: 16) {
                        Button("Use this style for all captions") { model.styleAllCaptions(like: text) }
                        Button("Delete all captions", role: .destructive) { model.deleteAllCaptions() }
                    }
                }
                MoreOptions {
                    Chips(options: TextFont.allCases, selected: text.font, label: { $0.rawValue.capitalized }) { font in
                        model.edit { $0.texts[i].font = font }
                    }
                    Toggle("Background", isOn: Binding(get: { text.hasBackground }, set: { v in model.edit { $0.texts[i].hasBackground = v } }))
                    Toggle("Outline", isOn: Binding(get: { text.hasOutline }, set: { v in model.edit { $0.texts[i].hasOutline = v } }))
                    Chips(options: TextAnimation.allCases, selected: text.animation,
                          label: { $0 == .none ? "No animation" : $0.rawValue.capitalized }) { animation in
                        model.edit { $0.texts[i].animation = animation }
                    }
                }
            }
            .font(.caption)
        }
    }
}

struct AudioPanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        if let i = model.selectedAudioIndex {
            let item = model.project.audio[i]
            let seconds: (Double) -> String = { String(format: "%.1fs", $0) }
            PanelScaffold(title: item.title, onDelete: { model.deleteSelection() }, onDone: { model.selection = .none }) {
                EditSlider(title: "Volume", value: item.volume, range: 0...1, model: model) { v in
                    model.apply { $0.audio[i].volume = v }
                }
                EditSlider(title: "Fade in", value: item.fadeIn, range: 0...5, format: seconds, model: model) { v in
                    model.apply { $0.audio[i].fadeIn = v }
                }
                EditSlider(title: "Fade out", value: item.fadeOut, range: 0...5, format: seconds, model: model) { v in
                    model.apply { $0.audio[i].fadeOut = v }
                }
            }
        }
    }
}
