#if ORBIT_WHISPER_SMOKE
    import Foundation
    import OrbitCore
    import OrbitIPC
    @testable import OrbitWhisper
    import SpeechFixtureSupport
    import XCTest
    @testable import OrbitUI

    /// Opt-in, uses a temporary, verified tiny.en model. Only the fixed fixture
    /// operation can be approved, even if recognition produces different words.
    @MainActor final class FileDictationIntegrationTests: XCTestCase {
        func testSyntheticDictationReviewAndUndo() async throws {
            let fm = FileManager.default
            let root = URL(fileURLWithPath: "/private/tmp/orbit-words-\(UUID().uuidString)")
            let folder = root.appending(path: "Files")
            let session = root.appending(path: "Session")
            for url in [root, folder, session] {
                try fm.createDirectory(
                    at: url, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }
            defer { try? fm.removeItem(at: root) }
            let samples = try SyntheticVoice.samples(
                "Rename morning to evening.",
                at: root.appending(path: "synthetic.wav"))
            let executable = URL(filePath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "build/whisper/whisper-cli")
            let model = try SpeechModel.lookup("tiny.en")
            let files = ModelFiles(directory: root.appending(path: "Models"))
            try await files.install(model) { _ in }
            let start = ContinuousClock.now
            let words = try await Whisper.recognize(
                samples: samples, model: model, files: files,
                executable: executable)
            let elapsed = start.duration(to: .now).components
            let latency = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            try files.remove(model)
            print("Local file transcript", words, latency, "ms")
            let studio = Studio(testDirectory: session)
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Engine unavailable") }
                let field = FileCommandDraft()
                studio.fileVoice = field
                let source = folder.appending(path: "morning")
                let destination = folder.appending(path: "evening")
                let original = Data("Temporary local fixture".utf8)
                try original.write(to: source, options: .withoutOverwriting)
                studio.receiveFileSpeech(
                    .final(words, confident: true, latencyMs: latency), field: field)
                XCTAssertEqual(field.line, words)
                XCTAssertTrue(studio.draft.isEmpty)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                guard
                    field.line.lowercased().trimmingCharacters(in: .punctuationCharacters)
                        == "rename morning to evening"
                else {
                    throw UserIssue("Unexpected speech in the synthetic file command.")
                }
                // Simulate a reviewer correcting dictation punctuation before
                // filling the form. The editor itself never rewrites paths.
                let checked = field.line.trimmingCharacters(in: .punctuationCharacters)
                let typed = try FileInstruction(checked)
                guard typed.operation == .move, typed.source == "morning", typed.destination == "evening"
                else { throw UserIssue("Unexpected synthetic file names.") }
                let batch = UUID().uuidString.lowercased()
                let review = try await studio.client.call(
                    "file_prepare",
                    typed.request(folder: folder.path, task: batch), as: Review.self)
                guard review.description.contains("morning"), review.description.contains("evening"),
                    review.description.contains(folder.path)
                else {
                    throw UserIssue("Missing review details.")
                }
                XCTAssertEqual(try Data(contentsOf: source), original)
                XCTAssertFalse(fm.fileExists(atPath: destination.path))
                _ = try await studio.client.call(
                    "file_commit",
                    Reviewed(nonce: review.nonce, allow: true), as: Empty.self)
                XCTAssertEqual(try Data(contentsOf: destination), original)
                XCTAssertFalse(fm.fileExists(atPath: source.path))
                let undo = try await studio.client.call(
                    "undo_prepare",
                    TaskPath(folder: folder.path, taskId: batch), as: Review.self)
                _ = try await studio.client.call(
                    "undo_commit",
                    Reviewed(nonce: undo.nonce, allow: true), as: Empty.self)
                XCTAssertEqual(try Data(contentsOf: source), original)
                XCTAssertFalse(fm.fileExists(atPath: destination.path))
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            } catch {
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }
    }
#endif
