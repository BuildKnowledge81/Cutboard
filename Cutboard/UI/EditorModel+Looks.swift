import SwiftUI

extension EditorModel {
    // MARK: Voice

    /// File name of `name` with the voice changed, making it if needed. Nil when no change is wanted.
    func voiced(_ name: String, _ voice: VoiceKind?) async throws -> String? {
        guard let voice else { return nil }
        let result = "\((name as NSString).deletingPathExtension)-\(voice.rawValue).m4a", id = project.id
        let target = MediaStore.url(result, in: id)
        if FileManager.default.fileExists(atPath: target.path) { return result }
        let made = try await background { try await SoundFile.change(MediaStore.url(name, in: id), voice, to: target, progress: $0) }
        guard made else { throw EditorError.failed("There's no sound here to change.") }
        return result
    }

    func setClipVoice(_ voice: VoiceKind?) {
        guard let i = selectedClipIndex, project.clips[i].voice != voice else { return }
        let clip = project.clips[i]
        run("Changing the voice…") { model in
            let file = try await model.voiced(clip.cleanSound ?? clip.fileName, voice)
            model.edit {
                guard let i = $0.clipIndex(id: clip.id) else { return }
                $0.clips[i].voice = voice
                $0.clips[i].voiceSound = file
            }
        }
    }

    // MARK: Added sounds

    func addSound(_ effect: SoundEffect) {
        let start = min(time, max(duration - 0.1, 0))
        run("Adding sound…") { model in
            let url = try MediaStore.newURL(ext: "m4a", in: model.project.id)
            try SoundFile.write(effect, to: url)
            var item = try await MediaStore.audioItem(for: url, title: effect.rawValue.capitalized)
            item.start = start
            model.edit { $0.audio.append(item) }
            model.selection = .audio(item.id)
        }
    }

    /// Adds a spoken version of the selected text where the text appears.
    func readAloud() {
        guard let i = selectedTextIndex else { return }
        let text = project.texts[i]
        guard !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pause()
        run("Reading it aloud…") { model in
            let url = try MediaStore.newURL(ext: "caf", in: model.project.id)
            try await Speaker.speak(text.text, to: url)
            // Named like a recording, so music makes room for it.
            var item = try await MediaStore.audioItem(for: url, title: "Voiceover")
            item.start = text.start
            item.volume = 1
            model.edit { p in
                p.audio.append(item)
                // Keep the text up while it's being read.
                if let i = p.texts.firstIndex(where: { $0.id == text.id }), !text.isCaption {
                    p.texts[i].end = min(max(text.end, item.end), max(p.duration, text.end))
                }
            }
        }
    }

    // MARK: Shapes and color looks

    func addShape(_ kind: ShapeKind) {
        guard duration > 0 else { return }
        pause()
        let start = min(time, max(duration - 1, 0))
        run("Adding shape…") { model in
            let url = try MediaStore.newURL(ext: "png", in: model.project.id)
            guard let data = ShapeDrawer.image(kind).pngData() else { throw EditorError.failed("Couldn't draw that shape.") }
            try data.write(to: url)
            var item = OverlayItem(fileName: url.lastPathComponent, isStill: true, sourceDuration: 0, sourceWidth: ShapeDrawer.side,
                                   sourceHeight: ShapeDrawer.side, start: start, length: min(3, max(model.duration - start, 0.5)))
            item.keyframes[0].pose.scale = 0.3
            item.style.tintHex = "FF453A"
            item.style.entrance = .pop
            model.edit { $0.overlays.append(item) }
            model.selection = .overlay(item.id)
            model.seek(to: min(start + 0.4, model.duration))
        }
    }

    func importLook(_ picked: URL) {
        guard let i = selectedClipIndex else { return }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            guard let text = try? String(contentsOf: picked, encoding: .utf8), ColorTable(cube: text) != nil else {
                throw EditorError.failed("This isn't a 3D .cube color look, or it's larger than 64 steps.")
            }
            let target = try MediaStore.newURL(ext: "cube", in: project.id)
            try text.write(to: target, atomically: true, encoding: .utf8)
            edit { $0.clips[i].lutFile = target.lastPathComponent }
        } catch { notice = error.localizedDescription }
    }

    // MARK: Following the action

    var followsAction: Bool { project.clips.contains { $0.focus != nil } }

    /// Fills the canvas and keeps people, or whatever stands out, in view.
    func toggleFollowAction() {
        if followsAction {
            edit { p in for i in p.clips.indices { p.clips[i].focus = nil } }
            return
        }
        pause()
        let project = self.project
        run("Finding the action…") { model in
            var paths: [UUID: FocusPath] = [:]
            for (n, clip) in project.clips.enumerated() {
                model.busy = "Finding the action… clip \(n + 1) of \(project.clips.count)"
                let url = MediaStore.url(clip.fileName, in: project.id), end = clip.isStill ? min(clip.trimStart + 0.1, clip.trimEnd) : clip.trimEnd
                paths[clip.id] = try await model.background { try await Reframer.path(url, from: clip.trimStart, to: end, progress: $0) }
            }
            guard !paths.isEmpty else {
                model.notice = "Nothing stood out enough to follow. You can still drag the picture into place yourself."
                return
            }
            model.edit { p in
                p.fillsCanvas = true
                for (id, path) in paths { if let i = p.clipIndex(id: id) { p.clips[i].focus = path } }
            }
            if model.project.aspect == .original { model.notice = "Now pick a shape such as 9:16. The picture will move to keep the action in view." }
        }
    }

    // MARK: Photo

    func saveFrame() {
        pause()
        let project = self.project, at = time
        run("Saving this frame…") { model in
            let url = try await Exporter.still(project, at: at)
            defer { try? FileManager.default.removeItem(at: url) }
            try await PhotoSaver.save(url, isVideo: false)
            model.notice = "Saved to Photos."
        }
    }
}
