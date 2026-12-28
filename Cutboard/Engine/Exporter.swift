import AVFoundation
import Combine
import ImageIO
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
    private var session: AVAssetExportSession?
    private var cancelled = false

    func export(_ project: Project, kind: ExportKind = .video, quality: ExportQuality, fps: Int, hevc: Bool) async {
        state = .running
        progress = 0
        savedToPhotos = false
        do {
            let built = try await CompositionBuilder().build(project, shortSide: kind == .gif ? 360 : quality.rawValue, fps: fps)
            if kind == .gif {
                try await exportGIF(built, project)
                return
            }
            if kind == .sound, built.composition.tracks(withMediaType: .audio).isEmpty {
                throw EditorError.failed("This project has no sound.")
            }
            let preset = kind == .sound ? AVAssetExportPresetAppleM4A
                : hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            guard let session = AVAssetExportSession(asset: built.composition, presetName: preset) else {
                throw EditorError.failed("This phone can't export in that format.")
            }
            let url = Self.target(project, ext: kind == .sound ? "m4a" : "mp4")
            session.outputURL = url
            session.outputFileType = kind == .sound ? .m4a : .mp4
            if kind == .video { session.videoComposition = built.videoComposition }
            // Nothing about where, when or on what the footage was filmed goes along.
            session.metadata = []
            session.metadataItemFilter = .forSharing()
            session.audioMix = built.audioMix
            session.audioTimePitchAlgorithm = .spectral
            session.shouldOptimizeForNetworkUse = true
            self.session = session

            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.progress = Double(session.progress)
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
            await session.export()
            ticker.cancel()
            self.session = nil

            switch session.status {
            case .completed: state = .finished(url)
            case .cancelled: state = .idle
            default: throw session.error ?? EditorError.failed("The export stopped unexpectedly.")
            }
        } catch is CancellationError {
            state = .idle
        } catch {
            session = nil
            state = .failed(error.localizedDescription)
        }
    }

    private static func target(_ project: Project, ext: String) -> URL {
        let name = project.name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name.isEmpty ? "Cutboard" : name).\(ext)")
        try? FileManager.default.removeItem(at: url)
        return url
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
        cancelled = false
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
        session?.cancelExport()
    }

    func saveToPhotos(_ url: URL) async {
        do {
            try await PhotoSaver.save(url, isVideo: url.pathExtension != "gif")
            savedToPhotos = true
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}
