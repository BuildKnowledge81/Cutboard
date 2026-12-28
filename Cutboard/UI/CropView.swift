import SwiftUI

/// Crop, rotate and flip one clip by dragging the edges of the picture.
struct CropView: View {
    let clip: Clip
    let source: URL
    let time: Double
    let onDone: (_ crop: NRect, _ turns: Int, _ flipped: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    /// In source coordinates, so rotating and flipping don't disturb it.
    @State private var crop: NRect
    @State private var turns: Int
    @State private var flipped: Bool
    @State private var shape = Shape.free
    @State private var base: NRect?

    enum Shape: String, CaseIterable {
        case free = "Free", original = "Original", portrait = "9:16", feed = "4:5", square = "1:1", wide = "16:9"
    }

    init(clip: Clip, source: URL, time: Double, onDone: @escaping (NRect, Int, Bool) -> Void) {
        self.clip = clip
        self.source = source
        self.time = time
        self.onDone = onDone
        _crop = State(initialValue: clip.crop)
        _turns = State(initialValue: clip.quarterTurns)
        _flipped = State(initialValue: clip.flipped)
    }

    private var place: Placement { .oriented(turns: turns, flipped: flipped) }
    /// Width / height of the whole upright picture.
    private var pictureRatio: Double {
        let r = clip.sourceWidth / max(clip.sourceHeight, 1)
        return turns % 2 == 0 ? r : 1 / r
    }
    /// Locked shape in normalized units, or nil when free.
    private var ratio: Double? {
        switch shape {
        case .free: return nil
        case .original: return 1
        case .portrait: return 9.0 / 16 / pictureRatio
        case .feed: return 4.0 / 5 / pictureRatio
        case .square: return 1 / pictureRatio
        case .wide: return 16.0 / 9 / pictureRatio
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Reset") {
                    crop = .full
                    turns = 0
                    flipped = false
                    shape = .free
                }
                Spacer()
                Button("Done") {
                    onDone(crop, turns, flipped)
                    dismiss()
                }
                .bold()
            }
            .padding(.horizontal)
            GeometryReader { geo in editor(geo.size) }
                .padding(24)
            HStack(spacing: 16) {
                Button { turn() } label: { Image(systemName: "rotate.right").frame(width: 40, height: 40) }
                    .accessibilityLabel("Rotate")
                Button { flipped.toggle() } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right").frame(width: 40, height: 40)
                }
                .accessibilityLabel("Flip")
                Chips(options: Shape.allCases, selected: shape, label: { $0.rawValue }) { picked in
                    shape = picked
                    if let ratio { crop = place.toSource(CropMath.fitted(ratio: ratio, around: place.toCanvas(crop))) }
                }
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 12)
        .background(Color.black.ignoresSafeArea())
        .task {
            if let cg = try? await Tracker.frame(url: source, at: time) { image = UIImage(cgImage: cg) }
        }
    }

    private func turn() {
        turns = (turns + 1) % 4
        shape = .free
    }

    private func editor(_ room: CGSize) -> some View {
        let w = max(min(room.width, room.height * pictureRatio), 1), size = CGSize(width: w, height: w / pictureRatio)
        let r = place.toCanvas(crop)
        let box = CGRect(x: r.x * size.width, y: r.y * size.height, width: r.w * size.width, height: r.h * size.height)
        return ZStack(alignment: .topLeading) {
            picture(size)
            // Darken what gets cut away.
            Path { p in
                p.addRect(CGRect(origin: .zero, size: size))
                p.addRect(box)
            }
            .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            Path { p in
                for i in 1...2 {
                    let f = CGFloat(i) / 3
                    p.move(to: CGPoint(x: box.minX + box.width * f, y: box.minY))
                    p.addLine(to: CGPoint(x: box.minX + box.width * f, y: box.maxY))
                    p.move(to: CGPoint(x: box.minX, y: box.minY + box.height * f))
                    p.addLine(to: CGPoint(x: box.maxX, y: box.minY + box.height * f))
                }
            }
            .stroke(Color.white.opacity(base == nil ? 0.25 : 0.7), lineWidth: 0.5)
            .allowsHitTesting(false)
            Rectangle().fill(Color.white.opacity(0.001))
                .overlay(Rectangle().stroke(Color.white, lineWidth: 1.5))
                .frame(width: box.width, height: box.height)
                .offset(x: box.minX, y: box.minY)
                .gesture(drag([], size))
            if ratio == nil {
                edge(.left, CGPoint(x: box.minX, y: box.midY), size)
                edge(.right, CGPoint(x: box.maxX, y: box.midY), size)
                edge(.top, CGPoint(x: box.midX, y: box.minY), size)
                edge(.bottom, CGPoint(x: box.midX, y: box.maxY), size)
            }
            corner([.left, .top], CGPoint(x: box.minX, y: box.minY), size)
            corner([.right, .top], CGPoint(x: box.maxX, y: box.minY), size)
            corner([.left, .bottom], CGPoint(x: box.minX, y: box.maxY), size)
            corner([.right, .bottom], CGPoint(x: box.maxX, y: box.maxY), size)
        }
        .frame(width: size.width, height: size.height)
        .position(x: room.width / 2, y: room.height / 2)
    }

    private func picture(_ size: CGSize) -> some View {
        let sideways = turns % 2 == 1
        return Group {
            if let image { Image(uiImage: image).resizable() } else { Color(white: 0.15) }
        }
        .frame(width: sideways ? size.height : size.width, height: sideways ? size.width : size.height)
        .rotationEffect(.degrees(Double(turns) * 90))
        .scaleEffect(x: flipped ? -1 : 1, y: 1)
        .frame(width: size.width, height: size.height)
    }

    private func corner(_ grip: CropGrip, _ at: CGPoint, _ size: CGSize) -> some View {
        Circle().fill(Color.white).frame(width: 16, height: 16).frame(width: 48, height: 48)
            .contentShape(Rectangle()).position(at).gesture(drag(grip, size))
    }

    private func edge(_ grip: CropGrip, _ at: CGPoint, _ size: CGSize) -> some View {
        let upright = grip == .left || grip == .right
        return Capsule().fill(Color.white).frame(width: upright ? 5 : 30, height: upright ? 30 : 5).frame(width: 44, height: 44)
            .contentShape(Rectangle()).position(at).gesture(drag(grip, size))
    }

    private func drag(_ grip: CropGrip, _ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { g in
                if base == nil { base = place.toCanvas(crop) }
                guard let base else { return }
                crop = place.toSource(CropMath.drag(base, grip, dx: g.translation.width / size.width,
                                                    dy: g.translation.height / size.height, ratio: ratio))
            }
            .onEnded { _ in base = nil }
    }
}
