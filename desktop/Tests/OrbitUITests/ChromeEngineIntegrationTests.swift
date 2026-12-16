#if ORBIT_ENGINE_TEST || ORBIT_APPLE_MODEL_TEST
    import Foundation
    import OrbitAudio
    import OrbitCore
    import XCTest
    @testable import OrbitUI
    #if ORBIT_WHISPER_SMOKE && ORBIT_APPLE_MODEL_TEST
        import SpeechFixtureSupport
        @testable import OrbitWhisper
    #endif

    /// Submit a real background instruction through the same Studio used by the
    /// command panel. The child fixture's other Chrome window stays active.
    @MainActor final class ChromeEngineIntegrationTests: XCTestCase {
        func testDesktopToAssignedChrome() async throws {
            try await checkAssignedChrome(apple: false)
        }

        #if ORBIT_APPLE_MODEL_TEST
            func testAppleBackgroundSearch() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                try await checkAssignedChrome(apple: true)
            }
        #endif

        #if ORBIT_WHISPER_SMOKE && ORBIT_APPLE_MODEL_TEST
            func testSpeechToAssignedChrome() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                let dir = URL(fileURLWithPath: "/private/tmp/orbit-test-audio-\(UUID().uuidString)")
                try FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: dir) }
                let samples = try SyntheticVoice.samples(
                    "Search for London using the search box and button.",
                    at: dir.appending(path: "synthetic.wav"))
                let executable = URL(filePath: #filePath).deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent().appending(
                        path: "build/whisper/whisper-cli")
                let model = try SpeechModel.lookup("tiny.en")
                let files = ModelFiles(directory: dir.appending(path: "Models"))
                try await files.install(model) { _ in }
                let started = ContinuousClock.now
                let transcript = try await Whisper.recognize(
                    samples: samples, model: model, files: files, executable: executable)
                let elapsed = started.duration(to: .now).components
                let latency = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                try files.remove(model)
                guard transcript.contains("London"),
                    transcript.localizedCaseInsensitiveContains("search")
                else { XCTFail("Unexpected synthetic transcript: \(transcript)"); return }
                print("Local synthetic Whisper transcript", transcript, latency, "ms")
                try await checkAssignedChrome(apple: true, speech: (transcript, latency))
            }
        #endif

        private func checkAssignedChrome(apple: Bool, speech: (String, Double)? = nil) async throws {
            let scratch = URL(fileURLWithPath: "/private/tmp/orbit-chrome-xct-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let studio = Studio(testDirectory: scratch)
            let peer = Process()
            let control = Pipe()
            func cleanup() async {
                try? control.fileHandleForWriting.close()
                await studio.shutdown()
                if peer.isRunning { peer.terminate() }
                for _ in 0..<80 where peer.isRunning {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if !peer.isRunning { try? FileManager.default.removeItem(at: scratch) }
            }
            do {
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("Unable to start test child") }
                let script = studio.config.projectRoot.appendingPathComponent(
                    "engine/tests/desktop_chrome.py")
                peer.executableURL = studio.config.python
                peer.arguments = [
                    "-I", "-B", script.path, scratch.path,
                    speech != nil ? "speech" : apple ? "search" : "message",
                ]
                peer.standardInput = control
                try peer.run()
                let ready = scratch.appendingPathComponent("ready").path
                for _ in 0..<400 where peer.isRunning {
                    if FileManager.default.fileExists(atPath: ready)
                        && studio.snapshot.bindings.count == 1
                    {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: ready))
                let tab = try XCTUnwrap(studio.snapshot.bindings.first)
                guard tab.origin == "https://desk.orbit.invalid" else {
                    throw UserIssue("Expected synthetic origin")
                }
                studio.selectTarget(tab.target)
                studio.mode = .background
                let term = speech == nil ? "Laurel" : "London"
                let expected = apple ? "Results for " + term : "Message read"
                studio.preferences.provider = apple ? .apple : .mock
                studio.preferences.localOnly = true
                studio.verifyText = expected
                if let (transcript, latency) = speech {
                    studio.preferences.sendDictation = true
                    let scope = CommandScope(studio)
                    studio.receiveSpeech(.partial("Search for"), mode: .phrase, initial: scope)
                    XCTAssertEqual(studio.voiceTranscript, "Search for")
                    XCTAssertNil(studio.commandAgent)
                    XCTAssertFalse(studio.launching)
                    studio.receiveSpeech(
                        .final(transcript, confident: true, latencyMs: latency),
                        mode: .phrase, initial: scope)
                    XCTAssertEqual(studio.lastVoiceMS, latency)
                } else {
                    studio.draft =
                        apple
                        ? "Search for Laurel using the search box and button." : "Click Mark as read"
                    studio.submit()
                }
                let verbs = apple ? ["type", "click"] : ["click"]
                var reviewed = Set<String>()
                for verb in verbs {
                    for _ in 0..<420 {
                        if studio.problem != nil { break }
                        if let task = studio.commandAgent {
                            if task.state.isTerminal || task.state == .paused { break }
                            if let approval = task.confirmation, !reviewed.contains(approval.nonce) {
                                break
                            }
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let proposal = try XCTUnwrap(studio.commandAgent, studio.problem ?? "No proposal")
                    let consent = try XCTUnwrap(proposal.confirmation, proposal.summary)
                    guard consent.verb.rawValue == verb, consent.description.contains(tab.origin),
                        consent.description.contains(apple ? "Search" : "Mark as read"),
                        verb != "type" || consent.description.contains(term),
                        !String(describing: proposal.preview).contains("TAB-B-PRIVATE"),
                        proposal.target == tab.target, proposal.provider == (apple ? "apple" : "mock"),
                        proposal.mode == .background, reviewed.insert(consent.nonce).inserted
                    else { throw UserIssue("Unexpected proposal for the test assignment.") }
                    studio.decide(proposal, allow: true)
                }
                for _ in 0..<420
                where studio.commandAgent?.state.isTerminal != true && studio.problem == nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let result = try XCTUnwrap(studio.commandAgent)
                XCTAssertEqual(result.state, .completed, studio.problem ?? result.summary)
                XCTAssertEqual(
                    Array(result.history.prefix(verbs.count)), verbs.map { $0 + " · VERIFIED" })
                XCTAssertTrue(String(describing: result.preview).contains(expected))
                if apple {
                    XCTAssertGreaterThanOrEqual(result.metrics["llm_calls"]?.double ?? 0, 3)
                    print("On-device Chrome search", result.state, reviewed.count, "distinct approvals")
                }
                XCTAssertFalse(String(describing: result.preview).contains("TAB-B-PRIVATE"))
                studio.preferences.excludedApps.insert("com.google.Chrome")
                XCTAssertThrowsError(try studio.scope(tab.target))
                for _ in 0..<60 where studio.commandAgent?.preview != nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let retired = try XCTUnwrap(studio.commandAgent)
                XCTAssertEqual(retired.id, result.id)
                XCTAssertTrue(retired.history.isEmpty)
                XCTAssertNil(retired.preview)
                XCTAssertEqual(retired.state, .completed)
                try control.fileHandleForWriting.write(contentsOf: Data("1".utf8))
                for _ in 0..<120 where peer.isRunning { try await Task.sleep(for: .milliseconds(50)) }
                guard !peer.isRunning else { throw UserIssue("Browser did not exit") }
                XCTAssertEqual(peer.terminationStatus, 0)
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }
#endif
