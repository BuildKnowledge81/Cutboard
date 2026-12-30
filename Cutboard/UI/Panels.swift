import SwiftUI
import UniformTypeIdentifiers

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
            Text(title).font(.subheadline).lineLimit(1).minimumScaleFactor(0.8).frame(width: 86, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { if $0 != value { onChange($0) } }), in: range) {
                Text(title)
            } onEditingChanged: { began in
                if began { model.checkpoint() }
            }
            Text(format(value)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }
    }
}

private struct ReportPanelHeightKey: EnvironmentKey {
    static let defaultValue: (CGFloat) -> Void = { _ in }
}

private struct RevealOptionsKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    /// Tells the editor how tall a panel would like to be, so the card can grow to fit it.
    var reportPanelHeight: (CGFloat) -> Void {
        get { self[ReportPanelHeightKey.self] }
        set { self[ReportPanelHeightKey.self] = newValue }
    }
    /// Scrolls the panel to the options that just opened.
    fileprivate var revealOptions: () -> Void {
        get { self[RevealOptionsKey.self] }
        set { self[RevealOptionsKey.self] = newValue }
    }
}

/// Title row plus settings that scroll whenever they don't all fit.
struct PanelScaffold<Content: View>: View {
    let title: String
    var onDelete: (() -> Void)?
    let onDone: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.reportPanelHeight) private var report
    @State private var revealed = 0
    private let titleHeight: CGFloat = 50

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title).font(.headline).lineLimit(1).padding(.horizontal, 70)
                HStack {
                    if let onDelete {
                        Button("Delete", systemImage: "trash", role: .destructive, action: onDelete).labelStyle(.iconOnly).tint(.red)
                    }
                    Spacer()
                    Button("Done", action: onDone).fontWeight(.semibold)
                }
            }
            .padding(.horizontal)
            .padding(.top, 4)
            .frame(height: titleHeight)
            ScrollViewReader { scroller in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 14) { content }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal).padding(.bottom, 20)
                        .background(GeometryReader { geo in
                            Color.clear
                                .onAppear { report(geo.size.height + titleHeight) }
                                .onChange(of: geo.size.height) { _, height in report(height + titleHeight) }
                        })
                }
                .scrollIndicators(.visible)
                .scrollIndicatorsFlash(trigger: revealed)
                .accessibilityIdentifier("panel")
                .environment(\.revealOptions, {
                    Task { @MainActor in
                        // Once the card has finished growing.
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        withAnimation { scroller.scrollTo("moreOptions", anchor: .top) }
                        revealed += 1
                    }
                })
            }
        }
    }
}

/// Keeps the less common settings out of sight until asked for.
struct MoreOptions<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var open = false
    @Environment(\.revealOptions) private var reveal

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                open.toggle()
                if open { reveal() }
            } label: {
                HStack {
                    Text(open ? "Fewer options" : "More options").font(.subheadline.weight(.medium))
                    Spacer()
                    Image(systemName: "chevron.down").font(.footnote).rotationEffect(.degrees(open ? 180 : 0))
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.yellow)
            if open { content }
        }
        .font(.footnote)
        .id("moreOptions")
    }
}

/// Horizontal row of choices.
struct Chips<T: Hashable>: View {
    let options: [T]
    let selected: T?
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
                        .background(on ? Color.yellow : Color(uiColor: .tertiarySystemFill), in: Capsule())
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
    @State private var pickingLook = false
    @StateObject private var previews = LookPreviews()

    var body: some View {
        PanelScaffold(title: panel.title, onDone: onDone) {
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
            TileRow {
                ForEach(FilterPreset.allCases, id: \.self) { preset in
                    PictureTile(title: preset == .none ? "Original" : preset.rawValue.capitalized, image: previews.filters[preset],
                                selected: clip.preset == preset) { model.edit { $0.clips[i].preset = preset } }
                }
            }
            .task(id: clip.id) { await loadPreviews(i, clip) }
            if clip.preset != .none || clip.lutFile != nil {
                EditSlider(title: "Strength", value: clip.presetStrength ?? 1, range: 0...1, model: model) { v in
                    model.apply { $0.clips[i].presetStrength = v }
                }
            }
            ButtonFlow {
                Button("Import a look (.cube)") { pickingLook = true }
                if clip.lutFile != nil { Button("Remove imported look") { model.edit { $0.clips[i].lutFile = nil } } }
                applyToAll {
                    $0.preset = clip.preset
                    $0.presetStrength = clip.presetStrength
                    $0.lutFile = clip.lutFile
                }
            }
            .font(.footnote)
            .fileImporter(isPresented: $pickingLook, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data]) { result in
                switch result {
                case .success(let url): model.importLook(url)
                case .failure(let error): model.notice = error.localizedDescription
                }
            }
        case .effects:
            TileRow {
                IconTile(title: "None", icon: "nosign", selected: clip.effect == nil) { model.edit { $0.clips[i].effect = nil } }
                ForEach(EffectKind.allCases, id: \.self) { kind in
                    PictureTile(title: kind.label, image: previews.effects[kind], selected: clip.effect?.kind == kind) {
                        model.edit { $0.clips[i].effect = ClipEffect(kind: kind, strength: clip.effect?.strength ?? 0.6) }
                    }
                }
            }
            .task(id: clip.id) { await loadPreviews(i, clip) }
            if let effect = clip.effect {
                EditSlider(title: "Strength", value: effect.strength, range: 0...1, model: model) { v in
                    model.apply { $0.clips[i].effect?.strength = v }
                }
            }
            Text("Want it on just one moment? Split the clip there first.").font(.footnote).foregroundStyle(.secondary)
            applyToAll { $0.effect = clip.effect }
        case .voice:
            TileRow {
                IconTile(title: "Normal", icon: "person.fill", selected: clip.voice == nil) { model.setClipVoice(nil) }
                ForEach(VoiceKind.allCases, id: \.self) { voice in
                    IconTile(title: voice.rawValue.capitalized, icon: voice.icon, selected: clip.voice == voice) { model.setClipVoice(voice) }
                }
            }
            Text("Changes all the sound in this clip. It stays in time with the picture.").font(.footnote).foregroundStyle(.secondary)
        case .adjust:
            adjust(i, clip)
        case .speed:
            Chips(options: [0.25, 0.5, 1, 1.5, 2, 4, 8], selected: clip.speed, label: { "\($0.formatted())×" }) { speed in
                model.edit { $0.clips[i].speed = speed }
            }
            Text("Curve").font(.footnote)
            Chips(options: CurvePreset.allCases, selected: CurvePreset.allCases.first { $0.rates == (clip.curve?.rates ?? []) } ?? CurvePreset.none,
                  label: { $0.label }) { preset in
                model.edit {
                    $0.clips[i].curve = preset == .none ? nil
                        : SpeedCurve(start: clip.trimStart, end: clip.trimEnd, rates: preset.rates)
                }
            }
            Text("Now \(timecode(clip.duration)) long. Voices keep their pitch.").font(.footnote).foregroundStyle(.secondary)
        case .volume:
            EditSlider(title: "Volume", value: clip.volume, range: 0...1, model: model) { v in
                model.apply { $0.clips[i].volume = v }
            }
            Button(clip.volume == 0 ? "Unmute" : "Mute") { model.edit { $0.clips[i].volume = clip.volume == 0 ? 1 : 0 } }
            applyToAll { $0.volume = clip.volume }
        case .cutout:
            CutoutControls(cutout: clip.cutout, model: model) { undoable, change in
                if undoable { model.checkpoint() }
                model.apply { change(&$0.clips[i].cutout) }
            }
            Text("Whatever is removed shows the canvas background. To put a person over another video, add them as an overlay instead.")
                .font(.footnote).foregroundStyle(.secondary)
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
        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
        .font(.footnote.weight(.medium))
    }

    private func loadPreviews(_ i: Int, _ clip: Clip) async {
        await previews.load(clip, at: model.project.sourceTime(clip: i, at: model.time), project: model.project.id)
    }

    @ViewBuilder
    private func adjust(_ i: Int, _ clip: Clip) -> some View {
        let a = clip.adjustments
        slider(i, "Exposure", a.exposure, -2...2, \.exposure)
        slider(i, "Contrast", a.contrast, 0.5...1.5, \.contrast)
        slider(i, "Saturation", a.saturation, 0...2, \.saturation)
        slider(i, "Warmth", a.warmth, -1...1, \.warmth)
        MoreOptions {
            tone(i, "Highlights", clip.tone.highlights, -1...1, \.highlights)
            tone(i, "Shadows", clip.tone.shadows, -1...1, \.shadows)
            tone(i, "Tint", clip.tone.tint, -1...1, \.tint)
            tone(i, "Fade", clip.tone.fade, 0...1, \.fade)
            tone(i, "Grain", clip.tone.grain, 0...1, \.grain)
            slider(i, "Brightness", a.brightness, -0.5...0.5, \.brightness)
            slider(i, "Sharpness", a.sharpness, 0...1, \.sharpness)
            slider(i, "Vignette", a.vignette, 0...1, \.vignette)
        }
        ButtonFlow {
            Button("Reset") {
                model.edit {
                    $0.clips[i].adjustments = Adjustments()
                    $0.clips[i].tone = Tone()
                }
            }
            applyToAll {
                $0.adjustments = a
                $0.tone = clip.tone
            }
        }
    }

    private func slider(_ i: Int, _ title: String, _ value: Double, _ range: ClosedRange<Double>,
                        _ key: WritableKeyPath<Adjustments, Double>) -> some View {
        EditSlider(title: title, value: value, range: range, model: model) { v in
            model.apply { $0.clips[i].adjustments[keyPath: key] = v }
        }
    }

    private func tone(_ i: Int, _ title: String, _ value: Double, _ range: ClosedRange<Double>, _ key: WritableKeyPath<Tone, Double>) -> some View {
        EditSlider(title: title, value: value, range: range, model: model) { v in
            model.apply { $0.clips[i].tone[keyPath: key] = v }
        }
    }

    @ViewBuilder
    private func transitionContent(_ i: Int, _ clip: Clip) -> some View {
        if i + 1 < model.project.clips.count {
            TileRow {
                ForEach(TransitionKind.allCases, id: \.self) { kind in
                    IconTile(title: kind.label, icon: kind.icon, selected: clip.transition == kind) { model.edit { $0.clips[i].transition = kind } }
                }
            }
            if clip.transition != .none {
                EditSlider(title: "Length", value: clip.transitionDuration, range: 0.1...2,
                           format: { String(format: "%.1fs", $0) }, model: model) { v in
                    model.apply { $0.clips[i].transitionDuration = v }
                }
            }
        } else {
            Text("This is the last clip. Transitions play into the clip that follows.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var canvas: some View {
        TileRow {
            ForEach(CanvasAspect.allCases, id: \.self) { aspect in
                Tile(title: aspect.label, selected: model.project.aspect == aspect, action: { model.edit { $0.aspect = aspect } }) {
                    let ratio = aspect.ratio ?? 1
                    if aspect == .original {
                        Image(systemName: "photo").font(.system(size: 22)).foregroundStyle(Color.white)
                    } else {
                        RoundedRectangle(cornerRadius: 3).stroke(Color.white, lineWidth: 2)
                            .frame(width: 34 * min(ratio, 1), height: 34 * min(1 / ratio, 1))
                    }
                }
            }
        }
        Segments(title: "Picture", options: [false, true], selected: model.project.fillsCanvas, label: { $0 ? "Fill (crop)" : "Fit" }) { fill in
            model.edit { $0.fillsCanvas = fill }
        }
        Text("Background").font(.subheadline)
        TileRow {
            ForEach(CanvasBackground.allCases, id: \.self) { background in
                Tile(title: background.label, selected: model.project.background == background, action: { model.edit { $0.background = background } }) {
                    if let colors = background.gradient {
                        LinearGradient(colors: [Color(uiColor: UIColor(hex: colors.0)), Color(uiColor: UIColor(hex: colors.1))],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    } else if background == .blurred {
                        Image(systemName: "drop.halffull").font(.system(size: 22)).foregroundStyle(Color.white)
                    } else {
                        background == .white ? Color.white : Color.black
                    }
                }
            }
        }
        Toggle("Frame it: round corners and a shadow", isOn: Binding(get: { model.project.frame != nil }, set: { on in
            model.edit {
                $0.frame = on ? ScreenFrame() : nil
                // Plain black would hide the whole point.
                if on, $0.background == .black { $0.background = .ocean }
            }
        }))
        .font(.footnote)
        if let frame = model.project.frame {
            EditSlider(title: "Space", value: frame.padding, range: 0...0.25, model: model) { v in model.apply { $0.frame?.padding = v } }
            EditSlider(title: "Corners", value: frame.corner, range: 0...0.3, model: model) { v in model.apply { $0.frame?.corner = v } }
        }
        ButtonFlow {
            Button(model.followsAction ? "Stop following the action" : "Keep the action in view", systemImage: "viewfinder") { model.toggleFollowAction() }
        }
    }
}

// MARK: Blur

struct BlurPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var playhead: Playhead

    init(model: EditorModel) {
        self.model = model
        playhead = model.playhead
    }

    var body: some View {
        if let (i, j) = model.selectedBlur {
            let clip = model.project.clips[i], blur = clip.blurs[j]
            let s = model.project.sourceTime(clip: i, at: model.time)
            PanelScaffold(title: "Blur", onDelete: { model.deleteSelection() }, onDone: { model.selection = .none }) {
                if !blur.isActive(at: s) || model.project.clipIndex(at: model.time) != i {
                    Text("Move the playhead inside the purple bar to see and move the box.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Segments(title: "Style", options: BlurStyle.allCases, selected: blur.style, label: { $0.rawValue.capitalized }) { style in
                    model.updateBlur { $0.style = style }
                }
                Button { model.followSelectedBlur() } label: {
                    Label("Follow what's in the box", systemImage: "scope").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
                .disabled(clip.isStill)
                if blur.style != .solid {
                    EditSlider(title: "Strength", value: blur.strength, range: 0...1, model: model) { v in
                        model.updateBlur(undoable: false) { $0.strength = v }
                    }
                }
                MoreOptions {
                    Segments(title: "Shape", options: BlurShape.allCases, selected: blur.shape, label: { $0 == .ellipse ? "Oval" : "Box" }) { shape in
                        model.updateBlur { $0.shape = shape }
                    }
                    EditSlider(title: "Extra cover", value: blur.margin, range: 0...1, model: model) { v in
                        model.updateBlur(undoable: false) { $0.margin = v }
                    }
                    EditSlider(title: "Soft edge", value: blur.feather, range: 0...1, model: model) { v in
                        model.updateBlur(undoable: false) { $0.feather = v }
                    }
                    ButtonFlow {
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
                Chips(options: TextPreset.allCases, selected: nil, label: { $0.label }) { preset in
                    model.edit { $0.texts[i].apply(preset) }
                    model.seek(to: model.project.texts[i].settledTime)
                }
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
                    ButtonFlow {
                        Button("Use this style for all captions") { model.styleAllCaptions(like: text) }
                        Button("Delete all captions", role: .destructive) { model.deleteAllCaptions() }
                    }
                }
                MoreOptions {
                    ButtonFlow {
                        Button("Read it aloud", systemImage: "speaker.wave.2") { model.readAloud() }
                        Button("Save this style") { model.saveTextStyle(text) }
                        if let style = model.savedTextStyle {
                            Button("Use saved style") { model.edit { $0.texts[i].copyStyle(from: style) } }
                        }
                    }
                    Chips(options: TextFont.allCases, selected: text.font, label: { $0.rawValue.capitalized }) { font in
                        model.edit { $0.texts[i].font = font }
                    }
                    Toggle("Background", isOn: Binding(get: { text.hasBackground }, set: { v in model.edit { $0.texts[i].hasBackground = v } }))
                    Toggle("Glow", isOn: Binding(get: { text.glow == true }, set: { v in model.edit { $0.texts[i].glow = v ? true : nil } }))
                    Segments(title: "Words", options: [nil] + WordStyle.allCases.map { Optional($0) }, selected: text.wordStyle, label: { $0?.label ?? "Whole text" }) { style in
                        model.edit { $0.texts[i].wordStyle = style }
                    }
                    Toggle("Outline", isOn: Binding(get: { text.hasOutline }, set: { v in model.edit { $0.texts[i].hasOutline = v } }))
                    Chips(options: TextAnimation.allCases, selected: text.animation,
                          label: { $0 == .none ? "No animation" : $0.rawValue.capitalized }) { animation in
                        model.edit { $0.texts[i].animation = animation }
                    }
                }
            }
            .font(.footnote)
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
                Toggle("Lower while someone talks", isOn: Binding(get: { item.ducks == true }, set: { on in
                    model.edit { $0.audio[i].ducks = on ? true : nil }
                }))
                .font(.footnote)
                ButtonFlow {
                    Button("Snap cuts to beat") { model.snapToBeat() }
                    Button(item.originalFile == nil ? "Clean up sound" : "Use original sound") { model.toggleCleanAudio() }
                }
                .font(.footnote)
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
