import UIKit

/// Draws arrows and shapes in white; the overlay's color is applied when rendering.
enum ShapeDrawer {
    static let side = 600.0

    static func image(_ kind: ShapeKind) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            UIColor.white.set()
            let path = UIBezierPath()
            path.lineWidth = 52
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            func line(_ points: [(Double, Double)]) {
                for (n, p) in points.enumerated() {
                    let at = CGPoint(x: p.0 * side, y: p.1 * side)
                    if n == 0 { path.move(to: at) } else { path.addLine(to: at) }
                }
            }
            switch kind {
            case .arrow:
                line([(0.08, 0.5), (0.9, 0.5)])
                line([(0.62, 0.22), (0.9, 0.5), (0.62, 0.78)])
                path.stroke()
            case .line:
                line([(0.06, 0.5), (0.94, 0.5)])
                path.stroke()
            case .check:
                line([(0.12, 0.54), (0.4, 0.82), (0.9, 0.2)])
                path.lineWidth = 76
                path.stroke()
            case .cross:
                line([(0.16, 0.16), (0.84, 0.84)])
                line([(0.84, 0.16), (0.16, 0.84)])
                path.lineWidth = 76
                path.stroke()
            case .circle:
                let ring = UIBezierPath(ovalIn: CGRect(x: 30, y: 30, width: side - 60, height: side - 60))
                ring.lineWidth = 36
                ring.stroke()
            case .box:
                let box = UIBezierPath(roundedRect: CGRect(x: 30, y: 30, width: side - 60, height: side - 60), cornerRadius: 50)
                box.lineWidth = 36
                box.stroke()
            case .star:
                line((0..<10).map { n in
                    let reach = n % 2 == 0 ? 0.47 : 0.2, angle = Double(n) * .pi / 5 - .pi / 2
                    return (0.5 + reach * cos(angle), 0.53 + reach * sin(angle))
                })
                path.close()
                path.fill()
            case .heart:
                path.move(to: CGPoint(x: 0.5 * side, y: 0.92 * side))
                path.addCurve(to: CGPoint(x: 0.5 * side, y: 0.26 * side), controlPoint1: CGPoint(x: -0.22 * side, y: 0.45 * side),
                              controlPoint2: CGPoint(x: 0.2 * side, y: -0.12 * side))
                path.addCurve(to: CGPoint(x: 0.5 * side, y: 0.92 * side), controlPoint1: CGPoint(x: 0.8 * side, y: -0.12 * side),
                              controlPoint2: CGPoint(x: 1.22 * side, y: 0.45 * side))
                path.fill()
            }
        }
    }
}
