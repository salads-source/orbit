import AppKit
import OrbitCore
import OrbitIPC
import SwiftUI

enum FileOperation: String, Codable, CaseIterable, Identifiable, Sendable {
    case move, create, edit, trash
    var id: Self { self }
    var label: String {
        switch self {
        case .move: "Move or rename"
        case .create: "Create text file"
        case .edit: "Replace text"
        case .trash: "Move to Orbit Trash"
        }
    }
    var needsSource: Bool { self != .create }
    var needsDestination: Bool { self == .move || self == .create }
    var needsText: Bool { self == .edit || self == .create }
}

struct FileRequest: Encodable, Sendable {
    let folder: String
    let taskId: String
    let operation: FileOperation
    let source, destination, text: String?
    init(
        folder: String, task: String, operation: FileOperation, source: String, destination: String,
        text: String
    ) {
        self.folder = folder
        self.taskId = task
        self.operation = operation
        self.source = operation.needsSource ? source : nil
        self.destination = operation.needsDestination ? destination : nil
        self.text = operation.needsText ? text : nil
    }
}
struct FolderRequest: Encodable, Sendable { let folder: String }
struct TaskPath: Encodable, Sendable {
    let folder: String
    let taskId: String
    var checkpointId: String?
}
struct Review: Decodable, Sendable { let nonce, description: String }
struct Reviewed: Encodable, Sendable { let nonce: String; let allow: Bool }
struct Groups: Decodable, Sendable {
    struct Checkpoint: Decodable, Identifiable, Sendable { let id: String; let position: Int }
    struct Group: Decodable, Identifiable, Sendable {
        let id: String
        let count: Int
        let createdAt: Double
        let reversible: Bool
        let checkpoints: [Checkpoint]
        let blockedBy: [String]
    }
    let tasks: [Group]
}

/// The folder stays in the open window only. A user must reselect it after a restart.
struct FilePane: View {
    @Bindable var studio: Studio
    @State private var folder = ""
    @State private var batch = UUID().uuidString.lowercased()
    @State private var groups: [Groups.Group] = []
    @State private var action = FileOperation.move
    @State private var source = ""
    @State private var destination = ""
    @State private var content = ""
    @State private var proposal: Review?
    @State private var undo = false
    @State private var busy = false

    private var blocked: Bool { busy || !studio.canDispatch || studio.preferences.readOnly }
    var body: some View {
        SectionTitle(
            title: "File changes", icon: "folder",
            detail:
                "Choose one folder. Orbit keeps local recovery copies for reviewed changes. File names and contents stay out of model requests."
        )
        HStack {
            Button("Choose folder…") { choose() }.disabled(
                studio.isTesting || busy || studio.fileVoice != nil)
            if !folder.isEmpty {
                Text(folder).lineLimit(1).truncationMode(.middle).font(.callout).textSelection(.enabled)
                Spacer()
                Button("Close") { setFolder("") }.disabled(busy)
            }
        }
        if studio.preferences.readOnly {
            Label("Read-only access is enabled in Permissions.", systemImage: "lock").foregroundStyle(
                .secondary)
        }
        if !folder.isEmpty {
            Divider()
            FileCommandEditor(studio: studio, blocked: blocked) { instruction in
                action = instruction.operation
                source = instruction.source
                destination = instruction.destination
                content = instruction.text
            }.id(folder)
            editor.disabled(busy || studio.fileVoice != nil)
            Divider()
            history.disabled(busy || studio.fileVoice != nil)
        }
        Color.clear.frame(height: 0)
            .onAppear {
                guard let sample = studio.libraryFixtureFolder,
                    FileManager.default.fileExists(atPath: sample.path)
                else { return }
                setFolder(sample.path)
                source = "notes.txt"
                destination = "reviewed.txt"
                refresh()
            }
            .onChange(of: studio.emergency) { _, emergency in
                if emergency { setFolder("") }
            }
            .onChange(of: studio.preferences.readOnly) { _, locked in
                if locked { setFolder("") }
            }
            .onDisappear { setFolder("") }
            .alert(
                undo ? "Undo these changes?" : "Apply file change?",
                isPresented: Binding(get: { proposal != nil }, set: { if !$0 { proposal = nil } }),
                presenting: proposal
            ) { review in
                Button("Cancel", role: .cancel) { commit(review, false) }
                Button(undo ? "Undo" : "Apply") { commit(review, true) }.disabled(blocked)
            } message: { review in
                Text(review.description)
            }
    }

    @ViewBuilder private var editor: some View {
        HStack {
            Picker(
                "Action",
                selection: Binding(
                    get: { action },
                    set: { next in
                        if action != next {
                            action = next
                            source = ""; destination = ""; content = ""
                        }
                    })
            ) {
                ForEach(FileOperation.allCases) { op in Text(op.label).tag(op) }
            }.frame(maxWidth: 300)
            Spacer()
            Text("Task " + batch.prefix(6)).font(.caption.monospaced()).foregroundStyle(.secondary)
            Button("Start new group") { batch = UUID().uuidString.lowercased() }.disabled(busy)
        }
        VStack(alignment: .leading, spacing: 10) {
            if action.needsSource {
                LabeledContent("Existing file") {
                    TextField("Existing relative path", text: $source)
                }
            }
            if action.needsDestination {
                LabeledContent("Destination") {
                    TextField("Unused relative path", text: $destination)
                }
            }
            if action.needsText {
                TextField(
                    action == .edit ? "Full replacement text" : "New file contents", text: $content,
                    axis: .vertical
                ).lineLimit(3...7)
                Text("UTF-8 text only, up to 1 MiB. Empty text creates an empty file.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text(
                    action == .trash
                        ? "Orbit Trash is inside the selected folder. It is never emptied automatically."
                        : "Use paths relative to this folder. Links and existing destinations are blocked."
                )
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Review change…") { prepare() }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        blocked || studio.fileVoice != nil || (action.needsSource && source.isEmpty)
                            || (action.needsDestination && destination.isEmpty)
                            || content.utf8.count > 1_048_576)
            }
        }
    }

    @ViewBuilder private var history: some View {
        HStack {
            SectionTitle(
                title: "Recovery", icon: "arrow.uturn.backward",
                detail:
                    "Changes in a group undo together, in reverse order. Orbit checks for later edits before restoring a file."
            )
            Spacer()
            IconButton("Refresh file history", "arrow.clockwise") { refresh() }
        }
        if groups.isEmpty { Text("No recorded changes for this folder.").foregroundStyle(.secondary) }
        ForEach(groups) { group in
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        "Task \(group.id.prefix(6)) · \(group.count) \(group.count == 1 ? "change" : "changes")"
                    ).fontWeight(.medium)
                    Text(
                        Date(timeIntervalSince1970: group.createdAt),
                        format: .dateTime.month().day().hour().minute()
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if group.reversible {
                    Button("Checkpoint") { checkpoint(group.id) }.disabled(blocked)
                    Menu("Undo…") {
                        Button("Review entire task") { undoPlan(group.id, nil) }
                        ForEach(group.checkpoints) { point in
                            Button("Since change \(point.position)") { undoPlan(group.id, point.id) }
                        }
                    }.fixedSize().disabled(blocked)
                } else if !group.blockedBy.isEmpty {
                    let ids = group.blockedBy.map { String($0.prefix(6)) }.joined(separator: ", ")
                    Text("Undo dependent tasks first (\(ids))").foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No safe undo available").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func choose() {
        let session = studio.librarySession
        let panel = NSOpenPanel()
        panel.title = "Choose a folder for reviewed changes"
        panel.prompt = "Choose folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.begin { result in
            guard studio.librarySession == session, studio.page == .library, studio.libraryTab == 2,
                !studio.emergency
            else { return }
            if result == .OK, let path = panel.url?.path { setFolder(path); refresh() }
        }
    }
    private func setFolder(_ value: String) {
        if studio.fileVoice != nil { studio.cancelVoice() }
        batch = UUID().uuidString.lowercased()
        folder = value
        groups = []
        source = ""
        destination = ""
        content = ""
        proposal = nil
    }
    private func refresh() {
        let path = folder
        guard studio.connection == .online, !path.isEmpty else { return }
        studio.run {
            let response = try await studio.client.call(
                "files_list", FolderRequest(folder: path), as: Groups.self)
            if folder == path { groups = response.tasks }
        }
    }
    private func prepare() {
        let request = FileRequest(
            folder: folder, task: batch, operation: action, source: source, destination: destination,
            text: content)
        presentPlan("file_prepare", request)
    }
    private func undoPlan(_ id: String, _ checkpoint: String?) {
        presentPlan("undo_prepare", TaskPath(folder: folder, taskId: id, checkpointId: checkpoint))
    }
    private func presentPlan<P: Encodable & Sendable>(_ method: String, _ request: P) {
        let path = folder
        let session = studio.librarySession
        let cancellation = studio.cancellationGeneration
        busy = true
        studio.run {
            defer { busy = false }
            let reviewed = try await studio.client.call(method, request, as: Review.self)
            guard studio.canDispatch, !studio.preferences.readOnly, folder == path,
                studio.librarySession == session, studio.cancellationGeneration == cancellation,
                studio.page == .library, studio.libraryTab == 2
            else {
                _ = try? await studio.client.call(
                    method == "undo_prepare" ? "undo_commit" : "file_commit",
                    Reviewed(nonce: reviewed.nonce, allow: false), as: Empty.self)
                return
            }
            undo = method == "undo_prepare"
            proposal = reviewed
        }
    }
    private func checkpoint(_ id: String) {
        let request = TaskPath(folder: folder, taskId: id)
        studio.run {
            _ = try await studio.client.call("file_checkpoint", request, as: Empty.self)
            refresh()
            studio.notify("Checkpoint created.")
        }
    }
    private func commit(_ review: Review, _ allow: Bool) {
        let reverting = undo
        let approved = allow && !blocked
        let session = studio.librarySession
        let cancellation = studio.cancellationGeneration
        let path = folder
        busy = true
        studio.run {
            defer { busy = false; refresh() }
            let request = Reviewed(
                nonce: review.nonce,
                allow: approved && studio.canDispatch
                    && !studio.preferences.readOnly && studio.librarySession == session
                    && studio.page == .library && studio.libraryTab == 2
                    && studio.cancellationGeneration == cancellation && !path.isEmpty && folder == path)
            _ = try await studio.client.call(
                reverting ? "undo_commit" : "file_commit", request, as: Empty.self, timeout: .seconds(60)
            )
            if request.allow {
                studio.notify(reverting ? "Undo verified." : "File change verified.")
                if reverting { batch = UUID().uuidString.lowercased() }
                source = ""; destination = ""; content = ""
            }
        }
    }
}
