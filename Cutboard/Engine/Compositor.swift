import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision

struct ClipLayer {
    let trackID: CMPersistentTrackID
    let clip: Clip
    let start: Double
    let orientation: CGImagePropertyOrientation
    let placement: Placement
}

struct OverlayLayer {
    let item: OverlayItem
    /// Photos and stickers carry their picture; videos name the track to read.
    let still: CIImage?
    let trackID: CMPersistentTrackID
    let orientation: CGImagePropertyOrientation
    /// Size at scale 1, in pixels.
    let size: CGSize
}

struct TextLayer {
    let overlay: TextOverlay
    let image: CIImage

    /// Draws the text once, positioned for the given canvas.
    init?(_ overlay: TextOverlay, canvas: CGSize) {
        guard !overlay.text.isEmpty else { return nil }
        let points = overlay.size * min(canvas.width, canvas.height)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(overlay.hasBackground ? 0 : 0.6)
        shadow.shadowBlurRadius = points * 0.12
        shadow.shadowOffset = CGSize(width: 0, height: points * 0.04)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.overlay(overlay.font, size: points),
            .foregroundColor: UIColor(hex: overlay.colorHex),
            .paragraphStyle: paragraph,
            .shadow: shadow,
        ]
        if overlay.hasOutline {
            attributes[.strokeColor] = overlay.colorHex == "000000" ? UIColor.white : UIColor.black
            attributes[.strokeWidth] = -5 // negative: fill and stroke
        }
        let string = NSAttributedString(string: overlay.text, attributes: attributes)
        let bounds = string.boundingRect(with: CGSize(width: canvas.width * 0.94, height: canvas.height),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let pad = points * 0.35
        let box = CGSize(width: ceil(bounds.width + pad * 2), height: ceil(bounds.height + pad * 2))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        let drawn = UIGraphicsImageRenderer(size: box, format: format).image { _ in
            if overlay.hasBackground {
                UIColor.black.withAlphaComponent(0.6).setFill()
                UIBezierPath(roundedRect: CGRect(origin: .zero, size: box), cornerRadius: points * 0.25).fill()
            }
            string.draw(with: CGRect(x: pad, y: pad, width: ceil(bounds.width), height: ceil(bounds.height)),
                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        guard let cg = drawn.cgImage else { return nil }
        self.overlay = overlay
        image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(
            translationX: (overlay.x * canvas.width - box.width / 2).rounded(),
            y: ((1 - overlay.y) * canvas.height - box.height / 2).rounded()))
    }
}

final class RenderInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    /// One clip, or [outgoing, incoming] during a transition.
    let layers: [ClipLayer]
    let transition: TransitionKind
    let texts: [TextLayer]
    let overlays: [OverlayLayer]
    let background: CanvasBackground

    init(timeRange: CMTimeRange, layers: [ClipLayer], transition: TransitionKind,
         texts: [TextLayer], overlays: [OverlayLayer], background: CanvasBackground) {
        self.timeRange = timeRange
        self.layers = layers
        self.transition = transition
        self.texts = texts
        self.overlays = overlays
        self.background = background
        let tracks = layers.map(\.trackID) + overlays.filter { $0.still == nil }.map(\.trackID)
        requiredSourceTrackIDs = tracks.map { NSNumber(value: $0) }
        super.init()
    }
}

/// Draws every output frame, for both the preview and the export.
final class Compositor: NSObject, AVVideoCompositing {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let outputSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private let queue = DispatchQueue(label: "cutboard.compositor", qos: .userInitiated)

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            autoreleasepool {
                guard let instruction = request.videoCompositionInstruction as? RenderInstruction,
                      let output = request.renderContext.newPixelBuffer() else {
                    request.finish(with: EditorError.failed("Couldn't render a frame."))
                    return
                }
                let size = request.renderContext.size
                let frame = Self.render(instruction, at: request.compositionTime, size: size) {
                    request.sourceFrame(byTrackID: $0)
                }
                Self.context.render(frame, to: output, bounds: CGRect(origin: .zero, size: size),
                                    colorSpace: Self.outputSpace)
                request.finish(withComposedVideoFrame: output)
            }
        }
    }

    // MARK: Drawing

    static func render(_ instruction: RenderInstruction, at time: CMTime, size: CGSize,
                       source: (CMPersistentTrackID) -> CVPixelBuffer?) -> CIImage {
        let t = time.seconds
        let bounds = CGRect(origin: .zero, size: size)
        let images = instruction.layers.map { layer -> CIImage in
            guard let buffer = source(layer.trackID) else { return CIImage(color: .black).cropped(to: bounds) }
            return draw(layer, CIImage(cvPixelBuffer: buffer), at: t, size: size, background: instruction.background)
        }
        var result: CIImage
        if images.count == 2 {
            let range = instruction.timeRange
            let p = min(max((t - range.start.seconds) / max(range.duration.seconds, 1e-6), 0), 1)
            result = blend(images[0], images[1], instruction.transition, p, bounds)
        } else {
            result = images.first ?? CIImage(color: .black).cropped(to: bounds)
        }
        for overlay in instruction.overlays where overlay.item.isActive(at: t) {
            guard let picture = overlay.still ?? source(overlay.trackID).map({
                CIImage(cvPixelBuffer: $0).oriented(overlay.orientation)
            }) else { continue }
            result = place(overlay, picture, at: t, canvas: size).composited(over: result)
        }
        for text in instruction.texts {
            let opacity = text.overlay.opacity(at: t)
            if opacity > 0 { result = animate(text, at: t, canvas: size).withOpacity(opacity).composited(over: result) }
        }
        return result.cropped(to: bounds)
    }

    private static func animate(_ text: TextLayer, at t: Double, canvas: CGSize) -> CIImage {
        let p = text.overlay.progress(at: t), e = text.image.extent
        guard p < 1 else { return text.image }
        let eased = 1 - (1 - p) * (1 - p)
        switch text.overlay.animation {
        case .none, .fade:
            return text.image
        case .pop:
            let scale = 0.6 + 0.4 * eased
            return text.image.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY)))
        case .slide:
            return text.image.transformed(by: CGAffineTransform(translationX: 0, y: -(1 - eased) * canvas.height * 0.06))
        }
    }

    private static func place(_ overlay: OverlayLayer, _ picture: CIImage, at t: Double, canvas: CGSize) -> CIImage {
        let item = overlay.item, pose = item.pose(at: item.sourceTime(at: t))
        var image = cut(picture, item.cutout)
        if item.flipped { image = image.oriented(.upMirrored) }
        let w = max(overlay.size.width * pose.scale, 1), h = max(overlay.size.height * pose.scale, 1)
        return image.stretched(to: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
            .transformed(by: CGAffineTransform(rotationAngle: -pose.rotation * .pi / 180)
                .concatenating(CGAffineTransform(translationX: pose.x * canvas.width, y: (1 - pose.y) * canvas.height)))
            .withOpacity(item.opacity)
    }

    // MARK: Cutouts

    private static func cut(_ image: CIImage, _ cutout: Cutout) -> CIImage {
        switch cutout.mode {
        case .none:
            return image
        case .greenScreen:
            let filter = CIFilter.colorCubeWithColorSpace()
            filter.inputImage = image
            filter.cubeDimension = Float(KeyCubes.dimension)
            filter.cubeData = KeyCubes.shared.data(for: cutout)
            filter.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            return filter.outputImage ?? image
        case .person:
            let e = image.extent
            guard e.width > 0, e.height > 0 else { return image }
            // A small upright copy is plenty for finding the person.
            let shrink = min(1, 1024 / max(e.width, e.height))
            let small = image.stretched(to: CGRect(x: 0, y: 0, width: (e.width * shrink).rounded(), height: (e.height * shrink).rounded()))
            let request = VNGeneratePersonSegmentationRequest()
            request.qualityLevel = .balanced
            request.outputPixelFormat = kCVPixelFormatType_OneComponent8
            try? VNImageRequestHandler(ciImage: small, options: [:]).perform([request])
            guard let mask = request.results?.first?.pixelBuffer else { return image }
            let blend = CIFilter.blendWithMask()
            blend.inputImage = image
            blend.backgroundImage = CIImage(color: .clear).cropped(to: e)
            blend.maskImage = CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()]).stretched(to: e)
            return blend.outputImage ?? image
        }
    }

    /// Core Image's origin is bottom-left; the model's is top-left.
    private static func ciRect(_ r: NRect, _ size: CGSize) -> CGRect {
        CGRect(x: r.x * size.width, y: (1 - r.y - r.h) * size.height, width: r.w * size.width, height: r.h * size.height)
    }

    private static func draw(_ layer: ClipLayer, _ raw: CIImage, at t: Double, size: CGSize,
                             background: CanvasBackground) -> CIImage {
        let clip = layer.clip, bounds = CGRect(origin: .zero, size: size)
        var image = raw.oriented(layer.orientation)
        switch layer.placement.quarterTurns {
        case 1: image = image.oriented(.right)
        case 2: image = image.oriented(.down)
        case 3: image = image.oriented(.left)
        default: break
        }
        // Same turns and flip all along; only the position moves.
        let sourceTime = clip.sourceTime(atLocal: t - layer.start), place = clip.moving(layer.placement, at: sourceTime)
        if layer.placement.flipped { image = image.oriented(.upMirrored) }
        image = cut(image, clip.cutout)

        let frame = ciRect(place.visible, size)
        image = image.stretched(to: ciRect(place.frame, size)).cropped(to: frame)
        image = graded(image, clip)

        // Hidden areas go on after color, so no filter can bring detail back.
        for blur in clip.blurs where blur.isActive(at: sourceTime) {
            image = hide(blur, in: image, rect: ciRect(place.toCanvas(blur.rect(at: sourceTime)), size))
        }

        let backdrop: CIImage
        switch background {
        case .black: backdrop = CIImage(color: .black).cropped(to: bounds)
        case .white: backdrop = CIImage(color: .white).cropped(to: bounds)
        case .blurred:
            let scale = max(size.width / frame.width, size.height / frame.height)
            let fill = CGRect(x: size.width / 2 - frame.width * scale / 2, y: size.height / 2 - frame.height * scale / 2,
                              width: frame.width * scale, height: frame.height * scale)
            backdrop = image.stretched(to: fill).clampedToExtent()
                .applyingGaussianBlur(sigma: min(size.width, size.height) * 0.04).cropped(to: bounds)
        }
        return image.composited(over: backdrop).cropped(to: bounds)
    }

    private static func hide(_ blur: BlurRegion, in image: CIImage, rect box: CGRect) -> CIImage {
        let rect = box.insetBy(dx: -box.width * blur.margin / 2, dy: -box.height * blur.margin / 2)
        let extent = image.extent
        let reference = min(extent.width, extent.height)
        let hidden: CIImage
        switch blur.style {
        case .blur:
            hidden = image.clampedToExtent()
                .applyingGaussianBlur(sigma: max(4, reference * (0.03 + 0.06 * blur.strength))).cropped(to: extent)
        case .pixelate:
            let filter = CIFilter.pixellate()
            filter.inputImage = image.clampedToExtent()
            filter.center = CGPoint(x: rect.midX, y: rect.midY)
            filter.scale = Float(max(6, reference * (0.035 + 0.075 * blur.strength)))
            hidden = (filter.outputImage ?? CIImage(color: .black)).cropped(to: extent)
        case .solid:
            hidden = CIImage(color: .black).cropped(to: extent)
        }

        // The soft edge grows outwards: everything inside the box stays fully hidden.
        let soft = min(rect.width, rect.height) * blur.feather * 0.5
        let mask: CIImage
        switch blur.shape {
        case .rectangle:
            let grown = rect.insetBy(dx: -soft, dy: -soft)
            let box = CIImage(color: .white).cropped(to: grown)
                .composited(over: CIImage(color: .black).cropped(to: extent.union(grown).insetBy(dx: -2, dy: -2)))
            mask = soft > 0.5 ? box.clampedToExtent().applyingGaussianBlur(sigma: soft / 3) : box
        case .ellipse:
            let grown = rect.insetBy(dx: -soft, dy: -soft)
            let inner = min(rect.width / grown.width, rect.height / grown.height)
            let gradient = CIFilter.radialGradient()
            gradient.center = .zero
            gradient.radius0 = Float(100 * max(rect.width / grown.width, rect.height / grown.height))
            gradient.radius1 = Float(max(101, 100 * (2 - inner)))
            gradient.color0 = .white
            gradient.color1 = .black
            mask = (gradient.outputImage ?? CIImage(color: .white)).transformed(by:
                CGAffineTransform(scaleX: grown.width / 200, y: grown.height / 200)
                    .concatenating(CGAffineTransform(translationX: grown.midX, y: grown.midY)))
        }
        let blend = CIFilter.blendWithMask()
        blend.inputImage = hidden
        blend.backgroundImage = image
        blend.maskImage = mask
        // If masking ever failed, hide the whole frame rather than reveal what was covered.
        return (blend.outputImage ?? hidden).cropped(to: extent)
    }

    /// The clip's filter and color adjustments.
    static func graded(_ input: CIImage, _ clip: Clip) -> CIImage {
        let a = clip.adjustments, extent = input.extent
        var image = input
        if a.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = image
            f.ev = Float(a.exposure)
            image = f.outputImage ?? image
        }
        let vivid = clip.preset == .vivid
        if vivid || a.brightness != 0 || a.contrast != 1 || a.saturation != 1 {
            let f = CIFilter.colorControls()
            f.inputImage = image
            f.brightness = Float(a.brightness)
            f.contrast = Float(a.contrast * (vivid ? 1.08 : 1))
            f.saturation = Float(a.saturation * (vivid ? 1.35 : 1))
            image = f.outputImage ?? image
        }
        if a.warmth != 0 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = image
            f.neutral = CIVector(x: 6500 + a.warmth * 2500, y: 0)
            f.targetNeutral = CIVector(x: 6500, y: 0)
            image = f.outputImage ?? image
        }
        let effect: String?
        switch clip.preset {
        case .none, .vivid: effect = nil
        case .chrome: effect = "CIPhotoEffectChrome"
        case .fade: effect = "CIPhotoEffectFade"
        case .instant: effect = "CIPhotoEffectInstant"
        case .process: effect = "CIPhotoEffectProcess"
        case .transfer: effect = "CIPhotoEffectTransfer"
        case .sepia: effect = "CISepiaTone"
        case .mono: effect = "CIPhotoEffectMono"
        case .noir: effect = "CIPhotoEffectNoir"
        }
        if let effect { image = image.applyingFilter(effect) }
        if a.sharpness > 0 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = image.clampedToExtent()
            f.sharpness = Float(a.sharpness * 1.5)
            image = f.outputImage ?? image
        }
        if a.vignette > 0 {
            let f = CIFilter.vignetteEffect()
            f.inputImage = image
            f.center = CGPoint(x: extent.midX, y: extent.midY)
            f.radius = Float(max(extent.width, extent.height) * 0.55)
            f.intensity = Float(a.vignette)
            f.falloff = 0.5
            image = f.outputImage ?? image
        }
        return image.cropped(to: extent)
    }

    private static func blend(_ from: CIImage, _ to: CIImage, _ kind: TransitionKind, _ p: Double, _ bounds: CGRect) -> CIImage {
        let black = CIImage(color: .black).cropped(to: bounds)
        switch kind {
        case .none:
            return to
        case .dissolve:
            return to.withOpacity(p).composited(over: from)
        case .black:
            return p < 0.5 ? from.withOpacity(1 - p * 2).composited(over: black)
                           : to.withOpacity(p * 2 - 1).composited(over: black)
        case .slide:
            let x = bounds.width * CGFloat(p)
            return to.transformed(by: CGAffineTransform(translationX: bounds.width - x, y: 0))
                .composited(over: from.transformed(by: CGAffineTransform(translationX: -x, y: 0)))
                .composited(over: black)
        case .wipe:
            let edge = CGRect(x: 0, y: 0, width: bounds.width * CGFloat(p), height: bounds.height)
            return edge.width < 1 ? from : to.cropped(to: edge).composited(over: from)
        }
    }
}

/// Lookup tables for green screen, one per setting.
private final class KeyCubes: @unchecked Sendable {
    static let shared = KeyCubes()
    static let dimension = 32
    private let lock = NSLock()
    private var cache: [Cutout: Data] = [:]

    func data(for cutout: Cutout) -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[cutout] { return hit }
        let n = Self.dimension, top = Double(n - 1)
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 4)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let c = cutout.key(r: Double(r) / top, g: Double(g) / top, b: Double(b) / top)
                    values += [Float(c.r * c.a), Float(c.g * c.a), Float(c.b * c.a), Float(c.a)]
                }
            }
        }
        if cache.count > 20 { cache.removeAll() }
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        cache[cutout] = data
        return data
    }
}

private extension CIImage {
    func withOpacity(_ value: Double) -> CIImage {
        guard value < 1 else { return self }
        // CIColorMatrix works on unpremultiplied color, so only alpha needs scaling.
        let v = CGFloat(value)
        return applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: v),
        ])
    }

    func stretched(to rect: CGRect) -> CIImage {
        let e = extent
        return transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: rect.width / e.width, y: rect.height / e.height))
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

extension UIFont {
    static func overlay(_ font: TextFont, size: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: .bold)
        let design: UIFontDescriptor.SystemDesign
        switch font {
        case .standard: design = .default
        case .rounded: design = .rounded
        case .serif: design = .serif
        case .mono: design = .monospaced
        }
        guard let descriptor = base.fontDescriptor.withDesign(design) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }
}

extension UIColor {
    convenience init(hex: String) {
        let v = UInt32(hex, radix: 16) ?? 0xFFFFFF
        self.init(red: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}
