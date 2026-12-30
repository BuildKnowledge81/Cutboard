import AVFoundation
import Combine
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum ExportQuality: Double, CaseIterable, Identifiable {
    case hd = 720, fullHD = 1080, ultraHD = 2160
    var id: Double { rawValue }
    var label: String {
        switch self {
        case .hd: return "720p"
        case .fullHD: return "1080p"
        case .ultraHD: return "4K"
        }
    }
}

enum ExportKind: String, CaseIterable, Identifiable {
    case video = "Video", sound = "Sound", gif = "GIF"
    var id: String { rawValue }
    static let longestGIF = 30.0
}

@MainActor
final class Exporter: ObservableObject {
    enum State {
        case idle, running
        case finished(URL)
        case failed(String)
    }
    @Published var state = State.idle
    @Published var progress = 0.0
    @Published var savedToPhotos = false
    @Published var saving = false
    /// Why saving to Photos didn't work. The finished file is still there.
    @Published var saveProblem: String?
    /// Something worth knowing about a finished export.
    @Published var remark: String?
    private var session: AVAssetExportSession?
    private var writing: Task<Void, Error>?
    private var cancelled = false
    private var leftApp = false

    func export(_ project: Project, kind: ExportKind = .video, quality: ExportQuality, fps: Int, hevc: Bool) async {
        state = .running
        progress = 0
        savedToPhotos = false
        saveProblem = nil
        remark = nil
        cancelled = false
        leftApp = false
        let watcher = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.leftApp = true }
        }
        defer { NotificationCenter.default.removeObserver(watcher) }
        do {
            if kind == .video {
                state = .finished(try await exportVideo(project, quality, fps, hevc))
            } else {
                Compositor.renewEngine()
                let built = try await CompositionBuilder().build(project, shortSide: 360, fps: fps)
                if cancelled { throw CancellationError() }
                if kind == .gif { try await exportGIF(built, project) } else { state = .finished(try await exportSound(built, project)) }
            }
        } catch is CancellationError {
            state = .idle
        } catch {
            state = .failed(leftApp ? "The export stopped because Cutboard was closed or the phone was locked. Keep it open and try again."
                                    : Self.explain(error))
        }
        session = nil
        writing = nil
    }

    private func exportVideo(_ project: Project, _ quality: ExportQuality, _ fps: Int, _ hevc: Bool) async throws -> URL {
        let size = project.renderSize(shortSide: quality.rawValue), url = Self.target(project, ext: "mp4")
        let mustHEVC = ExportPlan.needsHEVC(size)
        let needed = ExportPlan.bytes(size, fps: fps, hevc: hevc || mustHEVC, duration: project.duration)
        if let free = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free > 0, Double(free) < needed * 2 + 50_000_000 {
            throw EditorError.failed("There isn't enough free space. This video needs about \(Self.megabytes(needed * 2)).")
        }
        func write(hevc: Bool) async throws {
            let settings = VideoWriter.Settings(width: Int(size.width), height: Int(size.height), fps: fps, hevc: hevc,
                                                bitrate: ExportPlan.videoBitrate(size, fps: fps, hevc: hevc), duration: project.duration)
            // Nothing is reused between tries: new timeline, new drawing engine, new reader.
            Compositor.renewEngine()
            let built = try await CompositionBuilder().build(project, shortSide: quality.rawValue, fps: fps)
            if cancelled { throw CancellationError() }
            let job = Task.detached(priority: .userInitiated) { [weak self] in
                try await VideoWriter.write(built, to: url, settings) { value in
                    Task { @MainActor in self?.progress = value }
                }
            }
            writing = job
            try await job.value
        }
        do {
            do {
                try await write(hevc: hevc || mustHEVC)
            } catch is VideoWriter.Stalled where !cancelled && !leftApp {
                progress = 0
                try await write(hevc: hevc || mustHEVC)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Better a slightly bigger file than none at all.
            guard hevc, !mustHEVC, !cancelled, !leftApp else { throw error }
            progress = 0
            try await write(hevc: false)
            remark = "This phone couldn't make the smaller HEVC file, so it was saved in the standard format."
        }
        if mustHEVC, !hevc { remark = "This size only works in HEVC, so that's what was used." }
        return url
    }

    private func exportSound(_ built: BuiltTimeline, _ project: Project) async throws -> URL {
        guard !built.composition.tracks(withMediaType: .audio).isEmpty else { throw EditorError.failed("This project has no sound.") }
        guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw EditorError.failed("This phone can't export in that format.")
        }
        let url = Self.target(project, ext: "m4a")
        session.outputURL = url
        session.outputFileType = .m4a
        // Nothing about where, when or on what the footage was filmed goes along.
        session.metadata = []
        session.metadataItemFilter = .forSharing()
        session.audioMix = built.audioMix
        session.audioTimePitchAlgorithm = .spectral
        self.session = session
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.progress = Double(session.progress)
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        await session.export()
        ticker.cancel()
        switch session.status {
        case .completed: return url
        case .cancelled where cancelled: throw CancellationError()
        default: throw session.error ?? EditorError.failed("The export stopped unexpectedly.")
        }
    }

    /// Says what happened, with the code that helps track it down.
    private static func explain(_ error: Error) -> String {
        if error is EditorError { return error.localizedDescription }
        let e = error as NSError
        var code = "\(e.domain) \(e.code)"
        if let inner = e.userInfo[NSUnderlyingErrorKey] as? NSError { code += ", \(inner.domain) \(inner.code)" }
        return "\(e.localizedDescription)\n(\(code))"
    }

    static func megabytes(_ bytes: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private static func target(_ project: Project, ext: String) -> URL {
        let name = project.name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        // A folder of its own every time: Photos or the share sheet may still be reading the previous file.
        let files = FileManager.default, exports = files.temporaryDirectory.appending(path: "Exports", directoryHint: .isDirectory)
        for old in (try? files.contentsOfDirectory(at: exports, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            let made = (try? old.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if Date().timeIntervalSince(made) > 3600 { try? files.removeItem(at: old) }
        }
        let folder = exports.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "\(name.isEmpty ? "Cutboard" : name).\(ext)")
    }

    private func exportGIF(_ built: BuiltTimeline, _ project: Project) async throws {
        guard project.duration <= ExportKind.longestGIF else {
            throw EditorError.failed("GIFs can be up to 30 seconds. Longer ones get huge, so trim it or export a video.")
        }
        let url = Self.target(project, ext: "gif"), rate = 12.0, count = max(Int(project.duration * rate), 1)
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw EditorError.failed("Couldn't make the GIF.")
        }
        CGImageDestinationSetProperties(file, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for n in 0..<count {
            if cancelled { throw CancellationError() }
            let frame = try await generator.image(at: (Double(n) / rate).cmTime).image
            CGImageDestinationAddImage(file, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 1 / rate]] as CFDictionary)
            progress = Double(n + 1) / Double(count)
        }
        guard CGImageDestinationFinalize(file) else { throw EditorError.failed("Couldn't make the GIF.") }
        state = .finished(url)
    }

    func cancel() {
        cancelled = true
        writing?.cancel()
        session?.cancelExport()
    }

    func saveToPhotos(_ url: URL) async {
        guard !savedToPhotos, !saving else { return }
        saving = true
        saveProblem = nil
        do {
            try await PhotoSaver.save(url, isVideo: url.pathExtension != "gif")
            savedToPhotos = true
        } catch {
            saveProblem = error.localizedDescription
        }
        saving = false
    }

    /// The picture at one moment, as finished as it would be in the exported video.
    static func still(_ project: Project, at time: Double) async throws -> URL {
        let built = try await CompositionBuilder().build(project, shortSide: 1080, fps: 30)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: min(time, max(project.duration - 0.04, 0)).cmTime).image
        let url = target(project, ext: "png")
        guard let data = UIImage(cgImage: frame).pngData() else { throw EditorError.failed("Couldn't save this frame.") }
        try data.write(to: url)
        return url
    }
}
