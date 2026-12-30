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
                Text("Drag, pinch and twist it on the picture.").font(.footnote).foregroundStyle(.secondary)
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
                Chips(options: EntranceKind.allCases, selected: item.style.entrance, label: { $0 == .none ? "No animation" : $0.rawValue.capitalized }) { kind in
                    model.updateOverlay { $0.style.entrance = kind }
                }
                if item.style.tintHex != nil {
                    HStack(spacing: 10) {
                        ForEach(["FF453A", "FFD60A", "30D158", "0A84FF", "FFFFFF", "000000"], id: \.self) { hex in
                            Circle().fill(Color(uiColor: UIColor(hex: hex))).frame(width: 28, height: 28)
                                .overlay(Circle().stroke(item.style.tintHex == hex ? Color.yellow : Color.gray, lineWidth: item.style.tintHex == hex ? 3 : 1))
                                .onTapGesture { model.updateOverlay { $0.style.tintHex = hex } }
                        }
                    }
                }
                MoreOptions {
                    if item.style.tintHex == nil {
                        Segments(title: "Shape", options: OverlayShape.allCases, selected: item.style.shape, label: { $0.rawValue.capitalized }) { shape in
                            model.updateOverlay { $0.style.shape = shape }
                        }
                        Toggle("White border", isOn: Binding(get: { item.style.border }, set: { v in model.updateOverlay { $0.style.border = v } }))
                    }
                    Toggle("Shadow", isOn: Binding(get: { item.style.shadow }, set: { v in model.updateOverlay { $0.style.shadow = v } }))
                    Text("Blend with the video").font(.footnote)
                    Segments(title: "Blend", options: BlendKind.allCases, selected: item.style.blend, label: { $0.label }) { blend in
                        model.updateOverlay { $0.style.blend = blend }
                    }
                    CutoutControls(cutout: item.cutout, model: model) { undoable, change in
                        model.updateOverlay(undoable: undoable) { change(&$0.cutout) }
                    }
                    ButtonFlow {
                        Button("Add keyframe", systemImage: "diamond") { model.updateOverlay { $0.addKeyframe(at: s) } }
                            .disabled(!item.isActive(at: model.time))
                        if item.keyframes.count > 1 {
                            Button("Clear motion") {
                                model.updateOverlay { $0.keyframes = [PoseKeyframe(time: s, pose: $0.pose(at: s))] }
                            }
                        }
                        Button("Flip") { model.updateOverlay { $0.flipped.toggle() } }
                    }
                    .font(.footnote)
                    ButtonFlow {
                        Button("Bring to front") {
                            model.edit { $0.overlays.append($0.overlays.remove(at: i)) }
                        }
                        Button("Send to back") {
                            model.edit { $0.overlays.insert($0.overlays.remove(at: i), at: 0) }
                        }
                    }
                    .font(.footnote)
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
        Text("Remove background").font(.footnote)
        Segments(title: "Remove background", options: CutoutMode.allCases, selected: cutout.mode, label: {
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
    @State private var locale: Locale?

    var body: some View {
        NavigationStack {
            Form {
                LanguagePicker(chosen: $locale)
                if let locale {
                    Section {
                        Button("Make captions") {
                            dismiss()
                            model.makeCaptions(locale: locale)
                        }
                        .bold()
                    } footer: {
                        Text("Making captions again replaces the current ones.")
                    }
                }
            }
            .navigationTitle("Auto captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
        }
        .presentationDetents([.medium])
    }
}
