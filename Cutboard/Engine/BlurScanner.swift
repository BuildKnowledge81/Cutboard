import AVFoundation
import ImageIO
import Vision

/// Looks for faces in every frame, and for words five times a second, in the untouched source video.
enum BlurScanner {
    static func scan(url: URL, from start: Double, to end: Double,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> [SeenFrame] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.unreadable("that video") }
        let orientation = CGImagePropertyOrientation(transform: try await track.load(.preferredTransform))
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start.cmTime, end: end.cmTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.failed("Couldn't read the video.") }
        defer { reader.cancelReading() }

        var frames: [SeenFrame] = [], lastRead = -Double.infinity
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return true }
                let time = max(CMSampleBufferGetPresentationTimeStamp(sample).seconds, start)
                if !frames.isEmpty { frames[frames.count - 1].until = time }
                let faces = VNDetectFaceRectanglesRequest(), text = VNRecognizeTextRequest()
                text.recognitionLevel = .accurate
                text.usesLanguageCorrection = false
                // A frame after a pause is new content, so read it whatever the time.
                let reads = time - lastRead >= 0.2 || frames.last.map { time - $0.time > 0.1 } ?? true
                let requests: [VNRequest] = reads ? [faces, text] : [faces]
                try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation, options: [:]).perform(requests)
                var seen = SeenFrame(time: time, until: end)
                seen.faces = (faces.results ?? []).map { rect($0.boundingBox) }
                if reads {
                    lastRead = time
                    seen.words = (text.results ?? []).flatMap(words)
                }
                frames.append(seen)
                progress((time - start) / max(end - start, 0.01))
                return true
            }
            if !more { break }
        }
        if reader.status == .failed { throw reader.error ?? EditorError.failed("Couldn't read the video.") }
        return frames
    }

    /// One box per word, so hiding just the password on a line still counts.
    private static func words(_ line: VNRecognizedTextObservation) -> [SeenWord] {
        guard let best = line.topCandidates(1).first else { return [] }
        return best.string.split(separator: " ").map { part in
            let box = try? best.boundingBox(for: part.startIndex..<part.endIndex)
            return SeenWord(text: String(part), rect: rect(box?.boundingBox ?? line.boundingBox))
        }
    }

    // Vision's origin is bottom-left.
    private static func rect(_ r: CGRect) -> NRect { NRect(x: r.minX, y: 1 - r.maxY, w: r.width, h: r.height) }
}
