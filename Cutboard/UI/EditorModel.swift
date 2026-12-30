import AVFoundation
import PhotosUI
import SwiftUI

enum Selection: Hashable {
    case none
    case clip(UUID)
    case blur(clip: UUID, blur: UUID)
    case text(UUID)
    case audio(UUID)
    case overlay(UUID)
    case zoom(clip: UUID, zoom: UUID)

    var isZoom: Bool { if case .zoom = self { return true } else { return false } }
}

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var project: Project
    @Published var selection = Selection.none {
        didSet { if selection.isZoom != oldValue.isZoom { refresh() } }
    }
    let playhead = Playhead()
    private(set) var time: Double {
        get { playhead.time }
        set { if playhead.time != newValue { playhead.time = newValue } }
    }
    @Published private(set) var isPlaying = false
    /// Message shown over the editor while something long runs.
    @Published var busy: String?
    @Published var busyProgress: Double?
    @Published var notice: String?
    @Published private(set) var isRecording = false
    @Published var found: TextFind?
    @Published var blurReport: BlurReport?
    @Published var backupFile: URL?
    var transcripts: [String: Transcript] = [:]

    let player = AVPlayer()
    private let builder = CompositionBuilder()
    private var undoStack: [Project] = []
    private var redoStack: [Project] = []
    private var needsRefresh = false
    private var previewReleased = false
    private var refreshing = false
    private var loadedStructure: [String]?
    private var saveTask: Task<Void, Never>?
    private var job: Task<Void, Never>?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var pendingSeek: Double?
    private var seekTolerance = 0.0
    private var seeking = false
    private var recorder: AVAudioRecorder?
    private var recordingStart = 0.0

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var duration: Double { project.duration }

    init(project: Project) {
        self.project = project
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying else { return }
                self.time = min(max(t.seconds, 0), self.duration)
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, item === self.player.currentItem else { return }
                self.isPlaying = false
                self.time = self.duration
            }
        }
        refresh()
    }

    /// Call when the editor closes.
    func close() {
        cancelJob()
        if isRecording { stopRecording() }
        pause()
        saveTask?.cancel()
        saveNow()
        NotificationCenter.default.post(name: .projectSaved, object: nil)
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    // MARK: Editing

    /// Records an undo step. Call once at the start of a continuous change such as a slider drag.
    func checkpoint() {
        if undoStack.last == project { return }
        undoStack.append(project)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    /// One discrete, undoable edit.
    func edit(_ change: (inout Project) -> Void) {
        checkpoint()
        apply(change)
    }

    /// Changes the project without its own undo step. `render: false` skips the preview while dragging.
    func apply(render: Bool = true, _ change: (inout Project) -> Void) {
        var copy = project
        change(&copy)
        project = copy
        changed(render: render)
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(project)
        project = last
        restored()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        project = next
        restored()
    }

    private func restored() {
        if !selectionExists { selection = .none }
        changed(render: true)
    }

    private var selectionExists: Bool {
        switch selection {
        case .none: return true
        case .clip(let id): return project.clipIndex(id: id) != nil
        case .blur(let c, let b): return project.clips.first { $0.id == c }?.blurs.contains { $0.id == b } ?? false
        case .text(let id): return project.texts.contains { $0.id == id }
        case .audio(let id): return project.audio.contains { $0.id == id }
        case .overlay(let id): return project.overlays.contains { $0.id == id }
        case .zoom(let c, let z): return project.clips.first { $0.id == c }?.zooms.contains { $0.id == z } ?? false
        }
    }

    private func changed(render: Bool) {
        project.modified = Date()
        if time > duration { time = duration }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled { self?.saveNow() }
        }
        if render { refresh() }
    }

    private func saveNow() {
        do { try MediaStore.save(project) } catch { notice = "Couldn't save: \(error.localizedDescription)" }
    }

    // MARK: Preview

    /// Rebuilds the preview. Calls made while one is running collapse into a single follow-up.
    func refresh() {
        needsRefresh = true
        guard !refreshing, !previewReleased else { return }
        refreshing = true
        Task {
            while needsRefresh, !previewReleased {
                needsRefresh = false
                await rebuild()
            }
            refreshing = false
        }
    }

    /// Gives the phone's video hardware to the export, instead of sharing it with the preview.
    func releasePreview() {
        pause()
        previewReleased = true
        player.replaceCurrentItem(with: nil)
        loadedStructure = nil
        seeking = false
        pendingSeek = nil
    }

    func restorePreview() {
        guard previewReleased else { return }
        previewReleased = false
        refresh()
    }

    private func rebuild() async {
        var snapshot = project
        // Placing the zoom box needs the whole picture; playing shows the real thing.
        if !isPlaying, let (i, _) = selectedZoom { snapshot.clips[i].zooms = [] }
        guard !snapshot.clips.isEmpty else {
            pause()
            player.replaceCurrentItem(with: nil)
            loadedStructure = nil
            return
        }
        do {
            let built = try await builder.build(snapshot, shortSide: 720, fps: 30)
            if previewReleased { return }
            if let item = player.currentItem, loadedStructure == snapshot.structure {
                item.videoComposition = built.videoComposition
                item.audioMix = built.audioMix
            } else {
                let item = AVPlayerItem(asset: built.composition)
                item.videoComposition = built.videoComposition
                item.audioMix = built.audioMix
                item.audioTimePitchAlgorithm = .spectral
                let resume = isPlaying
                player.replaceCurrentItem(with: item)
                loadedStructure = snapshot.structure
                seeking = false
                pendingSeek = nil
                if resume { player.play() }
            }
            if !isPlaying { seek(to: time) } else if player.currentTime().seconds == 0 { seek(to: time) }
        } catch {
            notice = error.localizedDescription
        }
    }

    /// Quick, slightly loose seek for while the finger is moving. Follow up with `seek`.
    func scrub(to t: Double) {
        time = min(max(t, 0), duration)
        pendingSeek = min(time, max(duration - 0.02, 0))
        seekTolerance = 0.08
        runSeek()
    }

    func seek(to t: Double) {
        seekTolerance = 0
        let target = min(max(t, 0), duration)
        time = target
        // Showing exactly the end would be past the last frame.
        pendingSeek = min(target, max(duration - 0.02, 0))
        runSeek()
    }

    private func runSeek() {
        guard !seeking, let target = pendingSeek, let item = player.currentItem else { return }
        pendingSeek = nil
        seeking = true
        item.seek(to: target.cmTime, toleranceBefore: seekTolerance.cmTime, toleranceAfter: seekTolerance.cmTime) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, item === self.player.currentItem else { return }
                self.seeking = false
                self.runSeek()
            }
        }
    }

    func togglePlay() {
        if isPlaying { pause(); return }
        guard player.currentItem != nil else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if time >= duration - 0.05 { seek(to: 0) }
        isPlaying = true
        player.play()
        if selection.isZoom { refresh() }
    }

    func pause() {
        if isPlaying {
            isPlaying = false
            if selection.isZoom { refresh() }
        }
        player.pause()
    }

    // MARK: Lookup

    var selectedClipIndex: Int? {
        switch selection {
        case .clip(let id), .blur(let id, _), .zoom(let id, _): return project.clipIndex(id: id)
        default: return nil
        }
    }

    /// The selected clip, or else the one under the playhead.
    var targetClipIndex: Int? { selectedClipIndex ?? project.clipIndex(at: time) }

    var selectedBlur: (clip: Int, blur: Int)? {
        guard case .blur(let c, let b) = selection, let i = project.clipIndex(id: c),
              let j = project.clips[i].blurs.firstIndex(where: { $0.id == b }) else { return nil }
        return (i, j)
    }

    var selectedTextIndex: Int? {
        guard case .text(let id) = selection else { return nil }
        return project.texts.firstIndex { $0.id == id }
    }

    var selectedAudioIndex: Int? {
        guard case .audio(let id) = selection else { return nil }
        return project.audio.firstIndex { $0.id == id }
    }

    /// Moves the playhead into clip `i` if it isn't there already.
    func enter(clip i: Int) {
        let span = project.spans[i]
        if time < span.start || time >= span.end { seek(to: span.start + span.overlapIn) }
    }

    // MARK: Clips

    func importItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        run("Adding media…") { model in
            let id = model.project.id
            var added: [Clip] = [], failures = 0
            for (n, item) in items.enumerated() {
                model.busyProgress = Double(n) / Double(items.count)
                try Task.checkCancellation()
                do { added.append(try await MediaStore.importItem(item, into: id)) } catch { failures += 1 }
            }
            if !added.isEmpty { model.edit { $0.clips += added } }
            if failures > 0 { model.notice = "\(failures) of \(items.count) items couldn't be added." }
        }
    }

    func split() {
        guard let i = project.clipIndex(at: time) else { return }
        var copy = project
        guard let right = copy.split(clip: i, at: time) else {
            notice = "Move the playhead away from the edge of the clip to split it."
            return
        }
        edit { $0 = copy }
        selection = .clip(right)
    }

    func deleteSelection() {
        let target = selection
        selection = .none
        edit { p in
            switch target {
            case .none: break
            case .clip(let id): p.clips.removeAll { $0.id == id }
            case .blur(let c, let b):
                if let i = p.clipIndex(id: c) { p.clips[i].blurs.removeAll { $0.id == b } }
            case .text(let id): p.texts.removeAll { $0.id == id }
            case .audio(let id): p.audio.removeAll { $0.id == id }
            case .overlay(let id): p.overlays.removeAll { $0.id == id }
            case .zoom(let c, let z):
                if let i = p.clipIndex(id: c) { p.clips[i].zooms.removeAll { $0.id == z } }
            }
        }
    }

    func moveClip(_ id: UUID, to index: Int) {
        guard let from = project.clipIndex(id: id), from != index else { return }
        edit { $0.moveClip(from: from, to: index) }
        selection = .clip(id)
    }

    func resetPosition(ofClip i: Int) {
        edit {
            $0.clips[i].zoom = 1
            $0.clips[i].offsetX = 0
            $0.clips[i].offsetY = 0
        }
    }

    func duplicateClip() {
        guard let i = targetClipIndex else { return }
        let copy = project.clips[i].duplicated()
        edit { $0.clips.insert(copy, at: i + 1) }
        selection = .clip(copy.id)
    }

    func freezeFrame() {
        guard let i = targetClipIndex else { return }
        enter(clip: i)
        pause()
        let clip = project.clips[i], at = time, id = project.id
        let source = project.sourceTime(clip: i, at: at)
        run("Freezing frame…") { model in
            let frame = try await Tracker.frame(url: MediaStore.url(clip.fileName, in: id), at: source)
            let still = try await MediaStore.stillClip(from: UIImage(cgImage: frame), in: id)
            guard let index = model.project.clipIndex(id: clip.id) else { return }
            var added: UUID?
            model.edit {
                added = $0.insertFreeze(clip: index, at: at, fileName: still.fileName, stillDuration: still.sourceDuration)
            }
            if let added { model.selection = .clip(added) }
        }
    }

    // MARK: Blur

    /// Adds a blur in the middle of the visible picture, from the playhead to the end of the clip.
    func addBlur() {
        guard let i = targetClipIndex else { return }
        enter(clip: i)
        pause()
        let clip = project.clips[i], place = project.placement(of: clip, at: project.sourceTime(clip: i, at: time))
        let ratio = project.canvasRatio
        let side = 0.35
        let box = NRect(x: 0.5 - side / 2 * min(1, 1 / ratio), y: 0.5 - side / 2 * min(1, ratio),
                        w: side * min(1, 1 / ratio), h: side * min(1, ratio))
        let start = project.sourceTime(clip: i, at: time)
        // Near the very end there is no room left, so cover the whole clip instead.
        let begin = clip.trimEnd - start < 0.2 ? clip.trimStart : start
        let blur = BlurRegion(start: begin, end: clip.trimEnd,
                              keyframes: [BlurKeyframe(time: begin, rect: place.toSource(box).clamped())])
        edit { $0.clips[i].blurs.append(blur) }
        selection = .blur(clip: clip.id, blur: blur.id)
    }

    func updateBlur(undoable: Bool = true, _ change: (inout BlurRegion) -> Void) {
        guard let (i, j) = selectedBlur else { return }
        if undoable { checkpoint() }
        apply { change(&$0.clips[i].blurs[j]) }
    }

    /// Follows whatever is inside the selected box from the playhead to the end of the blur.
    func followSelectedBlur() {
        guard let (i, j) = selectedBlur else { return }
        pause()
        let clip = project.clips[i], blur = clip.blurs[j]
        let s = project.sourceTime(clip: i, at: time)
        guard blur.isActive(at: s) else {
            notice = "Move the playhead inside the blur first."
            return
        }
        let end = min(blur.end, clip.trimEnd)
        let url = MediaStore.url(clip.fileName, in: project.id)
        run("Following…") { model in
            let result = try await model.background {
                try await Tracker.track(url: url, from: s, to: end, rect: blur.rect(at: s), progress: $0)
            }
            model.edit { p in
                guard let a = p.clipIndex(id: clip.id),
                      let b = p.clips[a].blurs.firstIndex(where: { $0.id == blur.id }) else { return }
                p.clips[a].blurs[b].applyTracking(result.keyframes, from: s)
            }
            if let lost = result.lostAt, let a = model.project.clipIndex(id: clip.id) {
                let at = model.project.spans[a].start + model.project.clips[a].localTime(atSource: lost)
                model.seek(to: at)
                model.notice = "Lost it at \(timecode(at)). Move the box back over it and tap Follow again."
            }
        }
    }

    /// Finds every face in the current frame and follows each to the end of the clip.
    func blurFaces() {
        guard let i = targetClipIndex else { return }
        enter(clip: i)
        pause()
        let clip = project.clips[i]
        let s = project.sourceTime(clip: i, at: time)
        let url = MediaStore.url(clip.fileName, in: project.id)
        run("Looking for faces…") { model in
            let faces = try await Task.detached { try await Tracker.faces(url: url, at: s) }.value
            guard !faces.isEmpty else {
                model.notice = "No faces found in this frame. Try another moment, or add a blur by hand."
                return
            }
            try await model.follow(faces, named: "face", clip: clip, at: s)
        }
    }

    // MARK: Text and sound

    func addText() {
        guard duration > 0 else { return }
        let start = min(time, max(duration - 1, 0))
        let text = TextOverlay(start: start, end: min(start + 3, duration))
        pause()
        edit { $0.texts.append(text) }
        selection = .text(text.id)
        seek(to: text.settledTime)
    }

    func importAudio(_ url: URL) {
        let start = time
        run("Adding sound…") { model in
            var item = try await MediaStore.importAudio(from: url, into: model.project.id)
            item.start = start
            if model.duration > start { item.length = min(item.length, model.duration - start) }
            model.edit { $0.audio.append(item) }
            model.selection = .audio(item.id)
        }
    }

    func toggleRecording() {
        if isRecording { stopRecording() } else { Task { await startRecording() } }
    }

    private func startRecording() async {
        guard duration > 0 else { return }
        guard await AVAudioApplication.requestRecordPermission() else {
            notice = "Allow the microphone in Settings to record a voiceover."
            return
        }
        do {
            pause()
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try audio.setActive(true)
            let recorder = try AVAudioRecorder(url: MediaStore.newURL(ext: "m4a", in: project.id), settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
            ])
            if time >= duration - 0.05 { seek(to: 0) }
            guard recorder.record() else { throw EditorError.failed("The microphone didn't start.") }
            self.recorder = recorder
            recordingStart = time
            isRecording = true
            // Picture only: playing sound would leak into the recording.
            player.isMuted = true
            isPlaying = true
            player.play()
        } catch {
            notice = error.localizedDescription
        }
    }

    private func stopRecording() {
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        isRecording = false
        player.isMuted = false
        pause()
        let start = recordingStart, url = recorder.url
        run("Saving voiceover…") { model in
            var item = try await MediaStore.audioItem(for: url, title: "Voiceover")
            item.start = start
            item.volume = 1
            model.edit { $0.audio.append(item) }
            model.selection = .audio(item.id)
        }
    }

    // MARK: Long jobs

    func run(_ title: String, _ work: @escaping @MainActor (EditorModel) async throws -> Void) {
        guard busy == nil else { return }
        busy = title
        busyProgress = nil
        job = Task {
            do { try await work(self) } catch is CancellationError {} catch { notice = error.localizedDescription }
            busy = nil
            busyProgress = nil
            job = nil
        }
    }

    func cancelJob() { job?.cancel() }
}
