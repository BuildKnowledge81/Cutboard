import SwiftUI

struct FoundText: Identifiable, Sendable {
    let id = UUID()
    var text: String
    var rect: NRect
    var isPlate: Bool { TextFinder.looksLikePlate(text) }
}

/// Writing found in one frame, waiting for a choice of what to hide.
struct TextFind: Identifiable {
    let id = UUID()
    var clip: Clip
    var time: Double
    var items: [FoundText]
}

struct Transcript {
    var from: Double
    var to: Double
    var words: [SpokenWord]
}

extension EditorModel {
    /// Runs heavy work off the main thread with its progress shown, and stops it on cancel.
    func background<T: Sendable>(_ work: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> T) async throws -> T {
        busyProgress = 0
        let report = progressReporter
        let task = Task.detached(priority: .userInitiated) { try await work(report) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    // MARK: Zoom

    var selectedZoom: (clip: Int, zoom: Int)? {
        guard case .zoom(let c, let z) = selection, let i = project.clipIndex(id: c),
              let j = project.clips[i].zooms.firstIndex(where: { $0.id == z }) else { return nil }
        return (i, j)
    }

    /// Zooms into the middle for three seconds from the playhead; the box then says where.
    func addZoom() {
        guard let i = targetClipIndex else { return }
        enter(clip: i)
        pause()
        let clip = project.clips[i], s = project.sourceTime(clip: i, at: time)
        let length = min(3 * clip.rate(atSource: s), clip.trimEnd - clip.trimStart)
        let start = min(s, clip.trimEnd - length)
        guard !clip.zooms.contains(where: { $0.start < start + length && $0.end > start }) else {
            notice = "There's already a zoom here. Tap its blue bar to change it."
            return
        }
        let box = project.placement(of: clip, at: s).toSource(NRect(x: 0.25, y: 0.25, w: 0.5, h: 0.5))
        let zoom = ZoomMoment(start: start, end: start + length, rect: box)
        edit { $0.clips[i].zooms.append(zoom) }
        selection = .zoom(clip: clip.id, zoom: zoom.id)
    }

    func updateZoom(undoable: Bool = true, _ change: (inout ZoomMoment) -> Void) {
        guard let (i, j) = selectedZoom else { return }
        if undoable { checkpoint() }
        apply { change(&$0.clips[i].zooms[j]) }
    }

    // MARK: Shake

    func toggleSteady() {
        guard let i = selectedClipIndex else { return }
        let clip = project.clips[i], url = MediaStore.url(clip.fileName, in: project.id)
        guard clip.steady == nil else {
            edit { $0.clips[i].steady = nil }
            return
        }
        pause()
        run("Measuring shake…") { model in
            let steady = try await model.background { try await Steadier.analyze(url, from: clip.trimStart, to: clip.trimEnd, progress: $0) }
            guard let steady, steady.margin > 0.001 else {
                model.notice = "This clip is already steady."
                return
            }
            model.edit { if let i = $0.clipIndex(id: clip.id) { $0.clips[i].steady = steady } }
        }
    }

    // MARK: Color

    func matchColors() {
        guard let i = selectedClipIndex, i > 0 else { return }
        let clip = project.clips[i], before = project.clips[i - 1], id = project.id
        run("Matching colors…") { model in
            let adjustments = try await model.background { _ in
                let picture = try await Tracker.frame(url: MediaStore.url(clip.fileName, in: id), at: (clip.trimStart + clip.trimEnd) / 2)
                let reference = try await Tracker.frame(url: MediaStore.url(before.fileName, in: id), at: (before.trimStart + before.trimEnd) / 2)
                return ColorMatcher.match(picture, clip, to: reference, before)
            }
            model.edit { if let i = $0.clipIndex(id: clip.id) { $0.clips[i].adjustments = adjustments } }
        }
    }

    func copyLookToAll() {
        guard let i = selectedClipIndex else { return }
        let look = project.clips[i]
        edit { p in
            for j in p.clips.indices {
                p.clips[j].copyLook(from: look)
            }
        }
        notice = "All clips now use this clip's filter, color and effect."
    }

    // MARK: Sound

    /// File name of the cleaned copy, making it if needed. Nil when there's no sound to clean.
    private func cleaned(_ name: String) async throws -> String? {
        let result = "\((name as NSString).deletingPathExtension)-clean.m4a", id = project.id
        let target = MediaStore.url(result, in: id)
        if FileManager.default.fileExists(atPath: target.path) { return result }
        let made = try await background { try await SoundFile.clean(MediaStore.url(name, in: id), to: target, progress: $0) }
        return made ? result : nil
    }

    func toggleCleanSound() {
        guard let i = selectedClipIndex else { return }
        let clip = project.clips[i]
        if clip.cleanSound != nil, clip.voice == nil {
            edit { $0.clips[i].cleanSound = nil }
            return
        }
        run("Cleaning up sound…") { model in
            let file = clip.cleanSound == nil ? try await model.cleaned(clip.fileName) : nil
            guard file != nil || clip.cleanSound != nil else {
                model.notice = "This clip has no sound."
                return
            }
            let voice = try await model.voiced(file ?? clip.fileName, clip.voice)
            model.edit {
                guard let i = $0.clipIndex(id: clip.id) else { return }
                $0.clips[i].cleanSound = file
                $0.clips[i].voiceSound = voice
            }
        }
    }

    func toggleCleanAudio() {
        guard let i = selectedAudioIndex else { return }
        let item = project.audio[i]
        if let original = item.originalFile {
            edit {
                $0.audio[i].fileName = original
                $0.audio[i].originalFile = nil
            }
            return
        }
        run("Cleaning up sound…") { model in
            guard let file = try await model.cleaned(item.fileName) else { return }
            model.edit { $0.useClean(file, for: item.id) }
        }
    }

    /// Cleans every voice, and lowers music while someone talks.
    func cleanEverything() {
        let project = self.project
        run("Cleaning up sound…") { model in
            var clips: [UUID: String] = [:], changed: [UUID: String] = [:], voices: [UUID: String] = [:]
            for clip in project.clips where !clip.isStill && clip.volume > 0 && clip.cleanSound == nil {
                clips[clip.id] = try await model.cleaned(clip.fileName)
                if let file = clips[clip.id] { changed[clip.id] = try await model.voiced(file, clip.voice) }
            }
            for item in project.audio where item.isVoice && item.originalFile == nil {
                voices[item.id] = try await model.cleaned(item.fileName)
            }
            let music = project.audio.filter { !$0.isVoice && $0.ducks != true }.map(\.id)
            guard !clips.isEmpty || !voices.isEmpty || !music.isEmpty else {
                model.notice = "There's nothing left to clean up."
                return
            }
            model.edit { p in
                for (id, file) in clips { if let i = p.clipIndex(id: id) { p.clips[i].cleanSound = file } }
                for (id, file) in changed { if let i = p.clipIndex(id: id) { p.clips[i].voiceSound = file } }
                for (id, file) in voices { p.useClean(file, for: id) }
                for i in p.audio.indices where music.contains(p.audio[i].id) { p.audio[i].ducks = true }
            }
            model.notice = "Background noise is reduced and voices are evened out."
                + (music.isEmpty ? "" : " Music gets quieter while someone talks.") + " Undo brings the original sound back."
        }
    }

    func snapToBeat() {
        guard let i = selectedAudioIndex else { return }
        guard project.clips.count > 1 else {
            notice = "Add or split clips first, so there are cuts to move."
            return
        }
        let item = project.audio[i], url = MediaStore.url(item.fileName, in: project.id)
        run("Finding the beat…") { model in
            let beats = try await model.background { _ in
                BeatFinder.beats(try await Listener.levels(url, from: item.trimStart, to: item.trimStart + item.length, step: 0.01), step: 0.01)
            }
            guard let beats else {
                model.notice = "Couldn't find a clear beat in this sound."
                return
            }
            var copy = model.project
            let moved = copy.snapCuts(to: beats.map { $0 + item.start })
            guard moved > 0 else {
                model.notice = "The cuts are already on the beat, or the clips have no spare footage to move them."
                return
            }
            model.edit { $0 = copy }
            model.notice = "Moved \(moved) cut\(moved == 1 ? "" : "s") onto the beat."
        }
    }

    // MARK: Text in the picture

    func findText() {
        guard let i = targetClipIndex else { return }
        enter(clip: i)
        pause()
        let clip = project.clips[i], s = project.sourceTime(clip: i, at: time)
        let url = MediaStore.url(clip.fileName, in: project.id)
        run("Looking for text…") { model in
            let items = try await model.background { _ in try await Tracker.text(url: url, at: s) }
            guard !items.isEmpty else {
                model.notice = "No readable text or plates in this frame. Try a moment where it's closer, or blur the area by hand."
                return
            }
            model.found = TextFind(clip: clip, time: s, items: items.sorted { $0.isPlate && !$1.isPlate })
        }
    }

    func hide(_ items: [FoundText], from find: TextFind) {
        run("Following…") { model in
            try await model.follow(items.map(\.rect), named: "area", clip: find.clip, at: find.time) {
                $0.shape = .rectangle
                $0.strength = 0.9
                $0.margin = 0.25
            }
        }
    }

    /// Adds a blur over each box and keeps it there until the end of the clip.
    func follow(_ boxes: [NRect], named noun: String, clip: Clip, at s: Double, style: (inout BlurRegion) -> Void = { _ in }) async throws {
        let url = MediaStore.url(clip.fileName, in: project.id)
        var blurs: [BlurRegion] = [], lost = 0
        for (n, box) in boxes.enumerated() {
            busy = "Following \(noun) \(n + 1) of \(boxes.count)…"
            var keyframes = [BlurKeyframe(time: s, rect: box)]
            if !clip.isStill, clip.trimEnd - s > 0.1 {
                let result = try await background {
                    try await Tracker.track(url: url, from: s, to: clip.trimEnd, rect: box, progress: $0)
                }
                keyframes = result.keyframes
                if result.lostAt != nil { lost += 1 }
            }
            var blur = BlurRegion(start: s, end: clip.trimEnd, keyframes: keyframes)
            style(&blur)
            blurs.append(blur)
        }
        guard let first = blurs.first else { return }
        edit { p in if let a = p.clipIndex(id: clip.id) { p.clips[a].blurs += blurs } }
        selection = .blur(clip: clip.id, blur: first.id)
        notice = lost == 0
            ? "Blurred \(blurs.count) \(noun)(s) from here to the end of the clip. Play it through to check."
            : "\(lost) of \(blurs.count) \(noun)(s) went out of sight partway. Play it through and fix those spots."
    }

    // MARK: Speech

    /// Words in every clip that has sound, remembered so asking again is instant.
    func transcribe(locale: Locale) async throws -> [UUID: [SpokenWord]] {
        guard await Listener.requestPermission() else {
            throw EditorError.failed("Allow speech recognition in Settings first. Your sound never leaves this phone.")
        }
        var result: [UUID: [SpokenWord]] = [:]
        let clips = project.clips, id = project.id
        for (i, clip) in clips.enumerated() where !clip.isStill && clip.volume > 0 {
            let key = "\(clip.fileName)|\(locale.identifier)"
            if let known = transcripts[key], known.from <= clip.trimStart + 0.01, known.to >= clip.trimEnd - 0.01 {} else {
                busy = "Listening… clip \(i + 1) of \(clips.count)"
                let url = MediaStore.url(clip.fileName, in: id)
                let words = try await background {
                    try await Listener.words(url, from: clip.trimStart, to: clip.trimEnd, locale: locale, progress: $0)
                }
                transcripts[key] = Transcript(from: clip.trimStart, to: clip.trimEnd, words: words)
            }
            result[clip.id] = transcripts[key]?.words.filter {
                let middle = ($0.start + $0.end) / 2
                return middle >= clip.trimStart && middle < clip.trimEnd
            }
        }
        return result
    }

    func loadTranscript(locale: Locale, done: @escaping @MainActor (Result<[UUID: [SpokenWord]], Error>) -> Void) {
        pause()
        run("Listening…") { model in
            do { done(.success(try await model.transcribe(locale: locale))) } catch { done(.failure(error)) }
        }
    }

    /// Cuts the chosen words, given by clip and position, out of the video.
    func cutWords(_ removed: [UUID: Set<Int>], of words: [UUID: [SpokenWord]]) {
        var plan: [UUID: [ClosedRange<Double>]] = [:]
        for clip in project.clips {
            guard let gone = removed[clip.id], !gone.isEmpty, let all = words[clip.id] else { continue }
            plan[clip.id] = SpeechTools.kept(all, removing: gone, in: clip.trimStart...clip.trimEnd)
        }
        guard !plan.isEmpty else { return }
        selection = .none
        edit { $0.cut(keeping: plan) }
        seek(to: time)
    }

    // MARK: Text style

    private static let styleKey = "savedTextStyle"
    var savedTextStyle: TextOverlay? {
        UserDefaults.standard.data(forKey: Self.styleKey).flatMap { try? JSONDecoder().decode(TextOverlay.self, from: $0) }
    }
    func saveTextStyle(_ text: TextOverlay) {
        UserDefaults.standard.set(try? JSONEncoder().encode(text), forKey: Self.styleKey)
        notice = "Style saved. Use it on any text, in any project."
    }

    // MARK: Backup

    func backUp() {
        pause()
        let project = self.project
        run("Making a backup…") { model in
            model.backupFile = try await model.background { try await MediaStore.backup(project, progress: $0) }
        }
    }
}

extension AudioItem {
    /// Recorded or detached speech, as opposed to music.
    var isVoice: Bool { title == "Voiceover" || title == "Clip sound" }
}

extension Project {
    mutating func useClean(_ file: String, for id: UUID) {
        guard let i = audio.firstIndex(where: { $0.id == id }), audio[i].originalFile == nil else { return }
        audio[i].originalFile = audio[i].fileName
        audio[i].fileName = file
    }
}
