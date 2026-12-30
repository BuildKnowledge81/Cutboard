import CoreImage
import UIKit

/// Draws a text overlay. Pictures are made when first needed and kept, because texts with
/// moving words need a new one for every word.
struct TextLayer {
    let overlay: TextOverlay
    let canvas: CGSize
    private let key: String

    private final class Box {
        let image: CIImage
        init(_ image: CIImage) { self.image = image }
    }
    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 150
        return cache
    }()

    init?(_ overlay: TextOverlay, canvas: CGSize) {
        guard !overlay.text.isEmpty else { return nil }
        self.overlay = overlay
        self.canvas = canvas
        key = [overlay.text, "\(overlay.size)", overlay.colorHex, overlay.font.rawValue, "\(overlay.hasBackground)",
               "\(overlay.hasOutline)", "\(overlay.glow ?? false)", overlay.wordStyle?.rawValue ?? "", overlay.highlightHex ?? "",
               "\(Int(canvas.width))x\(Int(canvas.height))"].joined(separator: "\u{1}")
    }

    /// The text at timeline time `t`, in its place on the canvas.
    func image(at t: Double) -> CIImage? {
        var typed: Int?, word: Int?
        if overlay.animation == .typewriter { typed = overlay.typed(at: t) }
        if overlay.wordStyle != nil { word = overlay.spokenWord(at: t) }
        let name = "\(key)\u{1}\(typed ?? -1)\u{1}\(word ?? -1)" as NSString
        let drawn: CIImage
        if let hit = Self.cache.object(forKey: name) {
            drawn = hit.image
        } else {
            guard let made = draw(typed: typed, word: word) else { return nil }
            Self.cache.setObject(Box(made), forKey: name)
            drawn = made
        }
        let size = drawn.extent.size
        return drawn.transformed(by: CGAffineTransform(
            translationX: (overlay.x * canvas.width - size.width / 2).rounded(),
            y: ((1 - overlay.y) * canvas.height - size.height / 2).rounded()))
    }

    private func draw(typed: Int?, word: Int?) -> CIImage? {
        let points = overlay.size * min(canvas.width, canvas.height), color = UIColor(hex: overlay.colorHex)
        let glows = overlay.glow == true
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let shadow = NSShadow()
        if glows {
            shadow.shadowColor = color
            shadow.shadowBlurRadius = points * 0.3
        } else {
            shadow.shadowColor = UIColor.black.withAlphaComponent(overlay.hasBackground ? 0 : 0.6)
            shadow.shadowBlurRadius = points * 0.12
            shadow.shadowOffset = CGSize(width: 0, height: points * 0.04)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.overlay(overlay.font, size: points),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
            .shadow: shadow,
        ]
        if overlay.hasOutline {
            attributes[.strokeColor] = overlay.colorHex == "000000" ? UIColor.white : UIColor.black
            attributes[.strokeWidth] = -5 // negative: fill and stroke
        }
        let text = overlay.text, string = NSMutableAttributedString(string: text, attributes: attributes)
        /// Invisible letters still take up room, so nothing jumps as they appear.
        func hide(from index: String.Index) {
            let range = NSRange(index..<text.endIndex, in: text)
            string.addAttributes([.foregroundColor: UIColor.clear, .strokeColor: UIColor.clear], range: range)
            string.removeAttribute(.shadow, range: range)
        }
        if let word {
            let words = overlay.wordRanges
            if words.indices.contains(word) {
                switch overlay.wordStyle {
                case .highlight:
                    string.addAttribute(.foregroundColor, value: UIColor(hex: overlay.highlightHex ?? "FFD60A"), range: NSRange(words[word], in: text))
                case .reveal: hide(from: words[word].upperBound)
                case nil: break
                }
            }
        }
        if let typed, typed < text.count { hide(from: text.index(text.startIndex, offsetBy: typed)) }

        let bounds = string.boundingRect(with: CGSize(width: canvas.width * 0.94, height: canvas.height),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let pad = points * (glows ? 0.6 : 0.35)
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
            for _ in 0..<(glows ? 2 : 1) {
                string.draw(with: CGRect(x: pad, y: pad, width: ceil(bounds.width), height: ceil(bounds.height)),
                            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            }
        }
        return drawn.cgImage.map { CIImage(cgImage: $0) }
    }
}
