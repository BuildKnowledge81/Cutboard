import PhotosUI
import SwiftUI

/// Pick a video, pick how small, save it.
struct CompressView: View {
    @StateObject private var model = CompressModel()
    @State private var picked: PhotosPickerItem?
    @State private var showFiles = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Compress video")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Close") { dismiss() }.disabled(model.phase == .working) }
        }
        .interactiveDismissDisabled(model.phase == .working)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            model.load {
                guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                    throw EditorError.unreadable("that video")
                }
                return movie.url
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie]) { result in
            switch result {
            case .success(let url): model.load { try Self.copy(url) }
            case .failure(let error): model.message = error.localizedDescription
            }
        }
        .alert("Cutboard", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.message ?? "")
        }
        .onChange(of: model.phase) { _, phase in UIApplication.shared.isIdleTimerDisabled = phase == .working }
        .onDisappear { model.reset() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .empty:
            ContentUnavailableView {
                Label("Shrink a video", systemImage: "arrow.down.right.and.arrow.up.left")
            } description: {
                Text("Makes a smaller copy. Your original isn't touched.")
            } actions: {
                PhotosPicker("Choose from Photos", selection: $picked, matching: .videos, preferredItemEncoding: .current)
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
                Button("Choose from Files") { showFiles = true }
            }
        case .loading:
            ProgressView("Opening video…")
        case .ready:
            scrollsIfNeeded { options }
        case .working:
            VStack(spacing: 18) {
                ProgressView(value: model.progress) { Text("Compressing \(Int(model.progress * 100))%") }
                Text("Keep Cutboard open until this finishes.").font(.caption).foregroundStyle(.secondary)
                Button("Cancel", role: .destructive) { model.cancel() }
            }
            .padding(32)
        case .done:
            scrollsIfNeeded { finished }
        }
    }

    /// On its side a phone is too short for the full layout.
    private func scrollsIfNeeded(@ViewBuilder _ view: () -> some View) -> some View {
        let view = view()
        return ViewThatFits(in: .vertical) {
            view
            ScrollView { view }
        }
    }

    private var options: some View {
        VStack(spacing: 22) {
            Spacer()
            sizes(after: model.plan?.estimatedBytes, about: true)
            Spacer()
            Picker("Size", selection: $model.level) {
                ForEach(CompressionLevel.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.limitMB > 0)
            HStack {
                Text("Keep it under")
                Spacer()
                Picker("Keep it under", selection: $model.limitMB) {
                    Text("No limit").tag(0)
                    ForEach([10, 25, 50, 100, 500], id: \.self) { Text("\($0) MB").tag($0) }
                }
            }
            if model.plan == nil {
                Text("This video is too long to fit in that size and still be watchable. Pick a bigger one.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button { model.start() } label: { Text("Compress").bold().frame(maxWidth: .infinity).padding(.vertical, 6) }
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
                .disabled(model.plan == nil)
        }
        .padding(24)
    }

    private var finished: some View {
        VStack(spacing: 18) {
            Spacer()
            sizes(after: model.resultBytes, about: false)
            Spacer()
            Button { Task { await model.save() } } label: {
                Label(model.saved ? "Saved to Photos" : "Save to Photos", systemImage: model.saved ? "checkmark" : "square.and.arrow.down")
                    .bold().frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent).foregroundStyle(.black)
            .disabled(model.saved)
            if let url = model.result { ShareLink("Share", item: url) }
            Button("Try a different size") { model.tryAgain() }
        }
        .padding(24)
    }

    @ViewBuilder
    private func sizes(after: Double?, about: Bool) -> some View {
        if let facts = model.facts {
            VStack(spacing: 10) {
                Text(size(facts.bytes)).font(.title3).foregroundStyle(.secondary)
                Image(systemName: "arrow.down").foregroundStyle(.secondary)
                Text(after.map { (about ? "About " : "") + size($0) } ?? "Too small").font(.system(size: 40, weight: .bold, design: .rounded))
                if let after {
                    Text("\(Int(((1 - after / facts.bytes) * 100).rounded()))% smaller").foregroundStyle(.yellow)
                }
                if let plan = model.plan, plan.width < Int(facts.width) {
                    Text("Resolution goes from \(Int(min(facts.width, facts.height)))p to \(min(plan.width, plan.height))p")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func size(_ bytes: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    private static func copy(_ picked: URL) throws -> URL {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let target = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(picked.pathExtension)")
        try FileManager.default.copyItem(at: picked, to: target)
        return target
    }
}
