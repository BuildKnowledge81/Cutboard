import AVFoundation

/// Measures camera shake by comparing each frame with the one before it.
enum Steadier {
    static func analyze(_ url: URL, from start: Double, to end: Double,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> Steady? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.unreadable("that video") }
        let transform = try await track.load(.preferredTransform)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start.cmTime, end: end.cmTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.failed("Couldn't read the video.") }
        defer { reader.cancelReading() }

        var times: [Double] = [], xs: [Double] = [], ys: [Double] = []
        var before: (columns: [Float], rows: [Float])?
        var x = 0.0, y = 0.0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let now = profiles(buffer)
            if let before, before.columns.count == now.columns.count {
                let w = Double(now.columns.count), h = Double(now.rows.count)
                let dx = MotionEstimator.shift(from: before.columns, to: now.columns, reach: max(Int(w / 24), 4)) / w
                let dy = MotionEstimator.shift(from: before.rows, to: now.rows, reach: max(Int(h / 24), 4)) / h
                // Turn it the way the video is shown.
                let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                let upX = transform.a * dx * size.width + transform.c * dy * size.height
                let upY = transform.b * dx * size.width + transform.d * dy * size.height
                let shown = CGRect(origin: .zero, size: size).applying(transform)
                x += Double(upX / shown.width)
                y += Double(upY / shown.height)
            }
            before = now
            times.append(time)
            xs.append(x)
            ys.append(y)
            progress((time - start) / max(end - start, 0.01))
        }
        if reader.status == .failed { throw reader.error ?? EditorError.failed("Couldn't read the video.") }
        return Steady(times: times, x: xs, y: ys)
    }

    /// Average brightness of each column and each row, at no more than about 1000 samples.
    private static func profiles(_ buffer: CVPixelBuffer) -> (columns: [Float], rows: [Float]) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else { return ([], []) }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let line = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), shrink = max(1, max(w, h) / 960)
        let across = w / shrink, down = h / shrink
        let skipX = max(1, across / 200), skipY = max(1, down / 200)
        var columns = [Float](repeating: 0, count: across), rows = [Float](repeating: 0, count: down)
        var used: Float = 0
        for y in stride(from: 0, to: down, by: skipY) {
            let row = base + y * shrink * line
            for x in 0..<across { columns[x] += Float(row[x * shrink]) }
            used += 1
        }
        for x in 0..<across { columns[x] /= used }
        for y in 0..<down {
            let row = base + y * shrink * line
            var sum: Float = 0, n: Float = 0
            for x in stride(from: 0, to: across, by: skipX) {
                sum += Float(row[x * shrink])
                n += 1
            }
            rows[y] = sum / n
        }
        return (MotionEstimator.detail(columns), MotionEstimator.detail(rows))
    }
}
