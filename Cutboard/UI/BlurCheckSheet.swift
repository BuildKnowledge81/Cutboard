import SwiftUI

/// What checking the blurs turned up.
struct BlurReport: Identifiable {
    let id = UUID()
    var gaps: [BlurGap]
    /// Blurs over something other than a face or readable words.
    var unjudged: Int
}

extension EditorModel {
    var hasBlurs: Bool { project.clips.contains { !$0.blurs.isEmpty } }

    /// Goes through every clip with a blur and looks for moments the blur misses.
    func checkBlurs() {
        pause()
        let clips = project.clips.filter { !$0.blurs.isEmpty && !$0.isStill }, id = project.id
        guard !clips.isEmpty else {
            notice = hasBlurs ? "Your blurs are on photos, which don't move. What you see is what you get." : "There are no blurs to check yet."
            return
        }
        run("Checking blurs…") { model in
            var report = BlurReport(gaps: [], unjudged: 0)
            for (n, clip) in clips.enumerated() {
                if clips.count > 1 { model.busy = "Checking blurs… clip \(n + 1) of \(clips.count)" }
                let url = MediaStore.url(clip.fileName, in: id)
                let result = try await model.background {
                    BlurChecker.check(clip, try await BlurScanner.scan(url: url, from: clip.trimStart, to: clip.trimEnd, progress: $0))
                }
                report.gaps += result.gaps
                report.unjudged += result.unjudged
            }
            model.blurReport = report
        }
    }

    func cover(_ gaps: [BlurGap]) {
        edit { p in
            for gap in gaps {
                guard let i = p.clipIndex(id: gap.clip) else { continue }
                p.clips[i].blurs.append(BlurChecker.cover(gap, in: p.clips[i]))
            }
        }
    }

    /// Where a gap starts on the timeline.
    func startTime(of gap: BlurGap) -> Double? {
        guard let i = project.clipIndex(id: gap.clip) else { return nil }
        return project.spans[i].start + project.clips[i].localTime(atSource: gap.start)
    }

    func show(_ gap: BlurGap) {
        guard let at = startTime(of: gap) else { return }
        selection = .none
        seek(to: at + 0.01)
    }
}

struct BlurCheckSheet: View {
    @ObservedObject var model: EditorModel
    let report: BlurReport
    /// Runs the check again once this sheet is gone.
    let onAgain: () -> Void
    @State private var covered: Set<UUID> = []
    @Environment(\.dismiss) private var dismiss

    private var slips: [BlurGap] { report.gaps.filter(\.isSlip) }
    private var others: [BlurGap] { report.gaps.filter { !$0.isSlip } }
    private var openSlips: [BlurGap] { slips.filter { !covered.contains($0.id) } }

    var body: some View {
        NavigationStack {
            List {
                if slips.isEmpty {
                    Section {
                        Label("No slips found", systemImage: "checkmark.shield").font(.headline)
                    }
                } else {
                    Section {
                        ForEach(slips) { row($0) }
                        if openSlips.count > 1 {
                            Button("Cover all \(openSlips.count)") { cover(openSlips) }.fontWeight(.semibold)
                        }
                    } header: { Text("The blur misses here") } footer: {
                        Text("These are hidden at one moment and can be seen at another. Tap one to look at it.")
                    }
                }
                if !others.isEmpty {
                    Section {
                        ForEach(others) { row($0) }
                    } header: { Text("Faces with no blur") } footer: {
                        Text("Fine if you meant to leave them. It can also be someone who turned away and came back.")
                    }
                }
                Section {
                    if !covered.isEmpty { Button("Check again", systemImage: "arrow.clockwise") { onAgain(); dismiss() } }
                } footer: {
                    Text(limits)
                }
            }
            .navigationTitle("Blur check")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private var limits: String {
        var text = "This can miss small, turned or fuzzy faces and words, and only looks at videos that have a blur. For anything that really matters, use Solid and watch the finished video slowly too."
        if report.unjudged == 1 {
            text = "1 blur covers something other than a face or readable words, so check it by eye. " + text
        } else if report.unjudged > 1 {
            text = "\(report.unjudged) blurs cover something other than a face or readable words, so check them by eye. " + text
        }
        return text
    }

    private func cover(_ gaps: [BlurGap]) {
        model.cover(gaps)
        covered.formUnion(gaps.map(\.id))
    }

    private func row(_ gap: BlurGap) -> some View {
        HStack(spacing: 12) {
            Button {
                model.show(gap)
                dismiss()
            } label: {
                HStack(spacing: 12) {
                    GapPicture(gap: gap, clip: model.project.clips.first { $0.id == gap.clip }, project: model.project.id)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(gap)).lineLimit(1)
                        Text(moment(gap)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if covered.contains(gap.id) {
                Label("Covered", systemImage: "checkmark").font(.footnote).foregroundStyle(.green)
            } else {
                Button("Cover") { cover([gap]) }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
            }
        }
    }

    private func title(_ gap: BlurGap) -> String {
        switch gap.kind {
        case .word(let text): return "“\(text)” can be read"
        case .face: return "Face shows"
        case .otherFace: return "Face"
        }
    }

    private func moment(_ gap: BlurGap) -> String {
        let length = gap.end - gap.start
        let short = length < 0.95 ? String(format: "%.2f seconds", length) : String(format: "%.1f seconds", length)
        return "At \(timecode(model.startTime(of: gap) ?? 0)), for \(short)"
    }
}

/// The part of the original picture that shows.
private struct GapPicture: View {
    let gap: BlurGap
    let clip: Clip?
    let project: UUID
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(uiColor: .tertiarySystemFill)
            if let image { Image(uiImage: image).resizable().scaledToFit() }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task {
            guard image == nil, let clip, let first = gap.path.first,
                  let frame = try? await Tracker.frame(url: MediaStore.url(clip.fileName, in: project), at: first.time + 0.005) else { return }
            let w = Double(frame.width), h = Double(frame.height), r = first.rect
            let side = max(r.w * w, r.h * h) * 1.4
            let box = CGRect(x: r.midX * w - side / 2, y: r.midY * h - side / 2, width: side, height: side)
                .intersection(CGRect(x: 0, y: 0, width: w, height: h))
            if let part = frame.cropping(to: box) { image = UIImage(cgImage: part) }
        }
    }
}
