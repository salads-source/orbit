import XCTest

@testable import OrbitWhisper

final class RecognitionTests: XCTestCase, @unchecked Sendable {
    private let samples = [Int16](repeating: -200, count: 1_600)

    func testOnlyConfirmedSilenceCanRenewContinuousListening() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let helper = try await syntheticHelper(
            workspace, body: "/bin/cat >/dev/null\necho '[BLANK_AUDIO]'\n")
        do {
            _ = try await Whisper.recognize(
                samples: samples, model: workspace.model, files: workspace.files, executable: helper)
            XCTFail("An empty decode must never become a command.")
        } catch {
            XCTAssertTrue(Whisper.isNoSpeech(error))
        }
        for nonSpeech in [WhisperError.transcription, .missingModel, .deadline, .duration] {
            XCTAssertFalse(Whisper.isNoSpeech(nonSpeech))
        }
        XCTAssertFalse(Whisper.isNoSpeech(CancellationError()))
    }

    func testBoundedPCMWaveEncoding() throws {
        let wav = try Whisper.wav(samples)
        XCTAssertEqual(wav.count, 44 + 3_200)
        XCTAssertEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav[8..<16], encoding: .ascii), "WAVEfmt ")
        XCTAssertEqual(Array(wav[20..<28]), [1, 0, 1, 0, 128, 62, 0, 0])
        XCTAssertEqual(Array(wav[32..<36]), [2, 0, 16, 0])
        XCTAssertEqual(String(data: wav[36..<40], encoding: .ascii), "data")
        XCTAssertEqual(Array(wav[40..<46]), [128, 12, 0, 0, 56, 255])
        XCTAssertThrowsError(try Whisper.wav([]))
        XCTAssertThrowsError(try Whisper.wav([Int16](repeating: 0, count: 16_000)))
        XCTAssertThrowsError(try Whisper.wav([Int16](repeating: .min, count: 16_000 * 120 + 1)))
    }

    private func syntheticHelper(_ workspace: TemporaryWorkspace, body: String) async throws -> URL {
        try await workspace.files.install(workspace.model, using: workspace.syntheticDownload()) { _ in }
        let location = workspace.root.appending(path: "fixture-helper")
        let script = "#!/bin/sh\n" + body
        try Data(script.utf8).write(to: location)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: location.path)
        return location
    }

    func testLocalHelperReceivesAudioOnlyOverStandardInput() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let helper = try await syntheticHelper(
            workspace,
            body: """
                test "$1" = --model && test "$3" = --language && test "$4" = en || exit 2
                test "$7" = --output-txt && test "$8" = --output-file && test "$9" = - || exit 3
                test "${10}" = --file && test "${11}" = - && test "$#" = 11 || exit 3
                test "$(/usr/bin/wc -c)" -eq 3244 || exit 4
                echo 'Synthetic test'
                """)
        let text = try await Whisper.recognize(
            samples: samples, model: workspace.model,
            files: workspace.files, executable: helper)
        XCTAssertEqual(text, "Synthetic test")
        let entries = try FileManager.default.contentsOfDirectory(atPath: workspace.root.path)
        XCTAssertEqual(Set(entries), ["Models", "fixture-helper"])
    }

    func testNeverAcceptsOutputFromFailedHelper() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let helper = try await syntheticHelper(
            workspace,
            body: """
                /bin/cat >/dev/null
                echo 'Unverified'
                exit 1
                """)
        do {
            _ = try await Whisper.recognize(
                samples: samples, model: workspace.model,
                files: workspace.files, executable: helper)
            XCTFail("Accepted a failed recognition")
        } catch WhisperError.transcription {}
    }

    func testCancelsRunningHelperBeforeReturning() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let helper = try await syntheticHelper(
            workspace,
            body: """
                /bin/cat >/dev/null
                echo "$$" > ready
                exec /bin/sleep 20
                """)
        let job = Task {
            try await Whisper.recognize(
                samples: samples, model: workspace.model,
                files: workspace.files, executable: helper)
        }
        let marker = workspace.root.appending(path: "ready")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let activated = FileManager.default.fileExists(atPath: marker.path)
        let start = ContinuousClock.now
        job.cancel()
        do {
            _ = try await job.value
            XCTFail("Cancellation was ignored")
        } catch is CancellationError {}
        XCTAssertTrue(activated)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        if activated {
            let text = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(
                in: .whitespacesAndNewlines)
            let pid = try XCTUnwrap(Int32(text))
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }
}
