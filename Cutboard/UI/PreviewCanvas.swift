import AVFoundation
import SwiftUI

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {}
}

/// The picture, plus handles for whatever is selected.
struct PreviewCanvas: View {
    @ObservedObject var model: EditorModel
    @State private var panBase: Clip?
    @State private var zoomBase: Double?

    var body: some View {
        GeometryReader { geo in
            let size = fitted(in: geo.size)
            ZStack {
                PlayerSurface(player: model.player)
                    .contentShape(Rectangle())
                    .gesture(pan(size))
                    .simultaneousGesture(pinch)
                    .onTapGesture { model.selection = .none }
                handles(size)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }

    private func fitted(in box: CGSize) -> CGSize {
        let ratio = CGFloat(model.project.canvasRatio)
        let width = min(box.width, box.height * ratio)
        return CGSize(width: max(width, 1), height: max(width / ratio, 1))
    }

    @ViewBuilder
    private func handles(_ size: CGSize) -> some View {
        if model.isPlaying {
            EmptyView()
        } else if let (i, j) = model.selectedBlur, model.project.clipIndex(at: model.time) == i {
            let clip = model.project.clips[i], blur = clip.blurs[j]
            let s = model.project.sourceTime(clip: i, at: model.time)
            let place = model.project.placement(of: clip)
            if blur.isActive(at: s) {
                BoxHandles(rect: place.toCanvas(blur.rect(at: s)), canvas: size, ellipse: blur.shape == .ellipse) { moved in
                    model.updateBlur { $0.setRect(place.toSource(moved).clamped(), at: s) }
                }
                .id(blur.id)
            }
        } else if let i = model.selectedOverlayIndex {
            let item = model.project.overlays[i]
            if item.isActive(at: model.time) {
                let s = item.sourceTime(at: model.time), pose = item.pose(at: s)
                let fit = model.project.overlaySize(item, scale: pose.scale)
                OverlayHandle(pose: pose, size: CGSize(width: fit.w * size.width, height: fit.h * size.height), canvas: size) { new in
                    model.updateOverlay { $0.setPose(new, at: s) }
                }
                .id(item.id)
            }
        } else if let i = model.selectedTextIndex {
            let text = model.project.texts[i]
            if model.time >= text.start, model.time < text.end {
                TextHandle(text: text, canvas: size) { x, y, scale in
                    model.edit {
                        $0.texts[i].x = x
                        $0.texts[i].y = y
                        $0.texts[i].size = min(max(text.size * scale, 0.02), 0.5)
                    }
                }
                .id(text.id)
            }
        }
    }

    // With a clip selected, drag and pinch reframe it.
    private func pan(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { g in
                guard case .clip(let id) = model.selection, let i = model.project.clipIndex(id: id) else { return }
                if panBase == nil {
                    model.checkpoint()
                    panBase = model.project.clips[i]
                }
                guard let base = panBase else { return }
                model.apply {
                    $0.clips[i].offsetX = min(max(base.offsetX + g.translation.width / size.width, -1), 1)
                    $0.clips[i].offsetY = min(max(base.offsetY + g.translation.height / size.height, -1), 1)
                }
            }
            .onEnded { _ in panBase = nil }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { g in
                guard case .clip(let id) = model.selection, let i = model.project.clipIndex(id: id) else { return }
                if zoomBase == nil {
                    model.checkpoint()
                    zoomBase = model.project.clips[i].zoom
                }
                guard let base = zoomBase else { return }
                model.apply { $0.clips[i].zoom = min(max(base * Double(g.magnification), 0.2), 6) }
            }
            .onEnded { _ in zoomBase = nil }
    }
}

/// Movable, resizable box. Reports the new canvas-normalized rect when the finger lifts.
struct BoxHandles: View {
    let rect: NRect
    let canvas: CGSize
    let ellipse: Bool
    let onChange: (NRect) -> Void

    @State private var move = CGSize.zero
    @State private var grow = CGSize.zero

    private var box: CGRect {
        CGRect(x: rect.x * canvas.width + move.width, y: rect.y * canvas.height + move.height,
               width: max(rect.w * canvas.width + grow.width, 16), height: max(rect.h * canvas.height + grow.height, 16))
    }

    var body: some View {
        let f = box
        ZStack {
            Rectangle().fill(Color.white.opacity(0.001))
            if ellipse { Ellipse().stroke(Color.yellow, lineWidth: 2) }
            Rectangle().stroke(Color.yellow.opacity(ellipse ? 0.4 : 1), lineWidth: ellipse ? 1 : 2)
        }
        .frame(width: f.width, height: f.height)
        .gesture(DragGesture(coordinateSpace: .global)
            .onChanged { move = $0.translation }
            .onEnded { _ in finish() })
        .overlay(alignment: .bottomTrailing) {
            Circle().fill(Color.yellow).frame(width: 18, height: 18)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .offset(x: 22, y: 22)
                .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { grow = $0.translation }
                    .onEnded { _ in finish() })
                .accessibilityLabel("Resize")
        }
        .position(x: f.midX, y: f.midY)
    }

    private func finish() {
        let f = box
        move = .zero
        grow = .zero
        onChange(NRect(x: f.minX / canvas.width, y: f.minY / canvas.height,
                       w: f.width / canvas.width, h: f.height / canvas.height))
    }
}

/// Outline of an overlay: drag to move, pinch to resize, twist to rotate.
struct OverlayHandle: View {
    let pose: Pose
    let size: CGSize
    let canvas: CGSize
    let onChange: (Pose) -> Void

    @State private var move = CGSize.zero
    @State private var zoom = 1.0
    @State private var twist = 0.0

    var body: some View {
        Rectangle().fill(Color.white.opacity(0.001))
            .overlay(Rectangle().stroke(Color.yellow, lineWidth: 2))
            .frame(width: max(size.width * zoom, 24), height: max(size.height * zoom, 24))
            .contentShape(Rectangle())
            .rotationEffect(.degrees(pose.rotation + twist))
            .position(x: pose.x * canvas.width + move.width, y: pose.y * canvas.height + move.height)
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { move = $0.translation }
                .onEnded { _ in finish() })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { zoom = Double($0.magnification) }
                .onEnded { _ in finish() })
            .simultaneousGesture(RotateGesture()
                .onChanged { twist = $0.rotation.degrees }
                .onEnded { _ in finish() })
    }

    private func finish() {
        guard move != .zero || zoom != 1 || twist != 0 else { return }
        let new = Pose(x: min(max(pose.x + move.width / canvas.width, -0.5), 1.5),
                       y: min(max(pose.y + move.height / canvas.height, -0.5), 1.5),
                       scale: min(max(pose.scale * zoom, 0.05), 3), rotation: pose.rotation + twist)
        move = .zero
        zoom = 1
        twist = 0
        onChange(new)
    }
}

struct TextHandle: View {
    let text: TextOverlay
    let canvas: CGSize
    let onChange: (_ x: Double, _ y: Double, _ scale: Double) -> Void

    @State private var move = CGSize.zero
    @State private var scale = 1.0

    var body: some View {
        // Invisible copy of the text, just to size the outline.
        Text(text.text)
            .font(.system(size: text.size * min(canvas.width, canvas.height), weight: .bold))
            .multilineTextAlignment(.center)
            .opacity(0)
            .padding(8)
            .frame(maxWidth: canvas.width)
            .fixedSize(horizontal: false, vertical: true)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [5])))
            .contentShape(Rectangle())
            .scaleEffect(scale)
            .position(x: text.x * canvas.width + move.width, y: text.y * canvas.height + move.height)
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { move = $0.translation }
                .onEnded { _ in finish() })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { scale = Double($0.magnification) }
                .onEnded { _ in finish() })
    }

    private func finish() {
        let x = min(max(text.x + move.width / canvas.width, 0), 1)
        let y = min(max(text.y + move.height / canvas.height, 0), 1)
        let s = scale
        move = .zero
        scale = 1
        onChange(x, y, s)
    }
}
