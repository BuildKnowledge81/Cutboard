import CoreImage
import CoreImage.CIFilterBuiltins

/// Time-based effects. They run after hidden areas are covered, so they only ever see the covered picture.
enum Effects {
    static func apply(_ effect: ClipEffect, to image: CIImage, at t: Double) -> CIImage {
        let e = image.extent, s = effect.strength, side = min(e.width, e.height)
        guard side > 1, !e.isInfinite else { return image }
        let result: CIImage
        switch effect.kind {
        case .glow:
            let f = CIFilter.bloom()
            f.inputImage = image.clampedToExtent()
            f.radius = Float(side * 0.03)
            f.intensity = Float(0.3 + s)
            result = f.outputImage ?? image
        case .dream:
            let soft = image.clampedToExtent().applyingGaussianBlur(sigma: side * 0.02).cropped(to: e)
            result = soft.withOpacity(0.25 + 0.45 * s)
                .applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: image])
        case .grain:
            result = grain(image, 0.15 + 0.6 * s, at: t)
        case .oldFilm:
            let step = Int(t * 12), flicker = (Chance.value(step, 3) - 0.5) * 0.35 * s
            let aged = image.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.4 + 0.6 * s])
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: flicker])
            let jump = CGFloat(Chance.value(step, 4) - 0.5) * side * 0.012 * s
            result = grain(moved(aged, 0, jump), 0.25 + 0.4 * s, at: t)
        case .vhs:
            let wave = CGFloat(sin(t * 7) + sin(t * 17) * 0.5) * side * 0.001
            let worn = split(image, side * (0.003 + 0.008 * s) + wave)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.25, kCIInputContrastKey: 0.94])
            result = grain(lines(worn, 0.12 + 0.25 * s), 0.12 + 0.2 * s, at: t)
        case .glitch:
            result = glitch(image, s, at: t)
        case .colorSplit:
            result = split(image, side * (0.004 + 0.02 * s))
        case .shake:
            let reach = side * 0.025 * s
            let x = CGFloat(sin(t * 31) * 0.6 + sin(t * 47 + 1) * 0.4) * reach
            let y = CGFloat(sin(t * 37 + 2) * 0.6 + sin(t * 53) * 0.4) * reach
            // Enlarged just enough that no edge shows.
            result = scaled(image, 1 + 2 * reach / side).transformed(by: CGAffineTransform(translationX: x, y: y))
        case .pulse:
            let beat = (t * 2).truncatingRemainder(dividingBy: 1)
            result = scaled(image, 1 + CGFloat(0.16 * s * exp(-beat * 5)))
        case .flash:
            // Once a second, well below the rate that can trigger seizures.
            let beat = t.truncatingRemainder(dividingBy: 1)
            let white = CIImage(color: .white).cropped(to: e).withOpacity((0.3 + 0.6 * s) * exp(-beat * 6))
            result = white.applyingFilter("CISourceAtopCompositing", parameters: [kCIInputBackgroundImageKey: image])
        case .mirror:
            let half = image.cropped(to: CGRect(x: e.minX, y: e.minY, width: e.width / 2, height: e.height))
            result = half.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 2 * e.midX, ty: 0)).composited(over: half)
        case .kaleidoscope:
            result = image.clampedToExtent().applyingFilter("CIKaleidoscope", parameters: [
                "inputCount": 6, kCIInputCenterKey: CIVector(x: e.midX, y: e.midY), kCIInputAngleKey: t * 0.4 * s])
        case .comic:
            result = mix(image, image.applyingFilter("CIComicEffect"), 0.4 + 0.6 * s)
        case .pixels:
            result = image.clampedToExtent().applyingFilter("CIPixellate", parameters: [
                kCIInputCenterKey: CIVector(x: e.midX, y: e.midY), kCIInputScaleKey: max(2, side * (0.008 + 0.035 * s))])
        }
        return result.cropped(to: e)
    }

    // MARK: Parts

    static func mix(_ a: CIImage, _ b: CIImage, _ p: Double) -> CIImage {
        if p >= 1 { return b }
        if p <= 0 { return a }
        return a.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: b, kCIInputTimeKey: p]).cropped(to: a.extent)
    }

    static func scaled(_ image: CIImage, _ k: CGFloat, turned angle: CGFloat = 0) -> CIImage {
        let e = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY)))
    }

    private static func moved(_ image: CIImage, _ x: CGFloat, _ y: CGFloat) -> CIImage {
        image.clampedToExtent().transformed(by: CGAffineTransform(translationX: x, y: y)).cropped(to: image.extent)
    }

    /// Red to one side, blue to the other.
    private static func split(_ image: CIImage, _ distance: CGFloat) -> CIImage {
        func only(_ picture: CIImage, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
            picture.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
        }
        let red = only(moved(image, distance, 0), 1, 0, 0), green = only(image, 0, 1, 0), blue = only(moved(image, -distance, 0), 0, 0, 1)
        return red.applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: green])
            .applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: blue]).cropped(to: image.extent)
    }

    static func glitch(_ image: CIImage, _ s: Double, at t: Double) -> CIImage {
        let e = image.extent, side = min(e.width, e.height), step = Int(t * 12)
        // Comes in bursts, with calm in between.
        guard Chance.value(step / 3, 1) < 0.3 + 0.5 * s else { return image }
        var result = split(image, side * CGFloat(0.006 + 0.02 * s * Chance.value(step, 2)))
        for n in 0..<4 {
            let height = e.height * CGFloat(0.03 + 0.1 * Chance.value(step, 10 + n))
            let y = e.minY + (e.height - height) * CGFloat(Chance.value(step, 20 + n))
            let x = CGFloat(Chance.value(step, 30 + n) - 0.5) * e.width * 0.3 * CGFloat(s)
            let band = CGRect(x: e.minX, y: y, width: e.width, height: height)
            result = moved(result, x, 0).cropped(to: band).composited(over: result)
        }
        return result
    }

    private static func lines(_ image: CIImage, _ strength: Double) -> CIImage {
        let e = image.extent, width = max(2, min(e.width, e.height) / 270)
        let stripes = CIFilter.stripesGenerator()
        stripes.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: strength)
        stripes.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
        stripes.width = Float(width)
        stripes.sharpness = 0.6
        guard let made = stripes.outputImage else { return image }
        return made.transformed(by: CGAffineTransform(rotationAngle: .pi / 2)).cropped(to: e)
            .applyingFilter("CISourceAtopCompositing", parameters: [kCIInputBackgroundImageKey: image])
    }

    static func grain(_ image: CIImage, _ strength: Double, at t: Double) -> CIImage {
        let e = image.extent, amount = CGFloat(strength * 0.5), step = Int(t * 24)
        guard let noise = CIFilter.randomGenerator().outputImage else { return image }
        let size = max(1, min(e.width, e.height) / 720)
        let gray = CIVector(x: amount, y: 0, z: 0, w: 0), middle = 0.5 - amount / 2
        // Each frame looks at another part of the endless noise.
        let speckle = noise.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": gray, "inputGVector": gray, "inputBVector": gray, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: middle, y: middle, z: middle, w: 1)])
            .transformed(by: CGAffineTransform(scaleX: size, y: size)
                .concatenating(CGAffineTransform(translationX: -CGFloat(Chance.value(step, 5) * 4000), y: -CGFloat(Chance.value(step, 6) * 4000))))
            .cropped(to: e)
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: image])
        return speckle.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: image]).cropped(to: e)
    }

    static func roundedRect(_ rect: CGRect, _ radius: CGFloat, _ color: CIColor = .white) -> CIImage {
        let f = CIFilter.roundedRectangleGenerator()
        f.extent = rect
        f.radius = Float(min(max(radius, 0), min(rect.width, rect.height) / 2))
        f.color = color
        return (f.outputImage ?? CIImage(color: color)).cropped(to: rect)
    }

    /// Dark soft copy of a picture's outline, slightly below it.
    static func shadow(of image: CIImage, _ size: CGFloat) -> CIImage {
        let none = CIVector(x: 0, y: 0, z: 0, w: 0)
        return image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": none, "inputGVector": none, "inputBVector": none, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.5)])
            .applyingGaussianBlur(sigma: max(size, 0.5))
            .transformed(by: CGAffineTransform(translationX: 0, y: -size * 0.6))
    }
}

/// Color tables read from disk once.
final class ColorTables: @unchecked Sendable {
    static let shared = ColorTables()
    struct Entry {
        let size: Int
        let data: Data
    }
    private let lock = NSLock()
    private var cache: [URL: Entry] = [:]

    func entry(_ url: URL) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[url] { return hit }
        guard let text = try? String(contentsOf: url, encoding: .utf8), let table = ColorTable(cube: text) else { return nil }
        let entry = Entry(size: table.size, data: table.values.withUnsafeBufferPointer { Data(buffer: $0) })
        if cache.count > 12 { cache.removeAll() }
        cache[url] = entry
        return entry
    }
}
