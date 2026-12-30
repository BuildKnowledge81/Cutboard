import AVFoundation
import Vision

/// Finds where the action is, so a wide video can be shown tall without losing its subject.
enum Reframer {
    static func path(_ url: URL, from start: Double, to end: Double, progress: @escaping @Sendable (Double) -> Void) async throws -> FocusPath? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = 0.1.cmTime
        generator.requestedTimeToleranceAfter = 0.1.cmTime
        let length = max(end - start, 0.01), step = max(0.4, length / 300)
        var times: [Double] = [], xs: [Double] = [], ys: [Double] = []
        for n in 0...Int(length / step) {
            try Task.checkCancellation()
            let t = start + Double(n) * step
            if let image = try? await generator.image(at: min(t, end - 0.02).cmTime).image, let point = subject(image) {
                times.append(t)
                xs.append(point.x)
                ys.append(point.y)
            }
            progress(Double(n) * step / length)
        }
        return FocusPath(times: times, xs: xs, ys: ys)
    }

    /// Middle of the people in view, or else of whatever stands out most.
    private static func subject(_ image: CGImage) -> (x: Double, y: Double)? {
        let people = VNDetectHumanRectanglesRequest(), faces = VNDetectFaceRectanglesRequest()
        people.upperBodyOnly = false
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([people, faces])
        var boxes = (faces.results ?? []).map(\.boundingBox)
        if boxes.isEmpty { boxes = (people.results ?? []).map(\.boundingBox) }
        if boxes.isEmpty {
            let standout = VNGenerateAttentionBasedSaliencyImageRequest()
            try? handler.perform([standout])
            boxes = (standout.results?.first?.salientObjects ?? []).map(\.boundingBox)
        }
        // Bigger means closer to the camera, so it counts for more.
        let weight = boxes.reduce(0.0) { $0 + Double($1.width * $1.height) }
        guard weight > 0 else { return nil }
        let x = boxes.reduce(0.0) { $0 + Double($1.midX * $1.width * $1.height) } / weight
        let y = boxes.reduce(0.0) { $0 + Double($1.midY * $1.width * $1.height) } / weight
        return (x, 1 - y)
    }
}
