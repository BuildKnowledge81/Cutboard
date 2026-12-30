import AVFoundation
import VideoToolbox

/// Renders a timeline to a video file. Unlike Apple's export session it always ends: with a file,
/// a cancel, or an error that says what went wrong.
enum VideoWriter {
    struct Settings: Sendable {
        var width: Int
        var height: Int
        var fps: Int
        var hevc: Bool
        var bitrate: Double
        var duration: Double
    }

    /// Nothing moved for a while. Worth another try from scratch.
    struct Stalled: LocalizedError {
        var errorDescription: String? { "The export stopped moving. Close other apps and try again, or pick a lower resolution." }
    }

    /// Longest wait for a single frame before giving up.
    private static let patience = 20.0

    private final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        private var moved = ProcessInfo.processInfo.systemUptime
        private var stopped = false
        private var stuck = false
        func tick() { lock.withLock { moved = ProcessInfo.processInfo.systemUptime } }
        func stop() { lock.withLock { stopped = true } }
        func giveUp() { lock.withLock { stuck = true; stopped = true } }
        var isStopped: Bool { lock.withLock { stopped } }
        var isStuck: Bool { lock.withLock { stuck } }
        var idle: Double { lock.withLock { ProcessInfo.processInfo.systemUptime - moved } }
    }

    static func write(_ built: BuiltTimeline, to url: URL, _ s: Settings, progress: @escaping @Sendable (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: url)
        let failure = EditorError.failed("The video couldn't be written.")
        let reader = try AVAssetReader(asset: built.composition)
        reader.timeRange = CMTimeRange(start: .zero, duration: s.duration.cmTime)
        let frames = AVAssetReaderVideoCompositionOutput(
            videoTracks: built.composition.tracks(withMediaType: .video),
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)])
        frames.videoComposition = built.videoComposition
        frames.alwaysCopiesSampleData = false

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let settings: [String: Any] = [
            AVVideoCodecKey: s.hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: s.width,
            AVVideoHeightKey: s.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(s.bitrate),
                AVVideoExpectedSourceFrameRateKey: s.fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw EditorError.failed("This device can't write a \(s.width) × \(s.height) video in this format.")
        }
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        picture.expectsMediaDataInRealTime = false
        guard reader.canAdd(frames), writer.canAdd(picture) else { throw failure }
        reader.add(frames)
        writer.add(picture)

        var sound: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        let tracks = built.composition.tracks(withMediaType: .audio)
        if !tracks.isEmpty {
            let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            output.audioMix = built.audioMix
            output.audioTimePitchAlgorithm = .spectral
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = false
            // Never drop the sound silently.
            guard reader.canAdd(output), writer.canAdd(input) else { throw EditorError.failed("The sound couldn't be added to the video.") }
            reader.add(output)
            writer.add(input)
            sound = (output, input)
        }

        guard writer.startWriting() else { throw writer.error ?? failure }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw reader.error ?? failure
        }
        writer.startSession(atSourceTime: .zero)

        let watch = Watch()
        let guardian = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if watch.idle > patience, !Task.isCancelled {
                    watch.giveUp()
                    reader.cancelReading()
                    return
                }
            }
        }
        await withTaskCancellationHandler {
            async let video: Void = pump(frames, into: picture, writer, watch, "video") { progress(min($0 / max(s.duration, 0.01), 1)) }
            if let sound { await pump(sound.output, into: sound.input, writer, watch, "audio") { _ in } }
            await video
        } onCancel: {
            watch.stop()
            reader.cancelReading()
        }
        guardian.cancel()
        // Hands the phone's video decoders back right away, so the next export can have them.
        defer { if reader.status == .reading { reader.cancelReading() } }

        if Task.isCancelled {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw CancellationError()
        }
        if watch.isStuck || reader.status != .completed || writer.status != .writing {
            let cause = writer.error ?? reader.error
            let error: Error = watch.isStuck
                ? Stalled()
                : (cause ?? failure)
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        writer.endSession(atSourceTime: s.duration.cmTime)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failure }
    }

    /// Copies samples until they run out. Checks on the writer while waiting, because a writer that
    /// failed never becomes ready again and never says so.
    private static func pump(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput, _ writer: AVAssetWriter,
                             _ watch: Watch, _ name: String, onTime: @escaping @Sendable (Double) -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue(label: "cutboard.export.\(name)", qos: .userInitiated).async {
                var more = true
                while more {
                    while !input.isReadyForMoreMediaData, writer.status == .writing, !watch.isStopped { usleep(2000) }
                    guard writer.status == .writing, !watch.isStopped else { break }
                    autoreleasepool {
                        guard let sample = output.copyNextSampleBuffer() else {
                            more = false
                            return
                        }
                        if input.append(sample) {
                            watch.tick()
                            onTime(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                        } else {
                            more = false
                            watch.stop() // no use finishing the other track
                        }
                    }
                }
                if writer.status == .writing { input.markAsFinished() }
                done.resume()
            }
        }
    }
}
