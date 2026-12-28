import SwiftUI

struct ZoomPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var playhead: Playhead

    init(model: EditorModel) {
        self.model = model
        playhead = model.playhead
    }

    var body: some View {
        if let (i, j) = model.selectedZoom {
            let clip = model.project.clips[i], zoom = clip.zooms[j]
            let s = model.project.sourceTime(clip: i, at: model.time)
            PanelScaffold(title: "Zoom", onDelete: { model.deleteSelection() }, onDone: { model.selection = .none }) {
                Text(zoom.isActive(at: s) && model.project.clipIndex(at: model.time) == i
                     ? "Drag the box over what matters. It fills the screen, then zooms back out. Press play to see it."
                     : "Move the playhead inside the blue bar to see and move the box.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button("Start here") { model.updateZoom { if s < $0.end - 0.3 { $0.start = s } } }
                    Button("End here") { model.updateZoom { if s > $0.start + 0.3 { $0.end = s } } }
                }
                .font(.caption)
            }
        }
    }
}

/// Lists the writing found in the picture so only the right things get hidden.
struct FoundTextSheet: View {
    let find: TextFind
    let onHide: ([FoundText]) -> Void
    @State private var chosen: Set<UUID>
    @Environment(\.dismiss) private var dismiss

    init(find: TextFind, onHide: @escaping ([FoundText]) -> Void) {
        self.find = find
        self.onHide = onHide
        // Plates are what people nearly always want hidden; without one, start with everything.
        let plates = find.items.filter(\.isPlate)
        _chosen = State(initialValue: Set((plates.isEmpty ? find.items : plates).map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(find.items) { item in
                        Button {
                            if chosen.remove(item.id) == nil { chosen.insert(item.id) }
                        } label: {
                            HStack {
                                Image(systemName: chosen.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(chosen.contains(item.id) ? Color.yellow : Color.secondary)
                                VStack(alignment: .leading) {
                                    Text(item.text).foregroundStyle(Color.white)
                                    if item.isPlate { Text("Possibly a licence plate").font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                } footer: {
                    Text("This looks at the current frame and follows what you pick to the end of the clip. Text that appears later needs another look there.")
                }
            }
            .navigationTitle("Hide text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Blur \(chosen.count)") {
                        dismiss()
                        onHide(find.items.filter { chosen.contains($0.id) })
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// What was said, as text. Striking words out cuts them from the video.
struct TranscriptSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var locale: Locale?
    @State private var words: [UUID: [SpokenWord]]?
    @State private var removed: [UUID: Set<Int>] = [:]
    @State private var problem: String?

    private struct Line: Identifiable {
        let clip: UUID
        let range: Range<Int>
        var id: String { "\(clip)-\(range.lowerBound)" }
    }

    /// `words` is for showing the sheet without listening first.
    init(model: EditorModel, words: [UUID: [SpokenWord]]? = nil) {
        self.model = model
        _words = State(initialValue: words)
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.busy != nil {
                    VStack(spacing: 14) {
                        ProgressView(value: model.busyProgress ?? 0).frame(width: 180)
                        Text(model.busy ?? "")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let words, words.values.contains(where: { !$0.isEmpty }) {
                    transcript(words)
                } else {
                    Form {
                        LanguagePicker(chosen: $locale)
                        if words != nil { Text("No speech found. Check the language, and that the clips aren't muted.") }
                        if let problem { Text(problem).foregroundStyle(.orange) }
                        if let locale { Button("Show what was said") { load(locale) }.bold() }
                    }
                }
            }
            .navigationTitle("Edit by transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if model.busy != nil { model.cancelJob() }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let words, count > 0 {
                        Button("Cut \(count) word\(count == 1 ? "" : "s")") {
                            model.cutWords(removed, of: words)
                            dismiss()
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(model.busy != nil || count > 0)
    }

    private var count: Int { removed.values.reduce(0) { $0 + $1.count } }

    private func load(_ locale: Locale) {
        problem = nil
        model.loadTranscript(locale: locale) { result in
            switch result {
            case .success(let found): words = found
            case .failure(let error): if !(error is CancellationError) { problem = error.localizedDescription }
            }
        }
    }

    private func transcript(_ words: [UUID: [SpokenWord]]) -> some View {
        let lines = model.project.clips.flatMap { clip in
            SpeechTools.sentences(words[clip.id] ?? []).map { Line(clip: clip.id, range: $0) }
        }
        return List {
            Section {
                ForEach(lines) { line in
                    let all = words[line.clip] ?? [], gone = removed[line.clip] ?? []
                    let whole = line.range.allSatisfy(gone.contains)
                    HStack(alignment: .top) {
                        WordFlow {
                            ForEach(line.range, id: \.self) { i in
                                Text(all[i].text)
                                    .strikethrough(gone.contains(i), color: .red)
                                    .foregroundStyle(gone.contains(i) ? Color.secondary : Color.white)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                    .onTapGesture { removed[line.clip, default: []].formSymmetricDifference([i]) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button(whole ? "Keep sentence" : "Cut sentence", systemImage: whole ? "arrow.uturn.backward" : "scissors") {
                            if whole { removed[line.clip]?.subtract(line.range) } else { removed[line.clip, default: []].formUnion(line.range) }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).frame(width: 40, height: 32)
                    }
                }
            } header: {
                Text("Tap words, or the scissors for a whole sentence")
            } footer: {
                Text("Captions and overlays move along with the cuts. Music stays where it is. You can undo it all.")
            }
        }
    }
}

/// Wraps words like a paragraph, while each stays tappable.
private struct WordFlow: Layout {
    private func place(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width + 0.5 { // sizes get rounded to whole pixels
                x = 0
                y += line
                line = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + 6
            widest = max(widest, x - 6)
            line = max(line, size.height)
        }
        return (points, CGSize(width: widest, height: y + line))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Claims the full width it wrapped to, so it's given that same width when drawn.
        let size = place(subviews, width: proposal.width ?? .infinity).size
        guard let width = proposal.width, width.isFinite else { return size }
        return CGSize(width: max(width, size.width), height: size.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, p) in zip(subviews, place(subviews, width: bounds.width).points) {
            view.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }
}

/// Languages this phone can transcribe by itself.
struct LanguagePicker: View {
    @Binding var chosen: Locale?
    @State private var languages: [Locale] = []

    var body: some View {
        Section {
            if languages.isEmpty {
                Text("No languages are on this phone yet. Add one under Settings > General > Keyboard > Dictation Languages, then come back.")
            } else {
                Picker("Spoken language", selection: $chosen) {
                    ForEach(languages, id: \.identifier) { Text(Listener.name($0)).tag(Locale?.some($0)) }
                }
            }
        } footer: {
            Text("Your sound never leaves this phone.")
        }
        .onAppear {
            languages = Listener.languages()
            guard chosen == nil else { return }
            let code = Locale.current.language.languageCode
            chosen = languages.first { $0.language.languageCode == code && $0.region == Locale.current.region }
                ?? languages.first { $0.language.languageCode == code } ?? languages.first
        }
    }
}
