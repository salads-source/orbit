#if DEBUG && ORBIT_ENGINE_TEST
    import AppKit
    import OrbitCore
    import SwiftUI
    import XCTest
    @testable import OrbitUI

    /// The audio engine always runs muted in test studios. The generated
    /// linear PCM input is silent too. No music app, profile or library.
    @MainActor final class LocalAudioEngineTests: XCTestCase {
        private func withAudio(
            _ work: @MainActor (Studio, URL) async throws -> Void
        ) async throws {
            let root = try LocalAudioFixture.folder()
            defer { try? FileManager.default.removeItem(at: root) }
            let engine = root.appending(path: "Engine", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: engine, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let url = root.appending(path: "Rainfall.wav")
            try LocalAudioFixture.silence().write(to: url)
            let studio = Studio(testDirectory: engine)
            guard studio.isTesting else { throw UserIssue("Test studio required.") }
            studio.preferences.onboarded = true
            studio.preferences.localOnly = true
            studio.customPatterns = "Violet Canary"
            studio.environment.foreground = {
                XCTFail("Audio must not touch the foreground app.")
                throw CancellationError()
            }
            studio.environment.installed = { _ in
                XCTFail("Audio must not open an external player.")
                throw CancellationError()
            }
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Engine unavailable") }
                studio.live.start(studio, listen: false, window: false, lookup: false)
                try await work(studio, url)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                XCTAssertNil(studio.pendingRemote)
                XCTAssertTrue(studio.live.choices.isEmpty)
            } catch {
                studio.localAudio.cancel()
                await studio.shutdown()
                throw error
            }
            studio.localAudio.cancel()
            await studio.shutdown()
        }

        private func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("No evidence of expected playback progress")
        }

        private func submit(_ text: String, in studio: Studio) async throws {
            studio.draft = text
            studio.submit()
            try await waitFor { !studio.launching }
            XCTAssertNil(studio.problem)
        }

        func testDirectSelectionAndRealMutedClockPauseResumeStop() async throws {
            try await withAudio { studio, url in
                let audio = studio.localAudio
                try await submit("Play Rainfall.wav", in: studio)
                XCTAssertTrue(audio.needsReview)
                XCTAssertFalse(audio.isPlaying)
                let panel = NSHostingView(
                    rootView: LocalAudioPane().environment(studio).frame(width: 490))
                XCTAssertEqual(panel.fittingSize.width, 490, accuracy: 1)
                XCTAssertLessThan(panel.fittingSize.height, 175)
                try await audio.selectFile(url, studio: studio)
                XCTAssertTrue(audio.isMuted)
                XCTAssertFalse(audio.needsReview)
                XCTAssertTrue(audio.isPlaying)
                XCTAssertEqual(audio.duration, 4, accuracy: 0.1)
                try await waitFor { audio.currentSeconds > 0.2 }
                try await submit("Pause audio", in: studio)
                XCTAssertTrue(audio.isPaused)
                XCTAssertFalse(audio.isPlaying)
                let before = audio.currentSeconds
                try await Task.sleep(for: .milliseconds(380))
                XCTAssertEqual(audio.currentSeconds, before, accuracy: 0.05)
                try await submit("Resume local audio", in: studio)
                try await waitFor { audio.currentSeconds > before + 0.15 }
                XCTAssertTrue(audio.isPlaying && audio.isMuted)
                try await submit("Stop playback", in: studio)
                XCTAssertFalse(audio.showing)
                XCTAssertFalse(audio.isPlaying)
                XCTAssertNil(audio.name)
                do {
                    try await audio.resume(in: studio)
                    XCTFail("Resumed after access ended")
                } catch {}
            }
        }

        func testReplacedFileAndStoppedSessionCannotResume() async throws {
            try await withAudio { studio, url in
                let audio = studio.localAudio
                _ = try await audio.handle("Play the local song Rainfall", studio: studio)
                try await audio.selectFile(url, studio: studio)
                XCTAssertTrue(audio.isMuted)
                try audio.pause(in: studio)
                try LocalAudioFixture.silence().write(to: url, options: .atomic)
                do {
                    try await audio.resume(in: studio)
                    XCTFail("Playback transferred to a replacement file")
                } catch {}
                XCTAssertFalse(audio.isPlaying)
                _ = try await audio.handle("Play Rainfall.wav", studio: studio)
                try await audio.selectFile(url, studio: studio)
                XCTAssertTrue(audio.isMuted)
                studio.live.stop(studio)
                XCTAssertFalse(audio.showing)
                XCTAssertFalse(audio.isPlaying)
                XCTAssertFalse(audio.isPaused)
                XCTAssertEqual(audio.currentSeconds, 0)
            }
        }

        func testChangedDraftProtectedNameAndMisleadingFileCannotPlay() async throws {
            try await withAudio { studio, url in
                let audio = studio.localAudio
                for text in ["Play Violet Canary.wav", "Play S1234567D.wav"] {
                    do {
                        _ = try await audio.handle(text, studio: studio)
                        XCTFail("Protected file name offered for playback")
                    } catch {}
                    XCTAssertFalse(audio.showing)
                }
                for text in ["Play Another.wav", "Play Rainfall.wav", "Play an audio file"] {
                    _ = try await audio.handle(text, studio: studio)
                    var selected = url
                    if text == "Play Rainfall.wav" { studio.draft = "Changed selection" }
                    if text == "Play an audio file" {
                        selected = url.deletingLastPathComponent().appending(path: "Violet Canary.wav")
                        try LocalAudioFixture.silence().write(to: selected)
                    }
                    do {
                        try await audio.selectFile(selected, studio: studio)
                        XCTFail("Audio request bypassed approval or privacy")
                    } catch {}
                    XCTAssertFalse(audio.isPlaying)
                    XCTAssertFalse(audio.showing)
                    studio.draft = ""
                }
            }
        }

        func testOneTimeFolderReviewFiltersNamesBindsFileAndReleasesResults() async throws {
            try await withAudio { studio, url in
                let audio = studio.localAudio
                let root = url.deletingLastPathComponent().appending(path: "Music")
                let nested = root.appending(path: "Album")
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                let selected = root.appending(path: "Short.wav")
                for file in [
                    selected, nested.appending(path: "Short.wav"),
                    root.appending(path: "Violet Canary.wav"),
                ] {
                    try LocalAudioFixture.silence(seconds: 1).write(to: file)
                }
                try await submit("Play an audio file", in: studio)
                try await audio.selectFolder(root, studio: studio)
                let results = try XCTUnwrap(audio.search)
                XCTAssertEqual(
                    Set(results.options.map(\.file.relative)), ["Short.wav", "Album/Short.wav"])
                XCTAssertFalse(audio.isPlaying)
                let option = try XCTUnwrap(results.options.first { $0.file.relative == "Short.wav" })
                try LocalAudioFixture.silence(seconds: 1).write(to: selected, options: .atomic)
                do {
                    try await audio.select(option, in: studio)
                    XCTFail("Played a replacement that was never reviewed.")
                } catch {}
                XCTAssertFalse(audio.isPlaying)
                XCTAssertNil(audio.search)
                try await submit("Play the local track Short", in: studio)
                try await audio.selectFolder(root, studio: studio)
                let fresh = try XCTUnwrap(audio.search?.options.first)
                do {
                    try await audio.select(option, in: studio)
                    XCTFail("Accepted an expired option")
                } catch {}
                try await audio.select(fresh, in: studio)
                XCTAssertTrue(audio.isPlaying && audio.isMuted)
                XCTAssertNil(audio.search)
                try await waitFor { !audio.isPlaying }
                XCTAssertEqual(audio.message, "Playback finished.")
                XCTAssertNil(audio.name)
            }
        }
    }
#endif
