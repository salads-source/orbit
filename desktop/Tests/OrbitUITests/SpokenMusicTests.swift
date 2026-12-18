#if ORBIT_LIVE_SPEECH && ORBIT_ENGINE_TEST
    import AVFAudio
    import Foundation
    @testable import OrbitAudio
    import OrbitCore
    import XCTest
    @testable import OrbitUI
    @testable import OrbitWhisper

    /// Speech synthesis can return float or integer PCM, depending on the installed
    /// voice. Resample with Orbit's bounded converter while the buffer is valid.
    private final class SpokenSamples: @unchecked Sendable {
        private let lock = NSLock()
        private var pcm = PCM16()
        private var complete = false

        func accept(_ buffer: AVAudioBuffer) {
            lock.withLock {
                guard !complete else { return }
                guard let audio = buffer as? AVAudioPCMBuffer, audio.frameLength > 0 else {
                    complete = true
                    return
                }
                let rate = audio.format.sampleRate
                for frame in 0..<Int(audio.frameLength) {
                    let index = frame * audio.stride
                    if let channel = audio.floatChannelData?.pointee {
                        pcm.append(channel[index], at: rate)
                    } else if let channel = audio.int16ChannelData?.pointee {
                        pcm.append(Float(channel[index]) / 32_768, at: rate)
                    }
                }
            }
        }

        var result: [Int16]? { lock.withLock { complete ? pcm.output : nil } }
    }

    @MainActor private final class MusicSpeechInput: SpeechRecognizer {
        typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
        let model: String
        var callback: Callback?
        var starts = 0

        init(model: String) { self.model = model }

        func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
            XCTAssertEqual(mode, .continuous)
            XCTAssertEqual(configuration.whisperModel, model)
            XCTAssertFalse(configuration.appleNetwork)
            callback = receive
            starts += 1
        }

        func finish() { XCTFail("Do not submit another utterance during review.") }
        func cancel() { callback = nil }
    }

    @MainActor final class SpokenMusicTests: XCTestCase {
        private func synthesize(_ prompt: String) async throws -> [Int16] {
            let voice = try XCTUnwrap(AVSpeechSynthesisVoice(language: "en-US"))
            let utterance = AVSpeechUtterance(string: prompt)
            utterance.voice = voice
            let synth = AVSpeechSynthesizer()
            let samples = SpokenSamples()
            defer { synth.stopSpeaking(at: .immediate) }
            synth.write(utterance) { @Sendable buffer in samples.accept(buffer) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while .now < deadline {
                if let result = samples.result {
                    guard (1_600..<PCM16.maxSamples).contains(result.count) else {
                        throw UserIssue("Missing or truncated synthetic speech.")
                    }
                    return result
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UserIssue("Speech synthesis timed out.")
        }

        /// Exercise local Whisper and Live's final speech routing. The microphone
        /// and app inventory are synthetic. No player, engine or planner starts.
        func testOneUtteranceReachesExactMusicReview() async throws {
            let env = ProcessInfo.processInfo.environment
            guard let prompt = env["ORBIT_SYNTHETIC_MUSIC_PROMPT"] else {
                throw XCTSkip("Set ORBIT_SYNTHETIC_MUSIC_PROMPT for the spoken music test.")
            }
            guard let expected = try? MusicRequest.parse(prompt), expected.service == .spotify else {
                throw UserIssue("Provide a synthetic Spotify request with title and artist.")
            }
            guard let directory = env["ORBIT_VOICE_JOURNEY_MODELS"], directory.hasPrefix("/"),
                let id = env["ORBIT_VOICE_JOURNEY_MODEL"],
                ["tiny.en", "base.en", "small.en"].contains(id)
            else { throw UserIssue("Select an existing English test model and its directory.") }
            let model = try SpeechModel.lookup(id)
            let files = ModelFiles(directory: URL(filePath: directory, directoryHint: .isDirectory))
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let app = Studio(testDirectory: root)
            guard app.isTesting else { throw UserIssue("Test Studio required.") }
            let executable = app.config.projectRoot.appending(path: "build/whisper/whisper-cli")
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw UserIssue("Build the local Whisper helper first.")
            }
            _ = try await files.verified(model)
            app.connection = .online
            app.preferences.onboarded = true
            app.preferences.localOnly = true
            app.preferences.provider = .mock
            app.preferences.useWhisper = true
            app.preferences.whisperModel = model.id
            app.preferences.speakResponses = false
            var resolutions = 0
            app.environment = .unavailable
            app.environment.foreground = {
                XCTFail("Unexpected foreground access."); throw CancellationError()
            }
            app.environment.installed = { name in
                guard name == MusicService.spotify.application else {
                    XCTFail("Unexpected application lookup."); throw CancellationError()
                }
                resolutions += 1
                return CommandApp(
                    name: name, bundle: MusicService.spotify.bundle,
                    url: root.appending(path: "Synthetic.app"), pid: nil)
            }
            let source = MusicSpeechInput(model: id)
            app.live.start(app, listen: true, window: false, lookup: false, using: source)
            defer { app.live.stop(app) }
            let session = try XCTUnwrap(app.live.id)
            let callback = try XCTUnwrap(source.callback)
            let samples = try await synthesize(prompt)
            let started = ContinuousClock.now
            let transcript = try await Whisper.recognize(
                samples: samples, model: model, files: files, executable: executable)
            let elapsed = started.duration(to: .now).components
            let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            // A mistranscription must never become an arbitrary Live command.
            guard let heard = try? MusicPrompt.parse(transcript), heard.service == .spotify else {
                throw UserIssue("Whisper did not return a Spotify command. Nothing dispatched.")
            }
            guard source.starts == 1, app.live.id == session, app.microphoneActive else {
                throw UserIssue("The synthetic listening turn ended before transcription.")
            }
            source.callback = nil
            callback(.recognition(transcript, confident: true, reachedTimeLimit: false, latencyMs: ms))
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while app.launching && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let review = app.music
            let request = try XCTUnwrap(review.request, "Missing complete music review.")
            let title = MusicRequest.same(request.title, expected.title)
            let artist = MusicRequest.same(request.artist, expected.artist)
            print(
                "ORBIT_SPOKEN_MUSIC synthetic=true model=\(id) ms=\(Int(ms)) review=\(review.needsReview) title_match=\(title) artist_match=\(artist)"
            )
            XCTAssertTrue(title && artist && request.service == expected.service)
            XCTAssertTrue(review.needsReview && !review.needsArtist && !review.busy)
            XCTAssertFalse(review.canRevoke || review.verified)
            XCTAssertEqual(resolutions, 1)
            XCTAssertTrue(app.live.id == session && !app.launching && app.problem == nil)
            XCTAssertTrue(app.snapshot.tasks.isEmpty && app.snapshot.bindings.isEmpty)
            XCTAssertTrue(app.live.search == nil && app.live.choices.isEmpty && app.pendingRemote == nil)
            XCTAssertFalse(app.live.lookupAllowed || app.live.windowEnabled || app.cloudVoice.enabled)
        }
    }
#endif
