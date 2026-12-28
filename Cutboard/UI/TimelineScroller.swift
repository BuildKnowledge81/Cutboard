import Combine
import SwiftUI

/// The time under the playhead. Kept apart from `EditorModel` so that playing and scrolling only
/// redraw the few views that show the time, not the whole editor.
@MainActor
final class Playhead: ObservableObject {
    @Published var time = 0.0
}

/// What happens while a clip is picked up and carried along the timeline.
enum LiftEvent {
    /// `time` is the timeline time under the finger; `point` is in the visible timeline area.
    case began(time: Double, point: CGPoint)
    case moved(time: Double, point: CGPoint)
    case ended(cancelled: Bool)
}

/// Native horizontal scrolling with the playhead fixed in the middle.
struct TimelineScroller<Content: View>: UIViewRepresentable {
    let model: EditorModel
    @Binding var scale: CGFloat
    let width: CGFloat
    /// Vertical range of the clip row, where holding still picks a clip up.
    let clipRow: ClosedRange<CGFloat>
    let onLift: (LiftEvent) -> Void
    @ViewBuilder let content: Content

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TimelineScrollView {
        let view = TimelineScrollView()
        let c = context.coordinator
        c.view = view
        view.delegate = c
        view.host.rootView = AnyView(content)
        view.onResize = { [weak c] in c?.showCurrentTime() }
        view.liftPress.addTarget(c, action: #selector(Coordinator.lift(_:)))
        view.accessibilityIdentifier = "timeline"
        view.pinch.addTarget(c, action: #selector(Coordinator.pinch(_:)))
        c.follow = model.playhead.$time.sink { [weak c] in c?.show($0) }
        return view
    }

    func updateUIView(_ view: TimelineScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        view.clipRow = clipRow
        view.locked = model.isRecording
        view.host.rootView = AnyView(content)
        let height = view.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let size = CGSize(width: width, height: height)
        if view.contentSize != size {
            view.host.view.frame = CGRect(origin: .zero, size: size)
            view.contentSize = size
        }
        #if DEBUG
        // Read by the gesture tests.
        view.accessibilityValue = model.project.clips.map { String(format: "%.1f", $0.duration) }.joined(separator: " ")
            + model.project.clips.flatMap(\.blurs).map { String(format: " | blur %.1f-%.1f", $0.start, $0.end) }.joined()
        #endif
        c.showCurrentTime()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: TimelineScroller
        weak var view: TimelineScrollView?
        var follow: AnyCancellable?
        private var pinchBase: CGFloat?
        private var lifting: UIGestureRecognizer?
        private var link: CADisplayLink?
        /// Set while a selected bar, rather than a clip, is being moved.
        private var bar: (anchor: BarAnchor.Anchor, start: Double, end: Double, grabbed: Double, moved: Bool)?

        init(_ parent: TimelineScroller) { self.parent = parent }

        private var userIsScrolling: Bool {
            guard let view else { return false }
            return view.isTracking && view.panGestureRecognizer.state != .possible || view.isDragging || view.isDecelerating
        }

        func showCurrentTime() { show(parent.model.time) }

        func show(_ time: Double) {
            guard let view, !userIsScrolling, lifting == nil else { return }
            let x = CGFloat(time) * parent.scale - view.bounds.width / 2
            if abs(view.contentOffset.x - x) > 0.01 { view.contentOffset.x = x }
        }

        private func time(atOffset x: CGFloat) -> Double {
            Double((x + (view?.bounds.width ?? 0) / 2) / parent.scale)
        }

        // MARK: Scrolling

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { parent.model.pause() }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard userIsScrolling, pinchBase == nil, lifting == nil else { return }
            parent.model.scrub(to: time(atOffset: scrollView.contentOffset.x))
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
            if !willDecelerate { settle() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

        private func settle() { parent.model.seek(to: parent.model.time) }

        // MARK: Zooming

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began:
                pinchBase = parent.scale
                view?.stopScrolling()
            case .changed:
                if let base = pinchBase { parent.scale = min(max(base * g.scale, 6), 300) }
            default:
                pinchBase = nil
            }
        }

        // MARK: Carrying a clip

        @objc func lift(_ g: UIGestureRecognizer) {
            guard let view, lifting == nil || lifting === g else { return }
            switch g.state {
            case .began:
                lifting = g
                view.stopScrolling()
                parent.model.pause()
                let time = Double(g.location(in: view).x / parent.scale)
                if let anchor = view.selectedBar(at: g.location(in: view)), let held = anchor.bar {
                    bar = (anchor, held.start, held.end, time, false)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } else {
                    parent.onLift(.began(time: time, point: visible(g)))
                }
                let link = CADisplayLink(target: self, selector: #selector(carry))
                link.add(to: .main, forMode: .common)
                self.link = link
            case .ended, .cancelled, .failed:
                guard lifting != nil else { return }
                link?.invalidate()
                link = nil
                lifting = nil
                if bar == nil { parent.onLift(.ended(cancelled: g.state != .ended)) }
                bar = nil
                parent.model.seek(to: time(atOffset: view.contentOffset.x))
            default:
                break
            }
        }

        /// Runs every frame while carrying, so holding a clip near an edge keeps scrolling.
        @objc private func carry() {
            guard let view, let g = lifting else { return }
            let point = visible(g), edge: CGFloat = 50, half = view.bounds.width / 2
            let push = point.x < edge ? point.x - edge : max(point.x - (view.bounds.width - edge), 0)
            if push != 0 {
                view.contentOffset.x = min(max(view.contentOffset.x + push / 6, -half), view.contentSize.width - half)
            }
            let time = Double(g.location(in: view).x / parent.scale)
            if bar == nil { parent.onLift(.moved(time: time, point: point)) } else { moveBar(to: time) }
        }

        private func moveBar(to time: Double) {
            guard let now = bar, let held = now.anchor.bar else { return }
            let shift = max(min(time - now.grabbed, held.limit.upperBound - now.end), held.limit.lowerBound - now.start)
            guard abs(now.start + shift - held.start) > 1e-6 else { return }
            if !now.moved {
                bar?.moved = true
                held.onBegin()
            }
            held.onChange(now.start + shift, now.end + shift)
        }

        private func visible(_ g: UIGestureRecognizer) -> CGPoint {
            guard let view else { return .zero }
            let p = g.location(in: view)
            return CGPoint(x: p.x - view.contentOffset.x, y: p.y - view.contentOffset.y)
        }
    }
}

final class TimelineScrollView: UIScrollView {
    let host = UIHostingController(rootView: AnyView(EmptyView()))
    let liftPress = UILongPressGestureRecognizer()
    let pinch = UIPinchGestureRecognizer()
    var clipRow: ClosedRange<CGFloat> = 0...0
    var locked = false
    var onResize: (() -> Void)?
    private var lastSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        alwaysBounceVertical = false
        isDirectionalLockEnabled = true
        delaysContentTouches = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .normal
        panGestureRecognizer.maximumNumberOfTouches = 1
        // Long and still enough that a slow swipe never counts as a hold.
        liftPress.minimumPressDuration = 0.45
        liftPress.allowableMovement = 6
        [liftPress, pinch].forEach(addGestureRecognizer)
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        addSubview(host.view)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastSize else { return }
        lastSize = bounds.size
        // Lets the first and last frame reach the playhead in the middle.
        contentInset = UIEdgeInsets(top: 0, left: bounds.width / 2, bottom: 0, right: bounds.width / 2)
        onResize?()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // A new touch: forget any handle drag the system cut short.
        RangeBar.isDragging = false
        return super.hitTest(point, with: event)
    }

    func stopScrolling() {
        panGestureRecognizer.isEnabled = false
        panGestureRecognizer.isEnabled = true
        setContentOffset(contentOffset, animated: false)
    }

    /// Sliding always scrolls, whatever is under the finger. Holding still on a clip or the selected bar picks it up.
    /// Only a trim handle, or something already picked up, takes a slide for itself.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === pinch { return !locked }
        guard g === panGestureRecognizer || g === liftPress else { return super.gestureRecognizerShouldBegin(g) }
        if locked || RangeBar.isDragging { return false }
        guard g === liftPress else { return super.gestureRecognizerShouldBegin(g) }
        let p = g.location(in: self)
        return clipRow.contains(p.y) && p.x >= 0 && p.x <= contentSize.width || selectedBar(at: p) != nil
    }

    func selectedBar(at point: CGPoint) -> BarAnchor.Anchor? {
        func find(_ v: UIView) -> BarAnchor.Anchor? {
            if let a = v as? BarAnchor.Anchor { return a.convert(a.bounds, to: self).contains(point) ? a : nil }
            return v.subviews.lazy.compactMap(find).first
        }
        return find(host.view)
    }
}
