import Foundation
import OrbitCore
import OrbitIPC

/// Exercised exclusively by the isolated --ui-check workspace. Its data,
/// reviewed files and child sockets all live under the temporary test root.
@MainActor extension Studio {
    var libraryFixtureFolder: URL? {
        guard isTesting, CommandLine.arguments.contains("--ui-check") else { return nil }
        let root = config.data.deletingLastPathComponent()
        // Foundation normalises /private/tmp back to /tmp on this system.
        // Check the last component itself without following a symbolic link.
        var attributes = stat()
        guard root.deletingLastPathComponent().path == "/private/tmp",
            root.lastPathComponent.hasPrefix("orbit-ui-"),
            UUID(uuidString: String(root.lastPathComponent.dropFirst("orbit-ui-".count))) != nil,
            lstat(root.path, &attributes) == 0,
            attributes.st_mode & S_IFMT == S_IFDIR,
            attributes.st_uid == geteuid(), attributes.st_mode & 0o077 == 0
        else { return nil }
        return root.appendingPathComponent("Sample files")
    }

    public func checkLibrary(in temporary: URL) async throws {
        guard let folder = libraryFixtureFolder,
            folder.deletingLastPathComponent().path == temporary.path
        else { throw UserIssue("The temporary Library folder failed its identity check.") }
        guard let source = commandAgent, source.reusable == true, source.target == "demo",
            source.provider == "mock", source.state == .completed
        else {
            throw UserIssue("The completed offline demo has no reusable workflow.")
        }
        let recipe = try await client.call(
            "save_workflow",
            SaveWorkflow(name: "Search catalogue", taskId: source.id, recording: nil),
            as: WorkflowID.self)
        let records = try await client.call("workflows", Empty(), as: WorkflowList.self)
        guard let saved = records.workflows.first, saved.id == recipe.id, saved.parameters == ["input_1"]
        else {
            throw UserIssue("Workflow parameter was lost")
        }
        var spec = Start(
            goal: "Search catalogue", mode: .autonomous, target: "demo",
            policy: policy(target: "demo", scope: "demo"))
        spec.verifyText = "Results for Laurel"
        let playback = PlayWorkflow(
            workflowId: recipe.id, request: spec, arguments: ["input_1": "Laurel"], whenVisible: "Ready")
        let replay = try await client.call("play_workflow", playback, as: WorkflowID.self)
        registerWorkspace(replay.id, scope: "demo", request: spec)
        for _ in 0..<200 {
            if snapshot.tasks.first(where: { $0.id == replay.id })?.state.isTerminal == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let completed = snapshot.tasks.first(where: { $0.id == replay.id }),
            completed.state == .completed, completed.summary == "Results for Laurel",
            completed.metrics["cache_hits"]?.double == 3,
            completed.metrics["llm_calls"]?.double == 0
        else {
            throw UserIssue("Workflow replay did not verify")
        }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let batch = UUID().uuidString.lowercased()
        let path = TaskPath(folder: folder.path, taskId: batch)
        func change(_ operation: FileOperation, source: String, destination: String) async throws {
            let request = FileRequest(
                folder: folder.path, task: batch, operation: operation, source: source,
                destination: destination, text: "Synthetic notes")
            let offer = try await client.call("file_prepare", request, as: Review.self)
            _ = try await client.call(
                "file_commit", Reviewed(nonce: offer.nonce, allow: true), as: Empty.self)
        }
        try await change(.create, source: "", destination: "notes.txt")
        _ = try await client.call("file_checkpoint", path, as: Empty.self)
        try await change(.move, source: "notes.txt", destination: "archive.txt")
        let before = try await client.call(
            "files_list", FolderRequest(folder: folder.path), as: Groups.self)
        guard let group = before.tasks.first, group.reversible, group.count == 2,
            let checkpoint = group.checkpoints.first
        else { throw UserIssue("Recovery group unavailable") }
        let undo = try await client.call(
            "undo_prepare",
            TaskPath(
                folder: folder.path, taskId: batch,
                checkpointId: checkpoint.id), as: Review.self)
        _ = try await client.call(
            "undo_commit", Reviewed(nonce: undo.nonce, allow: true), as: Empty.self)
        guard
            try String(contentsOf: folder.appendingPathComponent("notes.txt"), encoding: .utf8)
                == "Synthetic notes",
            !FileManager.default.fileExists(atPath: folder.appendingPathComponent("archive.txt").path)
        else {
            throw UserIssue("Checkpoint restoration failed")
        }
        print(
            "Verified workflow replay without inference and reviewed file changes through checkpoint undo."
        )
    }
}
