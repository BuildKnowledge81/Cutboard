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

    private func create() {
        let project = Project(name: "Project \(projects.count + 1)")
        try? MediaStore.save(project)
        path = [project.id]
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
