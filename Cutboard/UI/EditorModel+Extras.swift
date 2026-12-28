import PhotosUI
import SwiftUI

extension EditorModel {
    // MARK: Overlays

    var selectedOverlayIndex: Int? {
        guard case .overlay(let id) = selection else { return nil }
        return project.overlays.firstIndex { $0.id == id }
    }

    func importOverlays(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        pause()
        let start = min(time, max(duration - 1, 0))
        run("Adding overlay…") { model in
            var added: [OverlayItem] = [], failures = 0
            for item in items {
                try Task.checkCancellation()
                do {
                    var overlay = try await MediaStore.importOverlay(item, into: model.project.id)
                    overlay.start = start
                    overlay.length = min(overlay.length, max(model.duration - start, 0.5))
                    added.append(overlay)
                } catch is CancellationError { throw CancellationError() } catch { failures += 1 }
            }
            if let last = added.last {
                model.edit { $0.overlays += added }
                model.selection = .overlay(last.id)
            }
            if failures > 0 { model.notice = "\(failures) of \(items.count) items couldn't be added." }
        }
    }

    func updateOverlay(undoable: Bool = true, _ change: (inout OverlayItem) -> Void) {
        guard let i = selectedOverlayIndex else { return }
        if undoable { checkpoint() }
        apply { change(&$0.overlays[i]) }
    }

    // MARK: Sound

    /// Takes the sound from videos in the photo library.
    func importSound(_ items: [PhotosPickerItem]) {
        guard let item = items.first else { return }
        let start = time
        run("Getting the sound…") { model in
            let clip = try await MediaStore.importItem(item, into: model.project.id)
            var audio = try await MediaStore.audioItem(for: MediaStore.url(clip.fileName, in: model.project.id), title: "Video sound")
            audio.start = start
            if model.duration > start { audio.length = min(audio.length, model.duration - start) }
            model.edit { $0.audio.append(audio) }
            model.selection = .audio(audio.id)
        }
    }

    /// Puts the clip's own sound on a separate bar and mutes the clip.
    func detachAudio() {
        guard let i = selectedClipIndex else { return }
        let clip = project.clips[i], span = project.spans[i]
        guard clip.speed == 1, clip.curve == nil else {
            notice = "Set the clip back to 1× speed first. Detached sound always plays at normal speed."
            return
        }
        run("Detaching sound…") { model in
            var audio = try await MediaStore.audioItem(for: MediaStore.url(clip.fileName, in: model.project.id), title: "Clip sound")
            audio.start = span.start
            audio.trimStart = clip.trimStart
            audio.length = max(min(clip.duration, audio.sourceDuration - clip.trimStart), 0.1)
            audio.volume = clip.volume
            model.edit {
                if let index = $0.clipIndex(id: clip.id) { $0.clips[index].volume = 0 }
                $0.audio.append(audio)
            }
            model.selection = .audio(audio.id)
        }
    }

    func cutSilence() {
        guard let i = selectedClipIndex else { return }
        let clip = project.clips[i], url = MediaStore.url(clip.fileName, in: project.id)
        run("Listening for pauses…") { model in
            let step = 0.05
            let levels = try await Listener.levels(url, from: clip.trimStart, to: clip.trimEnd, step: step)
            guard let ranges = SpeechTools.loudRanges(levels, step: step, offset: clip.trimStart) else {
                model.notice = "No long pauses found in this clip."
                return
            }
            guard let index = model.project.clipIndex(id: clip.id) else { return }
            let before = model.duration
            let hadTiming = !model.project.texts.isEmpty || !model.project.overlays.isEmpty || !model.project.audio.isEmpty
            model.selection = .none
            model.edit { $0.keep(ranges, ofClip: index) }
            model.notice = String(format: "Cut %.1f seconds of silence.", before - model.duration)
                + (hadTiming ? " Text, overlays and music kept their old times, so check they still line up." : "")
        }
    }

    // MARK: Reverse

    func reverseClip() {
        guard let i = selectedClipIndex else { return }
        pause()
        let clip = project.clips[i], id = project.id
        guard !clip.isStill else { return }
        run("Reversing…") { model in
            let target = try MediaStore.newURL(ext: "mov", in: id)
            let source = MediaStore.url(clip.fileName, in: id)
            model.busyProgress = 0
            let report = model.progressReporter
            let work = Task.detached(priority: .userInitiated) {
                try await Reverser.reverse(url: source, from: clip.trimStart, to: clip.trimEnd, output: target,
                                           progress: report)
            }
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            let made = try await MediaStore.clip(for: target)
            model.edit { p in
                guard let index = p.clipIndex(id: clip.id) else { return }
                p.clips[index] = clip.reversed(fileName: made.fileName, sourceDuration: made.sourceDuration)
            }
            model.notice = "Reversed clips are silent. Undo brings the original back."
        }
    }

    // MARK: Captions

    func makeCaptions(locale: Locale) {
        pause()
        let project = self.project
        run("Writing captions…") { model in
            guard await Listener.requestPermission() else {
                model.notice = "Allow speech recognition in Settings to make captions."
                return
            }
            let style = project.texts.first { $0.isCaption }
            var captions: [TextOverlay] = []
            for (i, clip) in project.clips.enumerated() where !clip.isStill && clip.volume > 0 {
                model.busy = "Writing captions… clip \(i + 1) of \(project.clips.count)"
                model.busyProgress = 0
                let url = MediaStore.url(clip.fileName, in: project.id), start = project.spans[i].start
                let report = model.progressReporter
                let work = Task.detached(priority: .userInitiated) {
                    try await Listener.words(url, from: clip.trimStart, to: clip.trimEnd, locale: locale, progress: report)
                }
                let words = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                let timed = words.map {
                    SpokenWord(text: $0.text, start: start + clip.localTime(atSource: $0.start), end: start + clip.localTime(atSource: $0.end))
                }
                for line in SpeechTools.lines(timed) {
                    var text = TextOverlay(text: line.text, start: line.start, end: min(line.end, project.duration))
                    text.size = 0.06
                    text.hasOutline = true
                    text.animation = .pop
                    if let style { text.copyStyle(from: style) }
                    text.isCaption = true
                    if text.end > text.start { captions.append(text) }
                }
            }
            guard !captions.isEmpty else {
                model.notice = "No speech found. Check that the clips aren't muted and the language is right."
                return
            }
            model.edit {
                $0.texts.removeAll { $0.isCaption }
                $0.texts += captions
            }
            model.selection = .text(captions[0].id)
            model.seek(to: captions[0].settledTime)
            model.notice = "Added \(captions.count) captions. Read them through, since names and slang are often misheard."
        }
    }

    func styleAllCaptions(like text: TextOverlay) {
        edit { p in for i in p.texts.indices where p.texts[i].isCaption { p.texts[i].copyStyle(from: text) } }
    }

    func deleteAllCaptions() {
        selection = .none
        edit { $0.texts.removeAll { $0.isCaption } }
    }

    /// Safe to call from background work.
    var progressReporter: @Sendable (Double) -> Void {
        { [weak self] value in
            Task { @MainActor in
                if self?.busyProgress != nil { self?.busyProgress = min(max(value, 0), 1) }
            }
        }
    }
}
