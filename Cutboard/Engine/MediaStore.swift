import AVFoundation
import CoreImage
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum EditorError: LocalizedError {
    case unreadable(String)
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .unreadable(let name): return "Couldn't read \(name)."
        case .failed(let message): return message
        }
    }
}

extension Notification.Name {
    static let projectSaved = Notification.Name("cutboard.projectSaved")
}

/// Files on disk: Documents/Projects/<id>/project.json plus a media folder next to it.
enum MediaStore {
    static var root: URL { URL.documentsDirectory.appending(path: "Projects", directoryHint: .isDirectory) }

    static func folder(_ project: UUID) -> URL {
        root.appending(path: project.uuidString, directoryHint: .isDirectory)
    }
    static func mediaFolder(_ project: UUID) -> URL {
        folder(project).appending(path: "media", directoryHint: .isDirectory)
    }
    static func url(_ fileName: String, in project: UUID) -> URL {
        mediaFolder(project).appending(path: fileName)
    }

    static func save(_ project: Project) throws {
        try FileManager.default.createDirectory(at: mediaFolder(project.id), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(project)
        try data.write(to: folder(project.id).appending(path: "project.json"), options: .atomic)
    }

    static func load(_ id: UUID) -> Project? {
        guard let data = try? Data(contentsOf: folder(id).appending(path: "project.json")) else { return nil }
        return try? JSONDecoder().decode(Project.self, from: data)
    }

    static func loadAll() -> [Project] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { UUID(uuidString: $0.lastPathComponent).flatMap(load) }
        .sorted { $0.modified > $1.modified }
    }

    static func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    static func newURL(ext: String, in project: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: mediaFolder(project), withIntermediateDirectories: true)
        return url("\(UUID().uuidString).\(ext)", in: project)
    }

    // MARK: Backup

    /// Everything the project uses in one temporary file, ready to be moved to Files.
    static func backup(_ project: Project, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let name = project.name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        let target = FileManager.default.temporaryDirectory.appending(path: "\(name.isEmpty ? "Project" : name).\(Backup.fileExtension)")
        let media = project.mediaFiles.sorted().map { url($0, in: project.id) }
        do {
            try Backup.write(project: JSONEncoder().encode(project), media: media, to: target, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        return target
    }

    /// Always comes back as a new project, so it can't overwrite one that's still here.
    static func restore(_ file: URL) async throws -> Project {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let id = UUID()
        do {
            let data = try Backup.read(file, mediaInto: mediaFolder(id))
            guard var project = try? JSONDecoder().decode(Project.self, from: data) else {
                throw EditorError.failed("This backup was made by a newer version of Cutboard.")
            }
            project.id = id
            project.modified = Date()
            guard project.mediaFiles.allSatisfy({ FileManager.default.fileExists(atPath: url($0, in: id).path) }) else {
                throw Backup.Problem.damaged
            }
            try save(project)
            return project
        } catch {
            delete(id)
            throw error
        }
    }

    // MARK: Import

    static func importItem(_ item: PhotosPickerItem, into project: UUID) async throws -> Clip {
        let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
        if isVideo {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                throw EditorError.unreadable("that video")
            }
            let ext = movie.url.pathExtension.isEmpty ? "mov" : movie.url.pathExtension
            let target = try newURL(ext: ext, in: project)
            try FileManager.default.moveItem(at: movie.url, to: target)
            return try await clip(for: target)
        }
        guard let data = try await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
            throw EditorError.unreadable("that photo")
        }
        return try await stillClip(from: image, in: project)
    }

    static func importOverlay(_ item: PhotosPickerItem, into project: UUID) async throws -> OverlayItem {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            let c = try await importItem(item, into: project)
            return OverlayItem(fileName: c.fileName, isStill: false, sourceDuration: c.sourceDuration,
                               sourceWidth: c.sourceWidth, sourceHeight: c.sourceHeight, start: 0, length: c.sourceDuration)
        }
        guard let data = try await item.loadTransferable(type: Data.self),
              let image = CIImage(data: data, options: [.applyOrientationProperty: true]), !image.extent.isInfinite else {
            throw EditorError.unreadable("that photo")
        }
        let url = try newURL(ext: item.supportedContentTypes.first?.preferredFilenameExtension ?? "img", in: project)
        try data.write(to: url)
        return OverlayItem(fileName: url.lastPathComponent, isStill: true, sourceDuration: 0,
                           sourceWidth: image.extent.width, sourceHeight: image.extent.height, start: 0, length: 4)
    }

    static func clip(for url: URL, isStill: Bool = false) async throws -> Clip {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw EditorError.unreadable("that video")
        }
        let (size, transform, range) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
        let upright = CGRect(origin: .zero, size: size).applying(transform)
        return Clip(fileName: url.lastPathComponent, sourceDuration: range.end.seconds,
                    sourceWidth: abs(upright.width), sourceHeight: abs(upright.height), isStill: isStill)
    }

    /// Photos and freeze frames become a short video file, so every clip goes through one pipeline.
    static let stillDuration = 60.0

    static func stillClip(from image: UIImage, in project: UUID) async throws -> Clip {
        let url = try newURL(ext: "mov", in: project)
        try await StillWriter.write(image, duration: stillDuration, to: url)
        return try await clip(for: url, isStill: true)
    }

    static func importAudio(from picked: URL, into project: UUID) async throws -> AudioItem {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let target = try newURL(ext: picked.pathExtension, in: project)
        try FileManager.default.copyItem(at: picked, to: target)
        return try await audioItem(for: target, title: picked.deletingPathExtension().lastPathComponent)
    }

    static func audioItem(for url: URL, title: String) async throws -> AudioItem {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw EditorError.unreadable(title)
        }
        let length = try await track.load(.timeRange).duration.seconds
        return AudioItem(fileName: url.lastPathComponent, title: title, sourceDuration: length, start: 0, length: length)
    }
}

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            // The received file disappears when this closure returns.
            let copy = FileManager.default.temporaryDirectory
                .appending(path: "\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

enum StillWriter {
    static func write(_ image: UIImage, duration: Double, to url: URL) async throws {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let shrink = min(1, 2160 / max(pixels.width, pixels.height, 1))
        let width = max(2, Int(pixels.width * shrink / 2) * 2)
        let height = max(2, Int(pixels.height * shrink / 2) * 2)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? EditorError.failed("Couldn't prepare the photo.") }
        writer.startSession(atSourceTime: .zero)

        guard let pool = adaptor.pixelBufferPool else { throw EditorError.failed("Couldn't prepare the photo.") }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { throw EditorError.failed("Couldn't prepare the photo.") }
        draw(image, into: buffer, width: width, height: height)

        // One frame a second keeps the file tiny and splitting it cheap.
        for second in 0..<Int(duration) {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? EditorError.failed("Couldn't prepare the photo.") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? EditorError.failed("Couldn't prepare the photo.") }
    }

    private static func draw(_ image: UIImage, into buffer: CVPixelBuffer, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // UIKit drawing honours the photo's orientation; it expects a top-left origin.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        UIGraphicsPopContext()
    }
}
