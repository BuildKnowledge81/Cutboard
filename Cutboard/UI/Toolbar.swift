import CoreImage
import SwiftUI

// MARK: Toolbar

/// Every tool in one row that slides sideways, like the editor in Photos. Beside the picture on a
/// phone held sideways it's two columns instead.
struct ToolStrip<Content: View>: View {
    let sideways: Bool
    var onBack: (() -> Void)?
    var onDelete: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        if sideways {
            VStack(spacing: 0) {
                if onBack != nil || onDelete != nil {
                    HStack {
                        back
                        Spacer()
                        delete
                    }
                    .padding(.horizontal, 6)
                }
                ScrollView(.vertical) {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 4) { content }.padding(6)
                }
            }
        } else {
            HStack(spacing: 0) {
                back
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) { content }.padding(.horizontal, 6)
                }
                .accessibilityIdentifier("tools")
                delete
            }
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var back: some View {
        if let onBack {
            Button(action: onBack) {
                Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("All tools")
        }
    }

    @ViewBuilder
    private var delete: some View {
        if let onDelete {
            Button(action: onDelete) {
                Image(systemName: "trash").font(.title3).foregroundStyle(.red).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Delete")
        }
    }
}

struct ToolButton: View {
    let title: String
    let icon: String
    var on = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, _ icon: String, on: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.on = on
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 21)).frame(height: 26)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            // Wide enough that the last one is cut in half, which shows there's more to slide to.
            .frame(width: 66, height: 60)
            .contentShape(Rectangle())
            .foregroundStyle(on ? Color.yellow : Color.white)
            .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Big labelled buttons inside a card.
struct ToolGrid<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 110), spacing: 10, alignment: .top)], alignment: .leading, spacing: 14) { content }
            .padding(.top, 4)
    }
}

struct GridTool: View {
    let title: String
    let icon: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, _ icon: String, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 22))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text(title).font(.caption).multilineTextAlignment(.center).lineLimit(2)
            }
            .foregroundStyle(Color.white)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Card contents

/// Wraps onto the next line instead of running off the edge.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 0

    private func place(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width + 0.5 { // sizes get rounded to whole pixels
                x = 0
                y += line + lineSpacing
                line = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            widest = max(widest, x - spacing)
            line = max(line, size.height)
        }
        return (points, CGSize(width: widest, height: y + line))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Claims the full width it wrapped to, so it's given that same width when drawn.
        let size = place(subviews, width: proposal.width ?? .infinity).size
        guard let width = proposal.width, width.isFinite else { return size }
        return CGSize(width: max(width, size.width), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, p) in zip(subviews, place(subviews, width: bounds.width).points) {
            view.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }
}

/// Small rounded buttons that wrap when there isn't room.
struct ButtonFlow<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) { content }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .font(.footnote.weight(.medium))
    }
}

/// The standard iPhone segmented control, for a few choices that all fit.
struct Segments<T: Hashable>: View {
    let title: String
    let options: [T]
    let selected: T
    let label: (T) -> String
    let onPick: (T) -> Void

    var body: some View {
        Picker(title, selection: Binding(get: { selected }, set: { if $0 != selected { onPick($0) } })) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// A sideways row of picture or symbol tiles.
struct TileRow<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) { content }.padding(.vertical, 3).padding(.horizontal, 3)
        }
    }
}

struct Tile<Face: View>: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let face: Face
    private let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                face.frame(width: 66, height: 66)
                    .background(Color(uiColor: .tertiarySystemFill))
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected ? Color.yellow : Color.clear, lineWidth: 3))
                Text(title).font(.caption2.weight(selected ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(selected ? Color.yellow : Color.white)
            }
            .frame(width: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct IconTile: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Tile(title: title, selected: selected, action: action) {
            Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Color.white)
        }
    }
}

struct PictureTile: View {
    let title: String
    let image: UIImage?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Tile(title: title, selected: selected, action: action) {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.clear }
        }
    }
}

// MARK: Previews

/// The current frame with every filter and effect on it, so they can be picked by eye.
@MainActor
final class LookPreviews: ObservableObject {
    @Published private(set) var filters: [FilterPreset: UIImage] = [:]
    @Published private(set) var effects: [EffectKind: UIImage] = [:]
    private var loaded = ""

    func load(_ clip: Clip, at source: Double, project: UUID) async {
        let key = "\(clip.id)|\(Int(source * 2))"
        guard key != loaded, let frame = try? await Tracker.frame(url: MediaStore.url(clip.fileName, in: project), at: source) else { return }
        let made = await Task.detached(priority: .userInitiated) { LookPreviews.render(frame, clip) }.value
        guard !Task.isCancelled else { return }
        loaded = key
        filters = made.0
        effects = made.1
    }

    private nonisolated static func render(_ frame: CGImage, _ clip: Clip) -> ([FilterPreset: UIImage], [EffectKind: UIImage]) {
        let context = CIContext(options: [.cacheIntermediates: false]), side: CGFloat = 160
        let whole = CIImage(cgImage: frame), k = side / min(whole.extent.width, whole.extent.height)
        let big = whole.transformed(by: CGAffineTransform(scaleX: k, y: k)), box = CGRect(x: 0, y: 0, width: side, height: side)
        let picture = big.transformed(by: CGAffineTransform(translationX: side / 2 - big.extent.midX, y: side / 2 - big.extent.midY)).cropped(to: box)
        func image(_ drawn: CIImage) -> UIImage? { context.createCGImage(drawn, from: box).map { UIImage(cgImage: $0) } }
        var filters: [FilterPreset: UIImage] = [:], effects: [EffectKind: UIImage] = [:]
        var plain = clip
        plain.presetStrength = nil
        for preset in FilterPreset.allCases {
            plain.preset = preset
            filters[preset] = image(Compositor.graded(picture, plain))
        }
        // A moment where the bursts of the glitch effect are on.
        let busy = (0..<200).first { Chance.value($0 / 3, 1) < 0.5 } ?? 0
        for kind in EffectKind.allCases {
            let t = kind == .glitch ? (Double(busy) + 0.5) / 12 : 0.1
            effects[kind] = image(Effects.apply(ClipEffect(kind: kind, strength: 0.8), to: picture, at: t))
        }
        return (filters, effects)
    }
}

extension TransitionKind {
    var icon: String {
        switch self {
        case .none: return "nosign"
        case .dissolve: return "circle.lefthalf.filled"
        case .black: return "moon.fill"
        case .slide: return "arrow.left"
        case .wipe: return "rectangle.lefthalf.filled"
        case .white: return "bolt.fill"
        case .push: return "arrow.up"
        case .zoom: return "plus.magnifyingglass"
        case .blur: return "drop.fill"
        case .spin: return "arrow.clockwise"
        case .circle: return "circle"
        case .glitch: return "waveform.path"
        }
    }
}

extension VoiceKind {
    var icon: String {
        switch self {
        case .deep: return "arrow.down"
        case .high: return "arrow.up"
        case .robot: return "cpu"
        case .echo: return "repeat"
        case .phone: return "phone.fill"
        case .cave: return "mountain.2.fill"
        }
    }
}

extension SoundEffect {
    var icon: String {
        switch self {
        case .whoosh: return "wind"
        case .pop: return "circle.fill"
        case .ding: return "bell.fill"
        case .click: return "hand.tap.fill"
        case .boom: return "burst.fill"
        case .riser: return "chart.line.uptrend.xyaxis"
        case .sparkle: return "sparkles"
        case .bleep: return "speaker.slash.fill"
        case .buzzer: return "xmark.circle.fill"
        case .shutter: return "camera.fill"
        }
    }
}
