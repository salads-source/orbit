#if ORBIT_ENGINE_TEST && ORBIT_SESSION_SOAK
    import Foundation
    import OrbitAudio
    import OrbitCore
    import SpeechFixtureSupport
    import XCTest
    @testable import OrbitUI
    @testable import OrbitWhisper

    /// Feed real, independently transcribed synthetic speech through the production
    /// continuous session without opening a microphone or impersonating a user.
    @MainActor private final class PhraseSource: SpeechRecognizer {
        typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
        var callback: Callback?
        var starts = 0
        func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
            XCTAssertEqual(mode, .continuous)
            XCTAssertFalse(configuration.appleNetwork)
            callback = receive
            starts += 1
        }
        func cancel() { callback = nil }
        func finish() { XCTFail("Session should discard input") }
    }

    @MainActor final class SustainedStudioTests: XCTestCase {
        private func wait(_ seconds: Int = 45, for reason: String, _ ok: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !ok() {
                guard ContinuousClock.now < end else { throw UserIssue("Timed out awaiting " + reason) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        func testBackgroundAcrossCommandsAndIdle() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let root = URL(filePath: "/private/tmp/orbit-chrome-xct-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let app = Studio(testDirectory: root)
            let source = PhraseSource()
            let peer = Process()
            let pipe = Pipe()
            func close() async {
                app.listening.stop()
                try? pipe.fileHandleForWriting.close()
                await app.shutdown()
                for _ in 0..<100 where peer.isRunning { try? await Task.sleep(for: .milliseconds(30)) }
                if peer.isRunning { peer.terminate() }
                if !peer.isRunning { try? FileManager.default.removeItem(at: root) }
            }
            do {
                let files = ModelFiles(directory: root.appending(path: "Models"))
                let model = try SpeechModel.lookup("tiny.en")
                try await files.install(model) { _ in }
                let executable = app.config.projectRoot.appending(path: "build/whisper/whisper-cli")
                await app.connect()
                guard app.connection == .online else { throw UserIssue("Engine offline") }
                let script = app.config.projectRoot.appending(path: "engine/tests/desktop_sustained.py")
                peer.executableURL = app.config.python
                peer.arguments = ["-I", "-B", script.path, root.path]
                peer.standardInput = pipe
                try peer.run()
                try await wait(for: "Chrome") {
                    !peer.isRunning
                        || (FileManager.default.fileExists(atPath: root.appending(path: "ready").path)
                            && app.snapshot.bindings.count == 1)
                }
                let tab = try XCTUnwrap(app.snapshot.bindings.first)
                let site = "https://desk.orbit.invalid"
                guard tab.origin == site, peer.isRunning else {
                    throw UserIssue("Wrong browser fixture")
                }
                app.selectTarget(tab.target)
                app.mode = .background
                app.preferences.provider = .apple
                app.preferences.localOnly = true
                app.preferences.continuousVoice = true
                app.preferences.sendDictation = true
                app.listening.start(app, using: source) { false }
                let turns = [
                    "London", "mark", "Paris", "refresh", "Berlin", "mark", "Tokyo",
                    "refresh", "Seattle", "mark", "Rome", "refresh",
                ]
                let seconds =
                    Int(ProcessInfo.processInfo.environment["ORBIT_SESSION_SECONDS"] ?? "") ?? 1200
                guard (0...2400).contains(seconds) else { throw UserIssue("Invalid duration") }
                let start = ContinuousClock.now
                var prior = "Search"
                var ids = Set<String>()
                var nonces = Set<String>()
                var calls = 0.0
                var transcriptions = 0
                for (n, turn) in turns.enumerated() {
                    let deadline = start.advanced(
                        by: .milliseconds(n * seconds * 1000 / (turns.count - 1)))
                    while ContinuousClock.now < deadline {
                        try await Task.sleep(
                            until: min(deadline, ContinuousClock.now.advanced(by: .seconds(2))))
                        guard app.connection == .online, app.microphoneActive, app.listeningContinuously,
                            app.snapshot.bindings.first == tab, app.snapshot.tasks.count == n,
                            peer.isRunning
                        else { throw UserIssue("Session changed while awaiting the next command") }
                    }
                    let search = n.isMultiple(of: 2)
                    let button = search ? "Search" : turn == "mark" ? "Mark as read" : "Load messages"
                    let goal =
                        search
                        ? "Search for \(turn) using the search box and button." : "Click \(button)"
                    let expected =
                        search
                        ? "Results for \(turn)"
                        : turn == "mark" ? "Message read" : "Two more sample messages"
                    let voice = search && n != 4 && n != 8
                    let old = source.callback
                    let starts = source.starts
                    app.verifyText = expected
                    app.finishOnMatch = true
                    try await wait(5, for: "fresh utterance") {
                        source.starts > starts && source.callback != nil && app.microphoneActive
                            && app.listeningContinuously
                    }
                    // Changing the visible check retires an in-flight utterance.
                    old?(.final("Click an unrelated button", confident: true, latencyMs: 1))
                    let callback = try XCTUnwrap(source.callback)
                    if voice {
                        let wav = root.appending(path: "utterance-\(n).wav")
                        let samples = try SyntheticVoice.samples(goal, at: wav)
                        try FileManager.default.removeItem(at: wav)
                        let then = ContinuousClock.now
                        let transcript = try await Whisper.recognize(
                            samples: samples, model: model, files: files, executable: executable)
                        let elapsed = then.duration(to: .now).components
                        let duration =
                            Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                        guard transcript.contains(turn),
                            transcript.localizedCaseInsensitiveContains("search")
                        else { throw UserIssue("Misheard synthetic utterance \(n)") }
                        callback(.partial("Search"))
                        XCTAssertEqual(app.snapshot.tasks.count, n)
                        XCTAssertFalse(app.launching)
                        callback(.final(transcript, confident: true, latencyMs: duration))
                        transcriptions += 1
                    } else {
                        app.draft = goal
                        app.submit()
                    }
                    let verbs = search ? ["type", "click"] : ["click"]
                    for verb in verbs {
                        try await wait(for: "proposal \(n)") {
                            if app.problem != nil { return true }
                            guard let task = app.commandAgent, !ids.contains(task.id) else {
                                return false
                            }
                            if task.state.isTerminal || task.state == .paused { return true }
                            guard let prompt = task.confirmation else { return false }
                            return !nonces.contains(prompt.nonce)
                        }
                        let task = try XCTUnwrap(app.commandAgent, app.problem ?? "Missing task")
                        let review = try XCTUnwrap(task.confirmation, app.problem ?? task.summary)
                        guard task.target == tab.target, task.mode == .background,
                            task.provider == "apple",
                            task.preview?["source"]?.string == "chrome",
                            task.preview?["origin"]?.string == site,
                            task.preview?["image"] == nil,
                            !String(describing: task.preview).contains("TAB-B-PRIVATE"),
                            case .array(let rows) = task.preview?["elements"]
                        else { throw UserIssue("Invalid observation") }
                        let role = verb == "type" ? "textbox" : "button"
                        let label = verb == "type" ? prior : button
                        let action = verb == "type" ? "Type “\(turn)”" : "Click"
                        let matches = rows.filter {
                            $0["role"]?.string == role && $0["text"]?.string == label
                        }
                        guard matches.count == 1, let id = matches[0]["id"]?.string,
                            review.verb.rawValue == verb,
                            review.description
                                == "\(action) → \(tab.target) · \(site) · \(role) “\(label)” (\(id))",
                            nonces.insert(review.nonce).inserted
                        else {
                            throw UserIssue(
                                "Unexpected \(review.verb.rawValue) proposal on turn \(n) for \(verb) (\(matches.count) labels)"
                            )
                        }
                        callback(.final("Approve", confident: true, latencyMs: 2))
                        XCTAssertEqual(app.review?.confirmation?.nonce, review.nonce)
                        app.decide(task, allow: true)
                    }
                    try await wait(for: "verification \(n)") {
                        guard let task = app.commandAgent else { return app.problem != nil }
                        return app.problem != nil || task.state == .paused || task.state.isTerminal
                            || (task.state == .waitingForUser && task.confirmation == nil)
                            || task.confirmation.map { !nonces.contains($0.nonce) } == true
                    }
                    let result = try XCTUnwrap(app.commandAgent)
                    print(
                        "Studio receipt", n, result.state, result.history.map { $0.prefix(24) },
                        app.listeningContinuously, app.listening.status, app.draft.isEmpty)
                    if result.state == .completed && app.listeningContinuously {
                        try await wait(5, for: "listener") { app.microphoneActive }
                    }
                    guard result.state == .completed, ids.insert(result.id).inserted,
                        Array(result.history.prefix(verbs.count)) == verbs.map({ $0 + " · VERIFIED" }),
                        result.history.dropFirst(verbs.count).allSatisfy({
                            $0.hasPrefix("read · VERIFIED")
                        }),
                        String(describing: result.preview).contains(expected),
                        !String(describing: result.preview).contains("TAB-B-PRIVATE"),
                        app.snapshot.tasks.count == n + 1, app.listeningContinuously,
                        app.microphoneActive
                    else { throw UserIssue("Incomplete turn \(n) \(app.problem ?? result.summary)") }
                    calls += result.metrics["llm_calls"]?.double ?? 0
                    if search { prior = "Search: " + turn }
                    try pipe.fileHandleForWriting.write(
                        contentsOf: JSONEncoder().encode(turn) + Data([10]))
                    try await wait(8, for: "browser witness") {
                        !peer.isRunning
                            || FileManager.default.fileExists(
                                atPath: root.appending(path: "checked-\(n+1)").path)
                    }
                    guard peer.isRunning else { throw UserIssue("Independent verification failed") }
                    print(
                        "Studio witness", n + 1, voice ? "Whisper" : "typed", verbs, "elapsed",
                        start.duration(to: .now))
                }
                let stale = source.callback
                app.talk()
                stale?(.final("Search for something else", confident: true, latencyMs: 2))
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertFalse(app.listeningContinuously)
                XCTAssertFalse(app.microphoneActive)
                XCTAssertEqual(app.snapshot.tasks.count, turns.count)
                XCTAssertEqual(nonces.count, 18)
                XCTAssertEqual(transcriptions, 4)
                XCTAssertGreaterThan(calls, 0)
                print(
                    "Studio totals", ids.count, nonces.count, transcriptions, calls,
                    start.duration(to: .now))
                try pipe.fileHandleForWriting.write(contentsOf: Data("null\n".utf8))
                try await wait(10, for: "peer exit") { !peer.isRunning }
                XCTAssertEqual(peer.terminationStatus, 0)
            } catch {
                await close()
                throw error
            }
            await close()
        }
    }
#endif
