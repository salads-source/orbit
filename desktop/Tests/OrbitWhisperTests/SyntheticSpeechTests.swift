#if ORBIT_WHISPER_SMOKE
    import Foundation
    import SpeechFixtureSupport
    import XCTest

    @testable import OrbitWhisper

    /// An explicit network opt-in. Only the pinned public model download leaves this Mac.
    /// The WAV is generated with a system test voice. No microphone or personal data is used.
    final class SyntheticSpeechTests: XCTestCase, @unchecked Sendable {
        func testTinyEnglishInAnIsolatedDirectory() async throws {
            let workspace = try TemporaryWorkspace()
            defer { workspace.clean() }
            let executable = URL(filePath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(
                    path: "build/whisper/whisper-cli")
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                return XCTFail("Build whisper-cli first with make whisper")
            }
            let samples = try SyntheticVoice.samples(
                "Please open the calendar. Show the calendar for tomorrow.",
                at: workspace.root.appending(path: "generated.wav"))
            let model = try SpeechModel.lookup("tiny.en")
            let progress = Samples()
            try await workspace.files.install(model) { progress.add($0) }
            let updates = progress.values
            XCTAssertGreaterThan(updates.count, 1)
            XCTAssertEqual(updates.last, model.bytes)
            XCTAssertEqual(updates, updates.sorted())
            let transcript = try await Whisper.recognize(
                samples: samples, model: model, files: workspace.files, executable: executable)
            XCTAssertTrue(transcript.lowercased().contains("calendar"), transcript)
            try workspace.files.remove(model)
        }

    }
#endif
