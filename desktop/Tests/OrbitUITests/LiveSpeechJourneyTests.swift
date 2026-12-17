#if ORBIT_LIVE_SPEECH && ORBIT_ENGINE_TEST
    import AVFAudio
    import Foundation
    @testable import OrbitAudio
    import OrbitCore
    import SpeechFixtureSupport
    import XCTest
    @testable import OrbitUI
    @testable import OrbitWhisper

    private func journeyLog(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    private enum Utterance: String, CaseIterable {
        case ambient = "The sky was very bright this morning."
        case partial = "Open this PDF."
        case open = "Please open the PDF called Daylight."
        case last = "Go to the last page."
        case previous = "Previous page."
        case first = "Go to the first page."
        case scroll = "Scroll down."
        case play = "Play the local song Rainfall."
        case pause = "Pause the audio."
        case resume = "Resume playback."
        case stopPlayback = "Stop playback."
        case returnToDocument = "Back to the PDF."
        case jump = "Go to page three."
        case close = "Close the PDF."
        case newFile = "Create a file called agenda with text Morning meeting."
        case approval = "Yes, approve it."
        case stopListening = "Stop listening."
    }

    /// Check the production PCM and endpoint pipeline separately from the
    /// transcript trial. No device, Whisper model, network or actions here.
    @MainActor final class LiveSpeechEndpointTests: XCTestCase {
        func testEndpointsOnTheJourneyCorpus() async throws {
            let folder = FileManager.default.temporaryDirectory.appending(
                path: "orbit-endpoints-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            for (index, phrase) in Utterance.allCases.enumerated() {
                let url = folder.appending(path: "speech-\(index).wav")
                let samples = try SyntheticVoice.samples(phrase.rawValue, at: url)
                try await checkEndpoint(samples, number: index + 1)
            }
            journeyLog("ORBIT_VOICE_ENDPOINT phrases=\(Utterance.allCases.count) synthetic=true")
        }

        private func checkEndpoint(_ samples: [Int16], number: Int) async throws {
            // Feed 40 ms blocks with three seconds of quiet before speech and
            // one second after. The detector must retain the whole phrase.
            let count = 640
            let prefix = 75
            let frames = prefix + (samples.count + count - 1) / count + 25
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let block = try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            block.frameLength = block.frameCapacity
            let data = try XCTUnwrap(block.floatChannelData?.pointee)
            let (events, levels) = AsyncStream<Level>.makeStream(
                bufferingPolicy: .bufferingNewest(frames))
            let pipe = AudioPipe(apple: nil, levels: levels, trimLeadingSilence: true)
            for frame in 0..<frames {
                for offset in 0..<count {
                    let index = (frame - prefix) * count + offset
                    data[offset] = samples.indices.contains(index) ? Float(samples[index]) / 32_768 : 0
                }
                pipe.consume(block)
            }
            let stored = pipe.finish()
            var observed = [Level]()
            for await level in events { observed.append(level) }
            let end = try XCTUnwrap(observed.firstIndex(where: \.endpoint))
            let last = try XCTUnwrap(samples.lastIndex { abs(Int($0)) > 512 })
            guard observed.count == frames, !observed.prefix(prefix).contains(where: \.heardSpeech),
                observed[end].heardSpeech, (end + 1 - prefix) * count > last,
                stored.count >= (frames - prefix) * count, stored.count < frames * count
            else { throw UserIssue("Incorrect speech boundary for utterance \(number).") }
        }
    }

    /// Only replace microphone capture. Each callback receives the actual
    /// local whisper.cpp result on fresh macOS-generated speech. No microphone
    /// device, remote transcription, app activation, external player or planner.
    @MainActor private final class JourneySource: SpeechRecognizer {
        typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
        var callback: Callback?
        var starts = 0
        var heard: [Utterance: String] = [:]
        let model: SpeechModel
        let files: ModelFiles
        let executable, root: URL
        var decodes = 0
        var exact = 0

        init(model: SpeechModel, files: ModelFiles, executable: URL, root: URL) {
            self.model = model
            self.files = files
            self.executable = executable
            self.root = root
        }

        func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
            XCTAssertEqual(mode, .continuous)
            XCTAssertEqual(configuration.whisperModel, model.id)
            XCTAssertFalse(configuration.appleNetwork)
            callback = receive
            starts += 1
        }

        func finish() { XCTFail("Discard the capture on cancellation.") }
        func cancel() { callback = nil }

        func decode(_ sample: Utterance) async throws -> (String, Double) {
            let spoken = sample.rawValue
            let path = root.appending(path: "synthetic-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: path) }
            let samples = try SyntheticVoice.samples(spoken, at: path)
            let started = ContinuousClock.now
            let text = try await Whisper.recognize(
                samples: samples, model: model, files: files, executable: executable)
            let elapsed = started.duration(to: .now).components
            let duration = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            func words(_ value: String) -> [Substring] {
                value.lowercased().split { !$0.isLetter && !$0.isNumber }
            }
            let matches = words(spoken) == words(text)
            heard[sample] = text
            decodes += 1
            if matches { exact += 1 }
            // Inputs and outputs here are generated from these test constants.
            journeyLog(
                "ORBIT_VOICE_JOURNEY decode=\(decodes) exact=\(matches) ms=\(Int(duration)) input=[\(spoken)] heard=[\(text)]"
            )
            return (text, duration)
        }
    }

    @MainActor final class LiveSpeechJourneyTests: XCTestCase {
        private let environment = ProcessInfo.processInfo.environment
        private let fm = FileManager.default

        private func source(in studio: Studio, root: URL) async throws -> JourneySource {
            let executable = studio.config.projectRoot.appending(path: "build/whisper/whisper-cli")
            guard fm.isExecutableFile(atPath: executable.path) else {
                throw UserIssue("Build the local Whisper helper first.")
            }
            let selected = environment["ORBIT_VOICE_JOURNEY_MODELS"]
            let requested = environment["ORBIT_VOICE_JOURNEY_MODEL"]
            let defaults = ["tiny.en", "base.en"]
            // The larger download is only for an explicitly named test model.
            let supported = defaults + ["small.en"]
            guard requested.map(supported.contains) ?? true else {
                throw UserIssue("Use tiny.en, base.en or small.en.")
            }
            let existing =
                selected.map { ModelFiles(directory: URL(filePath: $0, directoryHint: .isDirectory)) }
                ?? .local
            for id in requested.map({ [$0] }) ?? defaults {
                let model = try SpeechModel.lookup(id)
                if fm.fileExists(atPath: existing.location(model).path) {
                    _ = try await existing.verified(model)
                    return JourneySource(
                        model: model, files: existing, executable: executable, root: root)
                }
            }
            guard selected == nil else {
                throw UserIssue("Expected verified English weights in the selected directory.")
            }
            // Explicit build flag only. Install the pinned English model inside
            // this private test folder, removed on success or failure.
            let files = ModelFiles(
                directory: root.appending(path: "Models", directoryHint: .isDirectory))
            let model = try SpeechModel.lookup(requested ?? "tiny.en")
            try await files.install(model) { _ in }
            return JourneySource(model: model, files: files, executable: executable, root: root)
        }

        private func wait(_ condition: String, _ studio: Studio, until check: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(8))
            while !check() {
                if studio.problem != nil { throw UserIssue("Live issue while waiting for \(condition)") }
                guard ContinuousClock.now < end else {
                    throw UserIssue("Timed out waiting for \(condition)")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func testOneSessionAcrossReaderPlaybackAndFileReview() async throws {
            guard let interval = Int(environment["ORBIT_VOICE_JOURNEY_SECONDS"] ?? "0"),
                (0...3600).contains(interval)
            else { throw UserIssue("Choose 0 through 3600 seconds.") }
            let root = URL(
                filePath: "/private/tmp/orbit-journey-\(UUID().uuidString)", directoryHint: .isDirectory)
            let state = root.appending(path: "State", directoryHint: .isDirectory)
            let papers = root.appending(path: "Papers", directoryHint: .isDirectory)
            let scratch = root.appending(path: "Drafts", directoryHint: .isDirectory)
            try fm.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: root) }
            for url in [state, papers, scratch] {
                try fm.createDirectory(
                    at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let app = Studio(testDirectory: state)
            guard app.isTesting else { throw UserIssue("Test Studio required.") }
            let source = try await source(in: app, root: root)
            let document = papers.appending(path: "Daylight.pdf")
            let original = try Data(
                contentsOf: app.config.projectRoot.appending(
                    path: "fixtures/desktop/reader/Daylight.pdf"))
            try original.write(to: document, options: .withoutOverwriting)
            let media = root.appending(path: "Rainfall.wav")
            try LocalAudioFixture.silence(seconds: 30).write(to: media, options: .withoutOverwriting)
            app.preferences.onboarded = true
            app.preferences.provider = .mock
            app.preferences.localOnly = true
            app.preferences.startMode = .background
            app.preferences.useWhisper = true
            app.preferences.whisperModel = source.model.id
            app.preferences.speakResponses = false
            app.preferences.sites = ["https://unassigned.invalid"]
            app.environment.foreground = {
                XCTFail("Foreground access"); throw CancellationError()
            }
            app.environment.installed = { _ in
                XCTFail("Native launch"); throw CancellationError()
            }
            #if DEBUG
                app.live.testLookup = { _ in
                    XCTFail("Public lookup"); throw CancellationError()
                }
                app.documents.testDelivery = { _, _ in
                    XCTFail("External document"); throw CancellationError()
                }
            #endif
            await app.connect()
            do {
                guard app.connection == .online else { throw UserIssue("Engine offline") }
                app.newAgent()
                app.live.start(app, listen: true, window: false, lookup: false, using: source)
                try await exercise(
                    app, source: source, id: try XCTUnwrap(app.live.id), interval: interval,
                    document: document, media: media, scratch: scratch)
                XCTAssertEqual(try Data(contentsOf: document), original)
                XCTAssertTrue(try fm.contentsOfDirectory(atPath: scratch.path).isEmpty)
            } catch {
                app.live.stop(app)
                await app.shutdown()
                // Keep a failed journey failed. Transcribe remaining phrases
                // as separate recognition diagnostics without dispatch so an
                // early error cannot obscure other recognition weaknesses.
                if source.decodes > 0 && !Task.isCancelled {
                    journeyLog("ORBIT_VOICE_JOURNEY remaining_speech_only=true")
                    for sample in Utterance.allCases where source.heard[sample] == nil {
                        if Task.isCancelled { break }
                        _ = try? await source.decode(sample)
                    }
                }
                throw error
            }
            await app.shutdown()
        }

        private func exercise(
            _ app: Studio, source: JourneySource, id: UUID, interval: Int,
            document: URL, media: URL, scratch: URL
        ) async throws {
            let started = ContinuousClock.now
            let recovery = environment["ORBIT_VOICE_JOURNEY_RECOVERY"] == "1"
            var restatements = 0
            var reviewedSuggestions = 0
            var finals = 0
            var accepted = false
            defer {
                journeyLog(
                    "ORBIT_VOICE_JOURNEY passed=\(accepted) model=\(source.model.id) recovery=\(recovery) restatements=\(restatements) reviewed_suggestions=\(reviewedSuggestions) synthetic=true muted=true finals=\(finals) decodes=\(source.decodes) exact=\(source.exact) starts=\(source.starts) tasks=\(app.snapshot.tasks.count) idle_s=\(interval) elapsed=\(started.duration(to:.now))"
                )
            }

            func safe() throws {
                guard app.connection == .online, app.snapshot.tasks.isEmpty,
                    app.snapshot.bindings.isEmpty,
                    !app.confirmRemote, app.pendingRemote == nil, app.live.sharing.isEmpty,
                    !app.live.windowEnabled, !app.live.lookupAllowed, !app.appleSpeechNetwork,
                    !app.openAIVoiceEnabled, app.reader.spentCalls == 0, app.reader.pending == nil,
                    !app.localAudio.isPlaying || app.localAudio.isMuted
                else { throw UserIssue("Unexpected authority or task during speech test.") }
            }
            func ready() async throws -> JourneySource.Callback {
                try await wait("the next phrase", app) { app.microphoneActive && source.callback != nil }
                try safe()
                guard app.live.id == id, app.listeningContinuously, app.draft.isEmpty,
                    !app.launching, app.problem == nil, let callback = source.callback
                else { throw UserIssue("The original listening session is unavailable.") }
                return callback
            }
            @discardableResult func speak(_ sentence: Utterance) async throws -> JourneySource.Callback {
                let callback = try await ready()
                let turn = source.starts
                let (words, latency) = try await source.decode(sentence)
                guard app.microphoneActive, app.live.id == id, turn == source.starts else {
                    throw UserIssue("Capture changed mid-utterance.")
                }
                source.callback = nil
                callback(.final(words, confident: true, latencyMs: latency))
                finals += 1
                try await wait("turn \(finals)", app) { !app.launching }
                try safe()
                guard app.problem == nil else { throw UserIssue("Unresolved speech turn \(finals)") }
                return callback
            }
            func idle(_ seconds: Int) async throws {
                _ = try await ready()
                let end = ContinuousClock.now.advanced(by: .seconds(seconds))
                while .now < end {
                    try await Task.sleep(until: min(end, ContinuousClock.now.advanced(by: .seconds(2))))
                    try safe()
                    guard app.live.id == id, app.listeningContinuously, app.microphoneActive,
                        !app.reader.visible, !app.localAudio.showing, app.draft.isEmpty,
                        !app.liveFileReview, app.problem == nil, source.callback != nil
                    else { throw UserIssue("Session changed during idle monitoring.") }
                }
                journeyLog("ORBIT_VOICE_JOURNEY idle_verified=\(seconds)")
            }
            func page(_ number: Int) throws {
                guard app.reader.pinned, app.reader.name == "Daylight.pdf", app.reader.pageCount == 3,
                    app.reader.page == number, app.reader.grant?.window.displays(page: number) == true
                else { throw UserIssue("The PDF viewer did not display page \(number).") }
            }

            try await speak(.ambient)
            guard app.draft.isEmpty, !app.launching, !app.liveFileReview else {
                throw UserIssue("Ambient speech triggered a command.")
            }
            try await idle(interval / 2)
            let partial = try await ready()
            let (preview, partialLatency) = try await source.decode(.partial)
            partial(.partial(preview))
            try await Task.sleep(for: .milliseconds(180))
            guard app.voiceTranscript == preview, !app.documents.needsReview, !app.reader.visible,
                app.draft.isEmpty, !app.launching
            else { throw UserIssue("An unfinished phrase triggered a command.") }
            let old = try await speak(.open)
            guard app.documents.needsReview, app.documents.application == .reader,
                !app.microphoneActive, app.reader.grant == nil
            else { throw UserIssue("Expected a PDF folder review.") }
            try await app.documents.selectFolder(
                document.deletingLastPathComponent(), reuse: false, studio: app)
            // Strict runs never accept a near match. In recovery mode a
            // separate test reviewer can select a single corroborated
            // suggestion. With no suggestions, allow one fresh request.
            if recovery, app.documents.matches?.isEmpty == true,
                app.documents.suggestions.isEmpty
            {
                guard app.reader.grant == nil, !app.microphoneActive, !app.documents.partial
                else { throw UserIssue("Unexpected access after an empty search.") }
                app.documents.dismiss(app)
                guard app.documents.folder == nil, app.draft.isEmpty else {
                    throw UserIssue("Search not revoked.")
                }
                restatements += 1
                journeyLog("ORBIT_VOICE_JOURNEY first_search=empty new_spoken_request=true")
                try await speak(.partial)
                guard app.documents.needsReview, app.documents.application == .reader,
                    !app.microphoneActive, app.reader.grant == nil
                else { throw UserIssue("Expected a fresh folder review.") }
                try await app.documents.selectFolder(
                    document.deletingLastPathComponent(), reuse: false, studio: app)
            }
            var candidates = app.documents.matches ?? []
            if recovery, candidates.isEmpty, !app.documents.suggestions.isEmpty {
                guard !app.microphoneActive, !app.documents.partial, app.documents.needsReview,
                    app.reader.grant == nil, !app.reader.visible
                else { throw UserIssue("The suggestion was not held for review.") }
                candidates = app.documents.suggestions
                reviewedSuggestions += 1
                journeyLog("ORBIT_VOICE_JOURNEY similar_name=true explicit_test_review=true")
            }
            guard let file = candidates.first, file.relative == document.lastPathComponent,
                candidates.count == 1, app.reader.grant == nil
            else { throw UserIssue("Unexpected PDF candidate.") }
            try await app.documents.openReviewed(file, studio: app)
            try page(1)
            XCTAssertNil(app.documents.folder)
            try await speak(.last)
            try page(3)
            try await speak(.previous)
            try page(2)
            try await speak(.first)
            try page(1)
            try await speak(.scroll)
            try page(2)

            try await speak(.play)
            let audio = app.localAudio
            guard audio.needsReview, !audio.isPlaying, !app.microphoneActive, !app.reader.pinned,
                audio.name?.lowercased() == "rainfall"
            else { throw UserIssue("Expected a local audio review.") }
            try await audio.selectFile(media, studio: app)
            try await wait("muted playback", app) { audio.currentSeconds > 0.2 }
            guard audio.isPlaying, audio.isMuted else { throw UserIssue("Playback was not muted.") }
            try await speak(.pause)
            guard audio.isPaused, !audio.isPlaying else { throw UserIssue("Playback did not pause.") }
            let position = audio.currentSeconds
            try await Task.sleep(for: .milliseconds(420))
            XCTAssertEqual(audio.currentSeconds, position, accuracy: 0.06)
            try await speak(.resume)
            try await wait("resumed playback", app) {
                audio.isPlaying && audio.currentSeconds > position + 0.15
            }
            try await speak(.stopPlayback)
            guard !audio.showing, !audio.isPlaying, audio.currentSeconds == 0 else {
                throw UserIssue("Playback access remained active.")
            }
            try await speak(.returnToDocument)
            try page(2)
            try await speak(.jump)
            try page(3)
            try await speak(.close)
            guard !app.reader.visible else { throw UserIssue("PDF grant not released.") }
            try await idle(interval - interval / 2)

            let reviewer = try await speak(.newFile)
            let files = app.liveFiles
            guard files.needsReview, !app.microphoneActive, files.offer == nil else {
                throw UserIssue("Expected file review.")
            }
            try await files.selectFolder(scratch, reuse: false, studio: app)
            let offer = try XCTUnwrap(files.offer)
            guard let heard = source.heard[.newFile],
                let marker = heard.range(of: " with text ", options: .caseInsensitive),
                offer.description.lowercased().contains("agenda"),
                let content = offer.content, content == String(heard[marker.upperBound...])
            else { throw UserIssue("Unexpected file proposal.") }
            let matched =
                content.trimmingCharacters(in: .punctuationCharacters).lowercased() == "morning meeting"
            journeyLog(
                "ORBIT_VOICE_JOURNEY draft_verbatim=true draft_matches_intent=\(matched) committed=false"
            )
            let (yes, ms) = try await source.decode(.approval)
            // Simulate a late recognition from the previous turn after review began.
            reviewer(.final(yes, confident: true, latencyMs: ms))
            try await Task.sleep(for: .milliseconds(200))
            guard files.offer?.id == offer.id, !app.microphoneActive,
                try fm.contentsOfDirectory(atPath: scratch.path).isEmpty
            else { throw UserIssue("Speech accepted a file change.") }
            files.dismiss(app)
            do {
                try await files.confirm(offer.id, studio: app)
                XCTFail("Revoked file permission accepted")
            } catch {}
            _ = try await ready()
            try await speak(.stopListening)
            guard !app.live.active, !app.listeningContinuously, !app.microphoneActive,
                files.folder == nil
            else { throw UserIssue("Listening permission was not revoked.") }
            old(.final(preview, confident: true, latencyMs: partialLatency))
            try await Task.sleep(for: .milliseconds(400))
            try safe()
            guard !app.live.active, !app.documents.needsReview, app.draft.isEmpty, !app.microphoneActive
            else { throw UserIssue("Stale speech restarted Live.") }
            if !recovery && !matched { throw UserIssue("Dictated draft differed from requested text.") }
            accepted = true
        }
    }
#endif
