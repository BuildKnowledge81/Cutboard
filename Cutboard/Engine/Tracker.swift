import AVFoundation
import ImageIO
import Vision

struct TrackingResult: Sendable {
    var keyframes: [BlurKeyframe]
    /// Source time at which the subject was lost, if it was.
    var lostAt: Double?
}

/// On-device subject tracking and face detection. Works on the untouched source file, in source time.
enum Tracker {
    static func track(url: URL, from start: Double, to end: Double, rect: NRect,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> TrackingResult {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw EditorError.unreadable("that video")
        }
        let (transform, rate) = try await track.load(.preferredTransform, .nominalFrameRate)
        let orientation = CGImagePropertyOrientation(transform: transform)

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start.cmTime, end: end.cmTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.failed("Couldn't read the video.") }

        // About 15 looks per second is smooth once interpolated.
        let stride = max(1, Int((Double(rate) / 15).rounded()))
        let handler = VNSequenceRequestHandler()
        var observation = VNDetectedObjectObservation(boundingBox: vision(rect))
        var frames = [BlurKeyframe(time: start, rect: rect)]
        var lostAt: Double?
        var index = 0
        var previous = start
        /// The latest frame that wasn't looked at.
        var skipped: (buffer: CVImageBuffer, time: Double)?

        /// False once the subject is lost.
        func look(_ buffer: CVImageBuffer, _ time: Double) -> Bool {
            let request = VNTrackObjectRequest(detectedObjectObservation: observation)
            request.trackingLevel = .accurate
            do { try handler.perform([request], on: buffer, orientation: orientation) } catch {
                lostAt = time
                return false
            }
            guard let next = request.results?.first as? VNDetectedObjectObservation, next.confidence > 0.3 else {
                lostAt = time
                return false
            }
            observation = next
            if time > start { frames.append(BlurKeyframe(time: time, rect: normalized(next.boundingBox))) }
            return true
        }

        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            defer { index += 1 }
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            // Screen recordings hold a frame while nothing moves. The box has to stay put for that long
            // too, instead of gliding on to where the next frame has it.
            let held = time - previous > 0.1
            previous = time
            if held {
                if let last = skipped, !look(last.buffer, last.time) { break }
                if let last = frames.last, last.time < time - 0.002 { frames.append(BlurKeyframe(time: time - 0.002, rect: last.rect)) }
            }
            if held || index % stride == 0 {
                skipped = nil
                if !look(buffer, time) { break }
            } else {
                skipped = (buffer, time)
            }
            progress((time - start) / max(end - start, 0.01))
        }
        if lostAt == nil, let last = skipped { _ = look(last.buffer, last.time) }
        if reader.status == .failed { throw reader.error ?? EditorError.failed("Couldn't read the video.") }
        reader.cancelReading()
        return TrackingResult(keyframes: frames, lostAt: lostAt)
    }

    /// Faces in one frame, padded to cover hair and chin.
    static func faces(url: URL, at time: Double) async throws -> [NRect] {
        let image = try await frame(url: url, at: time)
        let request = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).map { face in
            let r = normalized(face.boundingBox)
            return NRect(x: r.x - r.w * 0.15, y: r.y - r.h * 0.3, w: r.w * 1.3, h: r.h * 1.45).clamped()
        }
    }

    /// Readable text in one frame, one entry per line.
    static func text(url: URL, at time: Double) async throws -> [FoundText] {
        let image = try await frame(url: url, at: time)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false // plates and names aren't dictionary words
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { line in
            guard let text = line.topCandidates(1).first?.string, !text.isEmpty else { return nil }
            return FoundText(text: text, rect: normalized(line.boundingBox).clamped())
        }
    }

    static func frame(url: URL, at time: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        return try await generator.image(at: time.cmTime).image
    }

    // Vision's origin is bottom-left.
    private static func vision(_ r: NRect) -> CGRect {
        CGRect(x: r.x, y: 1 - r.y - r.h, width: r.w, height: r.h)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    private static func normalized(_ r: CGRect) -> NRect {
        NRect(x: r.minX, y: 1 - r.maxY, w: r.width, h: r.height)
    }
}
