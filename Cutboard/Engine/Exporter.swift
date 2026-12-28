import AVFoundation
import Combine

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

    func export(_ project: Project, quality: ExportQuality, fps: Int, hevc: Bool) async {
        state = .running
        progress = 0
        savedToPhotos = false
        do {
            let built = try await CompositionBuilder().build(project, shortSide: quality.rawValue, fps: fps)
            let preset = hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            guard let session = AVAssetExportSession(asset: built.composition, presetName: preset) else {
                throw EditorError.failed("This phone can't export in that format.")
            }
            let safeName = project.name.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.joined(separator: "-")
            let url = FileManager.default.temporaryDirectory
                .appending(path: "\(safeName.isEmpty ? "Cutboard" : safeName).mp4")
            try? FileManager.default.removeItem(at: url)
            session.outputURL = url
            session.outputFileType = .mp4
            session.videoComposition = built.videoComposition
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
        } catch {
            session = nil
            state = .failed(error.localizedDescription)
        }
    }

    func cancel() { session?.cancelExport() }

    func saveToPhotos(_ url: URL) async {
        do {
            try await PhotoSaver.save(url)
            savedToPhotos = true
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}
