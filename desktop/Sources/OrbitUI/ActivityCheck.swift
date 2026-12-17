import Foundation
import OrbitCore

@MainActor extension Studio {
    /// The UI check's isolated local engine must issue and verify the actual
    /// receipts. Never insert sample rows into the Live session.
    package func checkLiveReceipts(in temporary: URL) async throws {
        guard let root = libraryFixtureFolder?.deletingLastPathComponent(),
            root.path == temporary.path, let session = live.id, live.activity.isEmpty,
            !microphoneActive, !live.windowEnabled, !live.lookupAllowed, live.sharing.isEmpty,
            preferences.localOnly, preferences.provider == .mock, draft.isEmpty,
            snapshot.tasks.isEmpty, !liveFiles.visible
        else { throw UserIssue("The activity check needs a fresh, private text-only Live session.") }
        // A dotted UUID or a sequence of digits can resemble private data.
        // Use a fresh alphabetic directory under the same private temp root.
        let alphabet = Array("abcdefghijklmnop")
        let token = String(session.uuidString.compactMap { $0.hexDigitValue.map { alphabet[$0] } })
        let folder = root.deletingLastPathComponent().appending(path: "orbit-actions-\(token)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appending(path: "Agenda.txt")
        let moved = folder.appending(path: "Friday.txt")
        let text = "Workshop schedule"
        let steps: [(command: String, operation: FileOperation?, description: String)] = [
            (
                "Create Agenda.txt with text \(text)", .create,
                "Create Agenda.txt\nFolder: \(folder.path)\n"
            ),
            (
                "Rename Agenda.txt to Friday.txt", .move,
                "Move Agenda.txt → Friday.txt\nFolder: \(folder.path)"
            ),
            (
                "Undo last file change", nil,
                "Undo 1 change(s) in \(folder.path)\nMove Friday.txt → Agenda.txt"
            ),
        ]
        for (index, step) in steps.enumerated() {
            guard live.id == session, canDispatch, draft.isEmpty else {
                throw UserIssue("The synthetic command workspace changed.")
            }
            draft = step.command
            submit()
            let until = ContinuousClock.now.advanced(by: .seconds(6))
            while launching && .now < until { try await Task.sleep(for: .milliseconds(20)) }
            guard !launching, problem == nil, liveFiles.needsReview, snapshot.tasks.isEmpty,
                live.id == session, live.activity.count == index
            else { throw UserIssue(problem ?? "Expected a separate file review.") }
            if index == 0 { try await liveFiles.selectFolder(folder, reuse: true, studio: self) }
            guard let offer = liveFiles.offer, liveFiles.folder?.path == folder.path,
                offer.undo == (step.operation == nil),
                offer.content == (step.operation == .create ? text : nil),
                offer.description.hasPrefix(step.description)
            else { throw UserIssue("Unexpected file review in the activity check.") }
            try await liveFiles.confirm(offer.id, studio: self)
            let renamed = step.operation == .move
            guard live.activity.count == index + 1,
                live.activity.first?.outcome == .file(step.operation, confirmed: true),
                try String(contentsOf: renamed ? moved : original, encoding: .utf8) == text,
                !FileManager.default.fileExists(atPath: (renamed ? original : moved).path)
            else { throw UserIssue("The Live receipt does not match the actual file.") }
        }
        liveFiles.dismiss(self)
    }
}
