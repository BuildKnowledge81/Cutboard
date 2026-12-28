import AVFoundation
import VideoToolbox

enum Reverser {
    /// Writes `range` of the video backwards, without sound. Works through short chunks from the
    /// end so only a fraction of a second of frames is in memory at once.
    static func reverse(url: URL, from start: Double, to end: Double, output target: URL,
                        progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw EditorError.unreadable("that video")
        }
        let (size, transform, rate, traits) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .mediaCharacteristics)
        let hdr = traits.contains(.containsHDRVideo)
        let format = hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let frame = 1 / Double(rate > 1 ? rate : 30)

        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]
        if hdr {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String]
        }
        let writer = try AVAssetWriter(outputURL: target, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? EditorError.failed("Couldn't reverse this clip.") }
        writer.startSession(atSourceTime: .zero)

        var chunkEnd = end
        var last = CMTime(value: -1, timescale: 600)
        do {
            while chunkEnd > start + 0.001 {
                try Task.checkCancellation()
                let chunkStart = max(start, chunkEnd - 0.4)
                var frames: [(Double, CVPixelBuffer)] = []
                let reader = try AVAssetReader(asset: asset)
                reader.timeRange = CMTimeRange(start: chunkStart.cmTime, end: chunkEnd.cmTime)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(format),
                ])
                reader.add(output)
                guard reader.startReading() else { throw reader.error ?? EditorError.failed("Couldn't read the video.") }
                while let sample = output.copyNextSampleBuffer() {
                    let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    if t >= chunkStart, t < chunkEnd, let buffer = CMSampleBufferGetImageBuffer(sample) { frames.append((t, buffer)) }
                }
                if reader.status == .failed { throw reader.error ?? EditorError.failed("Couldn't read the video.") }

                for (t, buffer) in frames.reversed() {
                    var time = max(0, end - t - frame).cmTime
                    if time <= last { time = last + CMTime(value: 1, timescale: 600) }
                    last = time
                    while !input.isReadyForMoreMediaData {
                        if writer.status == .failed { throw writer.error ?? EditorError.failed("Couldn't reverse this clip.") }
                        try await Task.sleep(nanoseconds: 2_000_000)
                    }
                    guard adaptor.append(buffer, withPresentationTime: time) else {
                        throw writer.error ?? EditorError.failed("Couldn't reverse this clip.")
                    }
                }
                chunkEnd = chunkStart
                progress((end - chunkEnd) / max(end - start, 0.01))
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: (end - start).cmTime)
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? EditorError.failed("Couldn't reverse this clip.") }
    }
}
