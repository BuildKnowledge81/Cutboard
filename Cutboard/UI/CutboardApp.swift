import SwiftUI

@main
struct CutboardApp: App {
    var body: some Scene {
        WindowGroup {
            ProjectsView()
                .preferredColorScheme(.dark)
                .tint(.yellow)
        }
    }
}

struct ProjectsView: View {
    @State private var projects: [Project] = []
    @State private var path: [UUID] = []
    @State private var renaming: Project?
    @State private var newName = ""
    @State private var showCompress = false
    @State private var showRestore = false
    @State private var backup: URL?
    @State private var working: String?
    @State private var problem: String?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if projects.isEmpty {
                    ContentUnavailableView {
                        Label("No projects yet", systemImage: "film.stack")
                    } description: {
                        Text("Start one and add videos or photos.")
                    }
                } else {
                    List {
                        ForEach(projects) { project in
                            NavigationLink(value: project.id) { row(project) }
                                .contextMenu {
                                    Button("Rename", systemImage: "pencil") {
                                        newName = project.name
                                        renaming = project
                                    }
                                    Button("Back up", systemImage: "externaldrive") { makeBackup(project) }
                                }
                        }
                        .onDelete { offsets in
                            for i in offsets { MediaStore.delete(projects[i].id) }
                            projects.remove(atOffsets: offsets)
                        }
                    }
                }
            }
            .navigationTitle("Cutboard")
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button(action: create) {
                        Label("New project", systemImage: "plus").bold().frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
                    Button { showCompress = true } label: {
                        Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                            .bold().frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
                .background(.bar)
            }
            .toolbar {
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Restore a backup", systemImage: "arrow.counterclockwise") { showRestore = true }
                }
            }
            .fileImporter(isPresented: $showRestore, allowedContentTypes: [.data]) { result in
                if case .success(let url) = result { restore(url) }
            }
            .fileMover(isPresented: Binding(get: { backup != nil }, set: { if !$0 { backup = nil } }), file: backup) { result in
                if case .failure(let error) = result { problem = error.localizedDescription }
            }
            .overlay {
                if let working {
                    ProgressView(working).padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .disabled(working != nil)
            .alert("Cutboard", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(problem ?? "") }
            .sheet(isPresented: $showCompress) { CompressView() }
            .navigationDestination(for: UUID.self) { id in
                // Always from disk: this list can be older than the last edit.
                if let project = MediaStore.load(id) {
                    EditorView(project: project)
                } else {
                    ContentUnavailableView("This project couldn't be opened", systemImage: "exclamationmark.triangle")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .projectSaved)) { _ in projects = MediaStore.loadAll() }
            .onAppear { projects = MediaStore.loadAll() }
            #if DEBUG
            .task { await openTimelineDemo() }
            #endif
            .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Save", action: rename)
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func row(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(project.name).font(.headline)
            Text("\(project.clips.count) clips · \(timecode(project.duration)) · \(project.modified.formatted(.relative(presentation: .named)))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    #if DEBUG
    /// Known project for the gesture tests.
    private func openTimelineDemo() async {
        guard ProcessInfo.processInfo.arguments.contains("-timelineDemo"), path.isEmpty else { return }
        var project = Project(name: "Demo")
        for (color, length) in [(UIColor.systemOrange, 3.0), (UIColor.systemTeal, 2.0)] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180)).image { c in
                color.setFill()
                c.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            }
            guard var clip = try? await MediaStore.stillClip(from: image, in: project.id) else { return }
            clip.trimEnd = length
            project.clips.append(clip)
        }
        project.clips[0].blurs = [BlurRegion(start: 0, end: 2, keyframes: [BlurKeyframe(time: 0, rect: NRect(x: 0.3, y: 0.3, w: 0.3, h: 0.3))])]
        try? MediaStore.save(project)
        path = [project.id]
    }
    #endif

    private func create() {
        let project = Project(name: "Project \(projects.count + 1)")
        try? MediaStore.save(project)
        path = [project.id]
    }

    private func makeBackup(_ project: Project) {
        guard let current = MediaStore.load(project.id) else { return }
        working = "Making a backup…"
        Task {
            do { backup = try await Task.detached { try await MediaStore.backup(current) { _ in } }.value } catch { problem = error.localizedDescription }
            working = nil
        }
    }

    private func restore(_ url: URL) {
        working = "Restoring…"
        Task {
            do { _ = try await Task.detached { try await MediaStore.restore(url) }.value } catch { problem = error.localizedDescription }
            projects = MediaStore.loadAll()
            working = nil
        }
    }

    private func rename() {
        guard let id = renaming?.id, var project = MediaStore.load(id), !newName.isEmpty else { return }
        project.name = newName
        try? MediaStore.save(project)
        projects = MediaStore.loadAll()
    }
}

func timecode(_ t: Double) -> String {
    let safe = max(0, t.isFinite ? t : 0)
    let tenths = Int((safe * 10).rounded(.down))
    return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
}
