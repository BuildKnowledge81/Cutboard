import AVFoundation
import Combine
import Photos
import VideoToolbox

enum PhotoSaver {
    /// Throws unless the file really ended up in the photo library.
    static func save(_ url: URL, isVideo: Bool = true) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw EditorError.failed("Allow Cutboard to add to Photos in Settings, then try again.")
        }
        let made = Made()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            // Dated now, so it shows up as the newest item.
            request.creationDate = Date()
            request.addResource(with: isVideo ? .video : .photo, fileURL: url, options: nil)
            made.id = request.placeholderForCreatedAsset?.localIdentifier
        }
        guard made.id != nil else { throw EditorError.failed("Photos didn't accept the file. Use Share to save it to Files instead.") }
    }

    private final class Made: @unchecked Sendable { var id: String? }
}

enum Compressor {
    static func facts(_ url: URL) async throws -> VideoFacts {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.unreadable("that video") }
        let (size, fps) = try await track.load(.naturalSize, .nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        let sound = try await asset.loadTracks(withMediaType: .audio)
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return VideoFacts(bytes: Double(bytes), duration: duration, width: size.width, height: size.height,
                          fps: Double(fps), hasAudio: !sound.isEmpty)
    }

    /// Re-encodes to HEVC. Location and other personal metadata are not copied over.
    static func compress(_ url: URL, plan: CompressionPlan, to target: URL,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.unreadable("that video") }
        let (transform, traits) = try await track.load(.preferredTransform, .mediaCharacteristics)
        let duration = try await asset.load(.duration).seconds
        let hdr = traits.contains(.containsHDRVideo)
        let failure = EditorError.failed("Couldn't compress this video.")

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: target, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String:
                Int(hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        ])
        frames.alwaysCopiesSampleData = false
        var encoder: [String: Any] = [AVVideoAverageBitRateKey: Int(plan.videoBitrate)]
        if hdr { encoder[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoCompressionPropertiesKey: encoder,
        ])
        picture.transform = transform
        picture.expectsMediaDataInRealTime = false
        guard reader.canAdd(frames), writer.canAdd(picture) else { throw failure }
        reader.add(frames)
        writer.add(picture)

        var sound: (AVAssetWriterInput, AVAssetReaderTrackOutput)?
        if plan.audioBitrate > 0, let audio = try await asset.loadTracks(withMediaType: .audio).first {
            let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: Int(plan.audioBitrate),
            ])
            input.expectsMediaDataInRealTime = false
            // Never drop the sound silently.
            guard reader.canAdd(output), writer.canAdd(input) else { throw failure }
            reader.add(output)
            writer.add(input)
            sound = (input, output)
        }

        guard reader.startReading() else { throw reader.error ?? failure }
        guard writer.startWriting() else { throw writer.error ?? failure }
        writer.startSession(atSourceTime: .zero)

        await withTaskCancellationHandler {
            async let video: Void = pump(frames, into: picture, writer) { progress($0 / max(duration, 0.01)) }
            if let (input, output) = sound { await pump(output, into: input, writer) { _ in } }
            await video
        } onCancel: {
            reader.cancelReading() // makes both pumps run dry
        }

        if Task.isCancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if reader.status == .failed || writer.status == .failed {
            let error = reader.error ?? writer.error ?? failure
            writer.cancelWriting()
            throw error
        }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? failure }
    }

    /// Checks on the writer while waiting, because a writer that failed never becomes ready again.
    private static func pump(_ output: AVAssetReaderTrackOutput, into input: AVAssetWriterInput, _ writer: AVAssetWriter,
                             onTime: @escaping @Sendable (Double) -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue(label: "cutboard.compress.\(input.mediaType.rawValue)", qos: .userInitiated).async {
                var more = true
                while more {
                    while !input.isReadyForMoreMediaData, writer.status == .writing { usleep(2000) }
                    guard writer.status == .writing else { break }
                    autoreleasepool {
                        guard let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                            more = false
                            return
                        }
                        onTime(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                    }
                }
                if writer.status == .writing { input.markAsFinished() }
                done.resume()
            }
        }
    }
}

@MainActor
final class CompressModel: ObservableObject {
    enum Phase: Equatable { case empty, loading, ready, working, done }
    @Published private(set) var phase = Phase.empty
    @Published private(set) var facts: VideoFacts?
    @Published private(set) var progress = 0.0
    @Published private(set) var result: URL?
    @Published private(set) var resultBytes = 0.0
    @Published private(set) var saved = false
    @Published var message: String?
    @Published var level = CompressionLevel.balanced
    /// Megabytes to stay under; 0 means use the level.
    @Published var limitMB = 0

    private var source: URL?
    private var job: Task<Void, Never>?

    var plan: CompressionPlan? {
        facts.flatMap { CompressionPlan($0, level: level, limit: limitMB > 0 ? Double(limitMB) * 1_000_000 : nil) }
    }

    /// `fetch` must return a temporary copy, which this model then owns and cleans up.
    func load(_ fetch: @escaping () async throws -> URL) {
        reset()
        phase = .loading
        job = Task {
            do {
                let url = try await fetch()
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                source = url
                facts = try await Compressor.facts(url)
                phase = .ready
            } catch {
                guard !Task.isCancelled else { return }
                reset()
                message = error.localizedDescription
            }
        }
    }

    func start() {
        guard let source, let plan, let facts else { return }
        let target = FileManager.default.temporaryDirectory.appending(path: "Compressed-\(UUID().uuidString.prefix(6)).mp4")
        phase = .working
        progress = 0
        job = Task {
            do {
                try await Compressor.compress(source, plan: plan, to: target) { [weak self] value in
                    Task { @MainActor in self?.progress = min(max(value, 0), 1) }
                }
                let bytes = Double(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                guard bytes > 0, bytes < facts.bytes else {
                    throw EditorError.failed("This video is already about as small as it gets. Try Smallest.")
                }
                resultBytes = bytes
                result = target
                saved = false
                phase = .done
                if limitMB > 0, bytes > Double(limitMB) * 1_000_000 {
                    message = "It came out slightly over \(limitMB) MB. Pick a smaller limit and try again."
                }
            } catch {
                try? FileManager.default.removeItem(at: target)
                guard self.source == source else { return } // closed or replaced meanwhile
                phase = .ready
                if !(error is CancellationError) { message = error.localizedDescription }
            }
        }
    }

    func cancel() { job?.cancel() }

    func tryAgain() {
        if let result { try? FileManager.default.removeItem(at: result) }
        result = nil
        phase = .ready
    }

    func save() async {
        guard let result else { return }
        do {
            try await PhotoSaver.save(result)
            saved = true
        } catch { message = error.localizedDescription }
    }

    func reset() {
        job?.cancel()
        for url in [source, result].compactMap({ $0 }) { try? FileManager.default.removeItem(at: url) }
        source = nil
        result = nil
        facts = nil
        phase = .empty
    }
}
