import SwiftUI

struct OverlayPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var playhead: Playhead

    init(model: EditorModel) {
        self.model = model
        playhead = model.playhead
    }

    var body: some View {
        if let i = model.selectedOverlayIndex {
            let item = model.project.overlays[i]
            let s = item.sourceTime(at: model.time)
            PanelScaffold(title: "Overlay", onDelete: { model.deleteSelection() }, onDone: { model.selection = .none }) {
                Text("Drag, pinch and twist it on the picture.").font(.caption).foregroundStyle(.secondary)
                EditSlider(title: "Size", value: item.pose(at: s).scale, range: 0.05...3, model: model) { v in
                    model.updateOverlay(undoable: false) {
                        var pose = $0.pose(at: s)
                        pose.scale = v
                        $0.setPose(pose, at: s)
                    }
                }
                EditSlider(title: "Opacity", value: item.opacity, range: 0...1, model: model) { v in
                    model.updateOverlay(undoable: false) { $0.opacity = v }
                }
                if !item.isStill {
                    EditSlider(title: "Volume", value: item.volume, range: 0...1, model: model) { v in
                        model.updateOverlay(undoable: false) { $0.volume = v }
                    }
                }
                MoreOptions {
                    CutoutControls(cutout: item.cutout, model: model) { undoable, change in
                        model.updateOverlay(undoable: undoable) { change(&$0.cutout) }
                    }
                    HStack(spacing: 16) {
                        Button("Add keyframe", systemImage: "diamond") { model.updateOverlay { $0.addKeyframe(at: s) } }
                            .disabled(!item.isActive(at: model.time))
                        if item.keyframes.count > 1 {
                            Button("Clear motion") {
                                model.updateOverlay { $0.keyframes = [PoseKeyframe(time: s, pose: $0.pose(at: s))] }
                            }
                        }
                        Button("Flip") { model.updateOverlay { $0.flipped.toggle() } }
                    }
                    .font(.caption)
                    HStack(spacing: 16) {
                        Button("Bring to front") {
                            model.edit { $0.overlays.append($0.overlays.remove(at: i)) }
                        }
                        Button("Send to back") {
                            model.edit { $0.overlays.insert($0.overlays.remove(at: i), at: 0) }
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }
}

/// Green screen and background removal, for clips and overlays alike.
struct CutoutControls: View {
    let cutout: Cutout
    let model: EditorModel
    let onChange: (_ undoable: Bool, _ change: @escaping (inout Cutout) -> Void) -> Void

    var body: some View {
        Text("Remove background").font(.caption)
        Chips(options: CutoutMode.allCases, selected: cutout.mode, label: {
            switch $0 {
            case .none: return "Off"
            case .greenScreen: return "Green screen"
            case .person: return "Keep people"
            }
        }) { mode in onChange(true) { $0.mode = mode } }
        if cutout.mode == .greenScreen {
            Chips(options: ["00FF00", "0000FF"], selected: cutout.colorHex, label: { $0 == "00FF00" ? "Green" : "Blue" }) { hex in
                onChange(true) { $0.colorHex = hex }
            }
            EditSlider(title: "Range", value: cutout.tolerance, range: 0...1, model: model) { v in onChange(false) { $0.tolerance = v } }
            EditSlider(title: "Softness", value: cutout.softness, range: 0...1, model: model) { v in onChange(false) { $0.softness = v } }
        }
    }
}

struct CaptionSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var languages: [Locale] = []
    @State private var chosen = ""

    var body: some View {
        NavigationStack {
            Form {
                if languages.isEmpty {
                    Text("No caption languages are on this phone yet. Add one under Settings > General > Keyboard > Dictation Languages, then come back.")
                } else {
                    Section {
                        Picker("Spoken language", selection: $chosen) {
                            ForEach(languages, id: \.identifier) { Text(Listener.name($0)).tag($0.identifier) }
                        }
                    } footer: {
                        Text("Your sound never leaves this phone. Making captions again replaces the current ones.")
                    }
                    Button("Make captions") {
                        dismiss()
                        if let locale = languages.first(where: { $0.identifier == chosen }) { model.makeCaptions(locale: locale) }
                    }
                    .bold()
                }
            }
            .navigationTitle("Auto captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .onAppear {
                languages = Listener.languages()
                let code = Locale.current.language.languageCode
                let match = languages.first { $0.language.languageCode == code && $0.region == Locale.current.region }
                    ?? languages.first { $0.language.languageCode == code } ?? languages.first
                chosen = match?.identifier ?? ""
            }
        }
        .presentationDetents([.medium])
    }
}
