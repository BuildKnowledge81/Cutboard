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
    var table: ColorTables.Entry?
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
    let frame: ScreenFrame?

    init(timeRange: CMTimeRange, layers: [ClipLayer], transition: TransitionKind,
         texts: [TextLayer], overlays: [OverlayLayer], background: CanvasBackground, frame: ScreenFrame?) {
        self.timeRange = timeRange
        self.layers = layers
        self.transition = transition
        self.texts = texts
        self.overlays = overlays
        self.background = background
        self.frame = frame
        let tracks = layers.map(\.trackID) + overlays.filter { $0.still == nil }.map(\.trackID)
        requiredSourceTrackIDs = tracks.map { NSNumber(value: $0) }
        super.init()
    }
}

/// Draws every output frame, for both the preview and the export.
final class Compositor: NSObject, AVVideoCompositing {
    /// Drawing engine shared by all compositors. Once the phone has refused it work, for example because
    /// the app was in the background, it can stay broken, so exports start with a new one.
    private final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var context = CIContext(options: [.cacheIntermediates: false])
        var current: CIContext { lock.withLock { context } }
        func renew() {
            let fresh = CIContext(options: [.cacheIntermediates: false])
            lock.withLock { context = fresh }
        }
    }
    private static let engine = Engine()
    static func renewEngine() { engine.renew() }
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
                Self.engine.current.render(frame, to: output, bounds: CGRect(origin: .zero, size: size),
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
            return draw(layer, CIImage(cvPixelBuffer: buffer), at: t, size: size, instruction)
        }
        var result: CIImage
        if images.count == 2 {
            let range = instruction.timeRange
            let p = min(max((t - range.start.seconds) / max(range.duration.seconds, 1e-6), 0), 1)
            result = blend(images[0], images[1], instruction.transition, p, bounds, at: t)
        } else {
            result = images.first ?? CIImage(color: .black).cropped(to: bounds)
        }
        for overlay in instruction.overlays where overlay.item.isActive(at: t) {
            guard let picture = overlay.still ?? source(overlay.trackID).map({
                CIImage(cvPixelBuffer: $0).oriented(overlay.orientation)
            }) else { continue }
            result = place(overlay, picture, at: t, canvas: size, over: result)
        }
        for text in instruction.texts {
            let opacity = text.overlay.opacity(at: t)
            if opacity > 0, let picture = text.image(at: t) {
                result = animate(text.overlay, picture, at: t, canvas: size).withOpacity(opacity).composited(over: result)
            }
        }
        return result.cropped(to: bounds)
    }

    private static func animate(_ text: TextOverlay, _ image: CIImage, at t: Double, canvas: CGSize) -> CIImage {
        let p = text.progress(at: t)
        guard p < 1 else { return image }
        let eased = 1 - (1 - p) * (1 - p)
        switch text.animation {
        case .none, .fade, .typewriter:
            return image
        case .pop:
            return Effects.scaled(image, 0.6 + 0.4 * eased)
        case .zoom:
            return Effects.scaled(image, 1.8 - 0.8 * eased)
        case .bounce:
            // Overshoots once, then settles.
            return Effects.scaled(image, 0.3 + 0.7 * p + 0.25 * sin(.pi * p))
        case .slide:
            return image.transformed(by: CGAffineTransform(translationX: 0, y: -(1 - eased) * canvas.height * 0.06))
        }
    }

    private static func place(_ overlay: OverlayLayer, _ picture: CIImage, at t: Double, canvas: CGSize, over below: CIImage) -> CIImage {
        let item = overlay.item, style = item.style, shown = item.entranceProgress(at: t)
        var pose = item.pose(at: item.sourceTime(at: t)), opacity = item.opacity
        switch style.entrance {
        case .none: break
        case .fade: opacity *= shown
        case .pop:
            pose.scale *= 0.3 + 0.7 * shown
            opacity *= shown
        case .slide:
            pose.y += (1 - shown) * 0.2
            opacity *= shown
        case .spin:
            pose.rotation -= (1 - shown) * 180
            pose.scale *= max(shown, 0.02)
        }
        var image = cut(picture, item.cutout)
        if item.flipped { image = image.oriented(.upMirrored) }
        if let tint = style.tintHex {
            image = CIImage(color: CIColor(color: UIColor(hex: tint))).cropped(to: image.extent)
                .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: image])
        }
        let w = max(overlay.size.width * pose.scale, 1), h = max(overlay.size.height * pose.scale, 1), side = min(w, h)
        var rect = CGRect(x: -w / 2, y: -h / 2, width: w, height: h), corner = CGFloat(0)
        image = image.stretched(to: rect)
        switch style.shape {
        case .square: break
        case .rounded: corner = side * 0.14
        case .circle:
            rect = CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
            corner = side / 2
        }
        if style.shape != .square {
            image = image.applyingFilter("CISourceInCompositing", parameters: [
                kCIInputBackgroundImageKey: Effects.roundedRect(rect, corner)]).cropped(to: rect)
        }
        if style.border {
            let line = max(side * 0.025, 1)
            let ring = Effects.roundedRect(rect.insetBy(dx: -line, dy: -line), corner + (corner > 0 ? line : 0))
                .applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: Effects.roundedRect(rect, corner)])
            image = image.composited(over: ring)
        }
        if style.shadow, style.blend == .normal { image = image.composited(over: Effects.shadow(of: image, side * 0.04)) }
        image = image.transformed(by: CGAffineTransform(rotationAngle: -pose.rotation * .pi / 180)
                .concatenating(CGAffineTransform(translationX: pose.x * canvas.width, y: (1 - pose.y) * canvas.height)))
            .withOpacity(opacity)
        let filter: String
        switch style.blend {
        case .normal: return image.composited(over: below)
        case .screen: filter = "CIScreenBlendMode"
        case .multiply: filter = "CIMultiplyBlendMode"
        case .soft: filter = "CISoftLightBlendMode"
        }
        return image.applyingFilter(filter, parameters: [kCIInputBackgroundImageKey: below])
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
                             _ instruction: RenderInstruction) -> CIImage {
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
        image = graded(image, clip, table: layer.table, at: t)

        // Hidden areas go on after color, so no filter can bring detail back.
        for blur in clip.blurs where blur.isActive(at: sourceTime) {
            image = hide(blur, in: image, rect: ciRect(place.toCanvas(blur.rect(at: sourceTime)), size))
        }

        // After hiding, so an effect can only ever move or bend what is already covered.
        if let effect = clip.effect { image = Effects.apply(effect, to: image, at: t) }

        var backdrop: CIImage
        switch instruction.background {
        case .black: backdrop = CIImage(color: .black).cropped(to: bounds)
        case .white: backdrop = CIImage(color: .white).cropped(to: bounds)
        case .blurred:
            let scale = max(size.width / frame.width, size.height / frame.height)
            let fill = CGRect(x: size.width / 2 - frame.width * scale / 2, y: size.height / 2 - frame.height * scale / 2,
                              width: frame.width * scale, height: frame.height * scale)
            backdrop = image.stretched(to: fill).clampedToExtent()
                .applyingGaussianBlur(sigma: min(size.width, size.height) * 0.04).cropped(to: bounds)
        case .sunset, .ocean, .forest, .candy, .night:
            let colors = instruction.background.gradient ?? ("000000", "000000")
            let f = CIFilter.smoothLinearGradient()
            f.point0 = CGPoint(x: 0, y: size.height)
            f.point1 = CGPoint(x: size.width, y: 0)
            f.color0 = CIColor(color: UIColor(hex: colors.0))
            f.color1 = CIColor(color: UIColor(hex: colors.1))
            backdrop = (f.outputImage ?? CIImage(color: .black)).cropped(to: bounds)
        }
        if let style = instruction.frame {
            let side = min(frame.width, frame.height)
            image = image.applyingFilter("CISourceInCompositing", parameters: [
                kCIInputBackgroundImageKey: Effects.roundedRect(frame, side * style.corner)]).cropped(to: frame)
            if style.shadow { backdrop = Effects.shadow(of: image, min(size.width, size.height) * 0.025).composited(over: backdrop) }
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
    static func graded(_ input: CIImage, _ clip: Clip, table: ColorTables.Entry? = nil, at t: Double = 0) -> CIImage {
        let a = clip.adjustments, extent = input.extent
        var image = input
        if a.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = image
            f.ev = Float(a.exposure)
            image = f.outputImage ?? image
        }
        if a.brightness != 0 || a.contrast != 1 || a.saturation != 1 {
            let f = CIFilter.colorControls()
            f.inputImage = image
            f.brightness = Float(a.brightness)
            f.contrast = Float(a.contrast)
            f.saturation = Float(a.saturation)
            image = f.outputImage ?? image
        }
        if a.warmth != 0 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = image
            f.neutral = CIVector(x: 6500 + a.warmth * 2500, y: 0)
            f.targetNeutral = CIVector(x: 6500, y: 0)
            image = f.outputImage ?? image
        }
        image = toned(image, clip.tone)
        let strength = clip.presetStrength ?? 1
        if clip.preset != .none { image = Effects.mix(image, filtered(image, clip.preset), strength) }
        if let table {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = image
            f.cubeDimension = Float(table.size)
            f.cubeData = table.data
            f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            image = Effects.mix(image, f.outputImage ?? image, strength)
        }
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
        if clip.tone.grain > 0 { image = Effects.grain(image, clip.tone.grain, at: t) }
        return image.cropped(to: extent)
    }

    private static func toned(_ input: CIImage, _ tone: Tone) -> CIImage {
        var image = input
        if tone.highlights != 0 || tone.shadows != 0 || tone.fade != 0 {
            image = image.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: tone.fade * 0.14),
                "inputPoint1": CIVector(x: 0.25, y: 0.25 + tone.shadows * 0.13 + tone.fade * 0.06),
                "inputPoint2": CIVector(x: 0.5, y: 0.5),
                "inputPoint3": CIVector(x: 0.75, y: 0.75 + tone.highlights * 0.13),
                "inputPoint4": CIVector(x: 1, y: 1),
            ])
        }
        if tone.tint != 0 { image = scaled(image, 1 + 0.08 * tone.tint, 1 - 0.14 * tone.tint, 1 + 0.08 * tone.tint) }
        return image
    }

    private static func scaled(_ image: CIImage, _ r: Double, _ g: Double, _ b: Double) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0)])
    }

    private static func filtered(_ image: CIImage, _ preset: FilterPreset) -> CIImage {
        func controls(_ saturation: Double, _ contrast: Double, _ brightness: Double = 0) -> CIImage {
            image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: saturation, kCIInputContrastKey: contrast, kCIInputBrightnessKey: brightness])
        }
        /// Bends each channel's curve: shadow, dark, middle, light, white.
        func curve(_ picture: CIImage, _ y: [Double]) -> CIImage {
            var points: [String: Any] = [:]
            for (n, v) in y.enumerated() { points["inputPoint\(n)"] = CIVector(x: CGFloat(n) * 0.25, y: v) }
            return picture.applyingFilter("CIToneCurve", parameters: points)
        }
        switch preset {
        case .none: return image
        case .vivid: return controls(1.35, 1.08)
        case .chrome: return image.applyingFilter("CIPhotoEffectChrome")
        case .fade: return image.applyingFilter("CIPhotoEffectFade")
        case .instant: return image.applyingFilter("CIPhotoEffectInstant")
        case .process: return image.applyingFilter("CIPhotoEffectProcess")
        case .transfer: return image.applyingFilter("CIPhotoEffectTransfer")
        case .sepia: return image.applyingFilter("CISepiaTone")
        case .mono: return image.applyingFilter("CIPhotoEffectMono")
        case .noir: return image.applyingFilter("CIPhotoEffectNoir")
        case .golden: return scaled(controls(1.15, 1.03), 1.14, 1.02, 0.78)
        case .frost: return scaled(controls(0.9, 1.05), 0.86, 1.0, 1.18)
        case .teal:
            // Blue-green shadows with warm highlights, the usual film look.
            let one = CIVector(x: 0, y: 1, z: 0, w: 0)
            return controls(1.15, 1.06).applyingFilter("CIColorPolynomial", parameters: [
                "inputRedCoefficients": CIVector(x: 0, y: 0.72, z: 0.42, w: -0.1),
                "inputGreenCoefficients": one,
                "inputBlueCoefficients": CIVector(x: 0.025, y: 1.18, z: -0.36, w: 0),
                "inputAlphaCoefficients": one])
        case .matte: return curve(controls(0.8, 1), [0.1, 0.3, 0.52, 0.74, 0.92])
        case .rose: return scaled(controls(1.05, 0.98, 0.01), 1.14, 0.92, 1.02)
        case .dusk: return scaled(curve(controls(0.85, 1), [0.02, 0.18, 0.4, 0.66, 0.9]), 0.92, 0.9, 1.2)
        case .punch: return curve(controls(1.25, 1), [0, 0.17, 0.5, 0.83, 1])
        }
    }

    private static func blend(_ from: CIImage, _ to: CIImage, _ kind: TransitionKind, _ p: Double, _ bounds: CGRect,
                              at t: Double) -> CIImage {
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
        case .white:
            let white = CIImage(color: .white).cropped(to: bounds)
            return p < 0.5 ? from.withOpacity(1 - p * 2).composited(over: white)
                           : to.withOpacity(p * 2 - 1).composited(over: white)
        case .push:
            let y = bounds.height * CGFloat(p * p * (3 - 2 * p))
            return to.transformed(by: CGAffineTransform(translationX: 0, y: y - bounds.height))
                .composited(over: from.transformed(by: CGAffineTransform(translationX: 0, y: y)))
                .composited(over: black)
        case .zoom:
            // Flies into the first clip and lands in the second.
            let near = Effects.scaled(from, 1 + CGFloat(p * p) * 1.5), far = Effects.scaled(to, 1 + CGFloat((1 - p) * (1 - p)) * 0.5)
            return far.withOpacity(min(max((p - 0.3) / 0.4, 0), 1)).composited(over: near)
        case .blur:
            let sigma = min(bounds.width, bounds.height) * 0.06 * CGFloat(sin(.pi * p))
            let mixed = to.withOpacity(p).composited(over: from).cropped(to: bounds)
            return sigma < 0.5 ? mixed : mixed.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: bounds)
        case .spin:
            let turning = p < 0.5 ? from : to, q = CGFloat(p < 0.5 ? p * 2 : (1 - p) * 2)
            let angle = (p < 0.5 ? -1 : 1) * q * q * .pi / 2
            return Effects.scaled(turning, 1 + q * 1.2, turned: angle).composited(over: black)
        case .circle:
            let f = CIFilter.radialGradient(), reach = hypot(bounds.width, bounds.height) / 2 * CGFloat(p)
            f.center = CGPoint(x: bounds.midX, y: bounds.midY)
            f.radius0 = Float(max(reach - 1, 0))
            f.radius1 = Float(reach + 1)
            f.color0 = .white
            f.color1 = .black
            let blend = CIFilter.blendWithMask()
            blend.inputImage = to
            blend.backgroundImage = from
            blend.maskImage = f.outputImage?.cropped(to: bounds)
            return blend.outputImage ?? to
        case .glitch:
            return Effects.glitch(p < 0.5 ? from : to, 1, at: t)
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
