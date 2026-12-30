import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum Panel: String, Identifiable {
    case filters, effects, adjust, speed, volume, voice, transition, canvas, cutout
    var id: String { rawValue }
    var title: String {
        switch self {
        case .canvas: return "Shape and background"
        case .cutout: return "Remove background"
        default: return rawValue.capitalized
        }
    }
}

/// What the photo picker was opened for.
enum PickPurpose { case clips, overlays, sound }

struct EditorView: View {
    @StateObject private var model: EditorModel
    @State private var panel: Panel?
    @State private var picked: [PhotosPickerItem] = []
    @State private var showPicker = false
    @State private var purpose = PickPurpose.clips
    @State private var showCaptions = false
    @State private var showTranscript = false
    @State private var showAudioPicker = false
    @State private var showBoard = false
    @State private var showExport = false
    /// How tall the open panel would like to be.
    @State private var panelHeight: CGFloat = 0
    @State private var cropping: CropRequest?
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dismiss) private var dismiss

    private struct CropRequest: Identifiable {
        let id = UUID()
        let clip: Clip
        let time: Double
    }

    /// An iPhone on its side.
    private var landscape: Bool { heightClass == .compact }

    init(project: Project) {
        _model = StateObject(wrappedValue: EditorModel(project: project))
    }

    var body: some View {
        Group {
            if landscape { wide } else { tall }
        }
        .background(Color.black)
        .toolbar(landscape ? .hidden : .visible, for: .navigationBar)
        .navigationTitle(model.project.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { editorToolbar }
        .photosPicker(isPresented: $showPicker, selection: $picked, selectionBehavior: .ordered,
                      matching: purpose == .sound ? .videos : .any(of: [.videos, .images]), preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            switch purpose {
            case .clips: model.importItems(items)
            case .overlays: model.importOverlays(items)
            case .sound: model.importSound(items)
            }
            picked = []
        }
        .fileImporter(isPresented: $showAudioPicker, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): model.importAudio(url)
            case .failure(let error): model.notice = error.localizedDescription
            }
        }
        .sheet(isPresented: $showBoard) { BoardView(model: model) }
        .sheet(isPresented: $showCaptions) { CaptionSheet(model: model) }
        .sheet(isPresented: $showTranscript) { TranscriptSheet(model: model) }
        .sheet(item: $model.found) { find in FoundTextSheet(find: find) { model.hide($0, from: find) } }
        .fileMover(isPresented: Binding(get: { model.backupFile != nil }, set: { if !$0 { model.backupFile = nil } }), file: model.backupFile) { result in
            if case .failure(let error) = result { model.notice = error.localizedDescription }
        }
        .fullScreenCover(item: $cropping) { request in
            CropView(clip: request.clip, source: MediaStore.url(request.clip.fileName, in: model.project.id), time: request.time) { crop, turns, flipped in
                guard let i = model.project.clipIndex(id: request.clip.id) else { return }
                model.edit {
                    $0.clips[i].crop = crop
                    $0.clips[i].quarterTurns = turns
                    $0.clips[i].flipped = flipped
                }
            }
        }
        .sheet(isPresented: $showExport, onDismiss: { model.restorePreview() }) { ExportSheet(project: model.project) }
        .alert("Cutboard", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.notice ?? "")
        }
        .overlay { busyOverlay }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // The phone may have refused to draw while the app was away.
            Compositor.renewEngine()
            model.refresh()
        }
        .onChange(of: model.selection) { _, _ in panel = nil }
        .onDisappear { model.close() }
    }

    private var tall: some View {
        GeometryReader { geo in
            // Short with just the tool row, so the picture gets the space. A panel grows to fit its
            // settings, up to about half the screen, and scrolls beyond that.
            let height = showsTools ? 84 : min(max(panelHeight, 195), max(geo.size.height * 0.5, 195))
            VStack(spacing: 0) {
                preview
                transport
                TimelineStrip(model: model).frame(height: height > 240 ? 112 : 160)
                controls
                    .frame(height: height, alignment: .top)
                    .frame(maxWidth: .infinity)
                    .background(Color(white: 0.11))
            }
            .animation(.snappy(duration: 0.25), value: height)
        }
    }

    /// Picture on the left, tools on the right, timeline across the bottom.
    private var wide: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    preview
                    HStack(spacing: 14) {
                        Button("Back", systemImage: "chevron.left") { dismiss() }.labelStyle(.iconOnly)
                        historyButtons.labelStyle(.iconOnly)
                        transport
                        exportButton
                    }
                    .padding(.horizontal, 8)
                }
                controls
                    .frame(width: showsTools ? 150 : 310)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(Color(white: 0.11))
            }
            TimelineStrip(model: model).frame(height: 112)
        }
    }

    @ViewBuilder
    private var historyButtons: some View {
        Button("Undo", systemImage: "arrow.uturn.backward") { model.undo() }.disabled(!model.canUndo)
        Button("Redo", systemImage: "arrow.uturn.forward") { model.redo() }.disabled(!model.canRedo)
    }

    private var exportButton: some View {
        Button("Export") {
            model.releasePreview()
            showExport = true
        }
        .bold()
        .disabled(model.project.clips.isEmpty)
    }

    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            historyButtons
            exportButton
        }
    }

    @ViewBuilder
    private var preview: some View {
        if model.project.clips.isEmpty {
            ContentUnavailableView {
                Label("Add your first clip", systemImage: "video.badge.plus")
            } description: {
                Text("Pick as many videos and photos as you like. They land in the order you tap them.")
            } actions: {
                Button("Add media") { pick(.clips) }.buttonStyle(.borderedProminent)
            }
        } else {
            PreviewCanvas(model: model)
        }
    }

    private var transport: some View {
        HStack {
            TimeLabel(playhead: model.playhead).frame(width: 60, alignment: .leading)
            Spacer()
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 44)
            }
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
            .disabled(model.isRecording)
            Spacer()
            Text(timecode(model.duration)).frame(width: 60, alignment: .trailing).foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal)
    }

    @ViewBuilder
    private var busyOverlay: some View {
        if let busy = model.busy {
            ZStack {
                Color.black.opacity(0.6).ignoresSafeArea()
                VStack(spacing: 14) {
                    if let p = model.busyProgress { ProgressView(value: p).frame(width: 180) } else { ProgressView() }
                    Text(busy)
                    Button("Cancel") { model.cancelJob() }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    // MARK: Bottom controls

    @ViewBuilder
    private var controls: some View {
        VStack(spacing: 0) {
            if let panel {
                PanelView(model: model, panel: panel) { self.panel = nil }
            } else {
                switch model.selection {
                case .blur: BlurPanel(model: model)
                case .text: TextPanel(model: model)
                case .audio: AudioPanel(model: model)
                case .overlay: OverlayPanel(model: model)
                case .zoom: ZoomPanel(model: model)
                case .clip: clipTools
                case .none: mainTools
                }
            }
        }
        .environment(\.reportPanelHeight, { panelHeight = $0 })
    }

    private func startCrop() {
        guard let i = model.selectedClipIndex else { return }
        model.pause()
        cropping = CropRequest(clip: model.project.clips[i], time: model.project.sourceTime(clip: i, at: model.time))
    }

    private func pick(_ purpose: PickPurpose) {
        self.purpose = purpose
        showPicker = true
    }

    private var showsTools: Bool {
        guard panel == nil else { return false }
        switch model.selection {
        case .none, .clip: return true
        default: return false
        }
    }

    private var selectedClip: Clip? { model.selectedClipIndex.map { model.project.clips[$0] } }
    private var isSteady: Bool { selectedClip?.steady != nil }
    private var isClean: Bool { selectedClip?.cleanSound != nil }
    private var hasClips: Bool { !model.project.clips.isEmpty }

    /// Nothing selected: the everyday tools, one row.
    private var mainTools: some View {
        ToolRow(grid: landscape) {
            ToolMenu("Add", "plus") {
                Button("Videos and photos", systemImage: "film") { pick(.clips) }
                Button("On top of the video", systemImage: "square.on.square") { pick(.overlays) }.disabled(!hasClips)
                Menu("Arrow or shape", systemImage: "arrow.up.right") {
                    ForEach(ShapeKind.allCases, id: \.self) { kind in
                        Button(kind.rawValue.capitalized, systemImage: kind.icon) { model.addShape(kind) }
                    }
                }
                .disabled(!hasClips)
            }
            Group {
                ToolButton("Split", "scissors") { model.split() }
                blurMenu
                ToolMenu("Text", "textformat") {
                    Button("Add text", systemImage: "textformat") { model.addText() }
                    Button("Auto captions", systemImage: "captions.bubble") { showCaptions = true }
                    Button("Edit by transcript", systemImage: "text.quote") { showTranscript = true }
                }
                if model.isRecording {
                    ToolButton("Stop", "stop.circle.fill", role: .destructive) { model.toggleRecording() }
                } else {
                    ToolMenu("Sound", "music.note") {
                        Button("Music or audio file", systemImage: "music.note") { showAudioPicker = true }
                        Button("Sound from a video", systemImage: "waveform") { pick(.sound) }
                        Button("Record voiceover", systemImage: "mic") { model.toggleRecording() }
                        Menu("Sound effects", systemImage: "bell") {
                            ForEach(SoundEffect.allCases, id: \.self) { effect in
                                Button(effect.rawValue.capitalized) { model.addSound(effect) }
                            }
                        }
                        Button("Clean up all sound", systemImage: "wand.and.stars") { model.cleanEverything() }
                    }
                }
                ToolMenu("More", "ellipsis") {
                    Button("Shape and background", systemImage: "aspectratio") { panel = .canvas }
                    Button("Reorder clips", systemImage: "square.grid.2x2") { showBoard = true }
                    Button("Save this frame as a photo", systemImage: "photo") { model.saveFrame() }
                    Button("Back up project", systemImage: "externaldrive") { model.backUp() }
                }
            }
            .disabled(!hasClips)
        }
    }

    /// A clip is selected.
    private var clipTools: some View {
        ToolRow(grid: landscape) {
            ToolButton("Split", "scissors") { model.split() }
            blurMenu
            ToolMenu("Look", "camera.filters") {
                Button("Filters", systemImage: "camera.filters") { panel = .filters }
                Button("Effects", systemImage: "sparkles") { panel = .effects }
                Button("Adjust color", systemImage: "slider.horizontal.3") { panel = .adjust }
                Button("Match colors to clip before", systemImage: "eyedropper") { model.matchColors() }
                    .disabled((model.selectedClipIndex ?? 0) == 0)
                Button("Copy look to all clips", systemImage: "square.on.square") { model.copyLookToAll() }
                Button("Transition", systemImage: "rectangle.on.rectangle") { panel = .transition }
                Button("Remove background", systemImage: "person.crop.rectangle") { panel = .cutout }
            }
            ToolButton("Crop", "crop.rotate") { startCrop() }
            ToolMenu("More", "ellipsis") {
                Section("Clip") {
                    Button("Speed", systemImage: "speedometer") { panel = .speed }
                    Button("Zoom in here", systemImage: "plus.magnifyingglass") { model.addZoom() }
                    Button(isSteady ? "Shake reduction: on" : "Reduce shake", systemImage: isSteady ? "checkmark" : "hand.raised") { model.toggleSteady() }
                        .disabled(selectedClip?.isStill ?? true)
                    Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicateClip() }
                    Button("Freeze frame", systemImage: "snowflake") { model.freezeFrame() }
                    Button("Reverse", systemImage: "backward") { model.reverseClip() }
                }
                Section("Sound") {
                    Button("Volume", systemImage: "speaker.wave.2") { panel = .volume }
                    Button(isClean ? "Clean sound: on" : "Clean up sound", systemImage: isClean ? "checkmark" : "wand.and.stars") { model.toggleCleanSound() }
                    Button("Change voice", systemImage: "person.wave.2") { panel = .voice }
                        .disabled(selectedClip?.isStill ?? true)
                    Button("Cut silence", systemImage: "waveform.path") { model.cutSilence() }
                    Button("Detach sound", systemImage: "waveform") { model.detachAudio() }
                }
            }
            ToolButton("Delete", "trash", role: .destructive) { model.deleteSelection() }
        }
    }

    private var blurMenu: some View {
        ToolMenu("Blur", "circle.dashed") {
            Button("Blur an area", systemImage: "circle.dashed") { model.addBlur() }
            Button("Blur all faces", systemImage: "face.dashed") { model.blurFaces() }
            Button("Blur text and plates", systemImage: "text.viewfinder") { model.findText() }
        }
    }
}

private struct TimeLabel: View {
    @ObservedObject var playhead: Playhead
    var body: some View { Text(timecode(playhead.time)).accessibilityIdentifier("time") }
}

/// One evenly spaced row, or two columns beside the picture. Every tool stays visible either way.
struct ToolRow<Content: View>: View {
    let grid: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if grid {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) { content }
                .padding(8)
        } else {
            HStack(spacing: 2) { content }.padding(.horizontal, 8).padding(.vertical, 12)
        }
    }
}

private struct ToolLabel: View {
    let title: String
    let icon: String
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 21)).frame(height: 26)
            Text(title).font(.caption)
        }
        .frame(maxWidth: .infinity, minHeight: 56)
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.35)
    }
}

struct ToolButton: View {
    let title: String
    let icon: String
    let role: ButtonRole?
    let action: () -> Void

    init(_ title: String, _ icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role, action: action) { ToolLabel(title: title, icon: icon) }
            .buttonStyle(.plain)
            .foregroundStyle(role == .destructive ? Color.red : Color.white)
    }
}

/// Looks like a tool button and opens a short list of choices.
struct ToolMenu<Items: View>: View {
    let title: String
    let icon: String
    let items: Items

    init(_ title: String, _ icon: String, @ViewBuilder items: () -> Items) {
        self.title = title
        self.icon = icon
        self.items = items()
    }

    var body: some View {
        Menu { items } label: { ToolLabel(title: title, icon: icon) }
            .menuOrder(.fixed)
            .buttonStyle(.plain)
            .foregroundStyle(Color.white)
    }
}

/// All clips as a list: drag to reorder, swipe to delete.
struct BoardView: View {
    @ObservedObject var model: EditorModel
    @StateObject private var thumbs = ThumbnailStore()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(model.project.clips.enumerated()), id: \.element.id) { i, clip in
                    HStack(spacing: 12) {
                        Group {
                            if let image = thumbs.image(clip, at: clip.trimStart) {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                Color(white: 0.2)
                            }
                        }
                        .frame(width: 72, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading) {
                            Text("\(clip.isStill ? "Photo" : "Clip") \(i + 1)")
                            Text(timecode(clip.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !clip.blurs.isEmpty { Image(systemName: "circle.dashed").foregroundStyle(.purple) }
                    }
                }
                .onMove { from, to in model.edit { $0.clips.move(fromOffsets: from, toOffset: to) } }
                .onDelete { offsets in
                    model.selection = .none
                    model.edit { $0.clips.remove(atOffsets: offsets) }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Board")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { for clip in model.project.clips { await thumbs.load(clip, project: model.project.id) } }
        }
    }
}

struct ExportSheet: View {
    let project: Project
    @StateObject private var exporter = Exporter()
    @AppStorage("exportSide") private var side = ExportQuality.fullHD.rawValue
    @AppStorage("exportFPS") private var fps = 30
    @AppStorage("exportHEVC") private var hevc = false
    @State private var kind = ExportKind.video
    private var quality: ExportQuality { ExportQuality(rawValue: side) ?? .fullHD }
    @Environment(\.dismiss) private var dismiss

    private var running: Bool { if case .running = exporter.state { return true } else { return false } }

    var body: some View {
        NavigationStack {
            Form {
                switch exporter.state {
                case .running:
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(exporter.progress < 0.005 ? "Getting ready…" : "Exporting \(Int(exporter.progress * 100))%")
                                .font(.headline.monospacedDigit())
                            ProgressView(value: exporter.progress)
                        }
                        .padding(.vertical, 6)
                        Button("Cancel export", role: .destructive) { exporter.cancel() }
                    } footer: { Text("Keep Cutboard open until this finishes.") }
                case .finished(let url):
                    result(url)
                    Section { Button("Export again with other settings") { exporter.state = .idle } }
                case .failed(let message):
                    Section { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                    options
                case .idle:
                    options
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(running) }
        }
        .interactiveDismissDisabled(running)
        .onChange(of: running) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
    }

    @ViewBuilder
    private func result(_ url: URL) -> some View {
        Section {
            if url.pathExtension == "m4a" {
                Label("Your sound file is ready", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
            } else if exporter.savedToPhotos {
                Label("Saved to Photos", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
            } else if exporter.saving {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Saving to Photos…")
                }
            } else {
                if let problem = exporter.saveProblem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                Button("Save to Photos", systemImage: "square.and.arrow.down") { Task { await exporter.saveToPhotos(url) } }
            }
            ShareLink("Share or save to Files", item: url)
        } footer: {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            Text(["\(Exporter.megabytes(Double(bytes))).", exporter.remark].compactMap { $0 }.joined(separator: " "))
        }
    }

    private func start() {
        Task {
            await exporter.export(project, kind: kind, quality: quality, fps: fps, hevc: hevc)
            // Straight into Photos, so a finished video is never left behind here.
            if case .finished(let url) = exporter.state, url.pathExtension != "m4a" { await exporter.saveToPhotos(url) }
        }
    }

    @ViewBuilder
    private var options: some View {
        let size = project.renderSize(shortSide: quality.rawValue), smaller = hevc || ExportPlan.needsHEVC(size)
        Section {
            Picker("Export as", selection: $kind) {
                ForEach(ExportKind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            if kind == .video {
                Picker("Resolution", selection: $side) {
                    ForEach(ExportQuality.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Frame rate", selection: $fps) {
                    ForEach([24, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
                }
                Toggle("Smaller file (HEVC)", isOn: $hevc)
            }
        } footer: {
            switch kind {
            case .video:
                Text("\(Int(size.width)) × \(Int(size.height)), up to about \(Exporter.megabytes(ExportPlan.bytes(size, fps: fps, hevc: smaller, duration: project.duration))). No watermark. Location and camera details are left out.")
            case .gif: Text("Small, silent and looping. Up to 30 seconds.")
            case .sound: Text("Just the sound, as an M4A file.")
            }
        }
        Section {
            Button { start() } label: {
                Text("Export \(kind == .gif ? "GIF" : kind.rawValue.lowercased())").bold().frame(maxWidth: .infinity)
            }
        }
    }
}
