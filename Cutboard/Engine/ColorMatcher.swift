import CoreImage

/// Finds the adjustments that make one picture's overall color look like another's.
enum ColorMatcher {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func match(_ image: CGImage, _ clip: Clip, to reference: CGImage, _ referenceClip: Clip) -> Adjustments {
        let wanted = summary(Compositor.graded(small(reference), referenceClip)), picture = small(image)
        func adjusted(_ v: [Double]) -> Clip {
            var c = clip
            c.adjustments.exposure = v[0]
            c.adjustments.saturation = v[1]
            c.adjustments.warmth = v[2]
            c.adjustments.contrast = v[3]
            return c
        }
        let a = clip.adjustments
        let best = PatternSearch.minimize([a.exposure, a.saturation, a.warmth, a.contrast], steps: [0.5, 0.25, 0.3, 0.1],
                                          bounds: [-2...2, 0.2...2, -1...1, 0.7...1.3]) { v in
            zip(summary(Compositor.graded(picture, adjusted(v))), wanted).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
        }
        return adjusted(best).adjustments
    }

    private static func small(_ image: CGImage) -> CIImage {
        let picture = CIImage(cgImage: image)
        return picture.transformed(by: CGAffineTransform(scaleX: 32 / picture.extent.width, y: 32 / picture.extent.height))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
    }

    /// Average red, green and blue, plus how much the brightness varies.
    private static func summary(_ image: CIImage) -> [Double] {
        var pixels = [UInt8](repeating: 0, count: 32 * 32 * 4)
        context.render(image, toBitmap: &pixels, rowBytes: 32 * 4, bounds: CGRect(x: 0, y: 0, width: 32, height: 32),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var sums = [0.0, 0.0, 0.0], light = 0.0, square = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            sums[0] += r
            sums[1] += g
            sums[2] += b
            let l = 0.3 * r + 0.59 * g + 0.11 * b
            light += l
            square += l * l
        }
        let n = 32.0 * 32
        return sums.map { $0 / n } + [max(square / n - light / n * light / n, 0).squareRoot()]
    }
}
