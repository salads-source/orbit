import Foundation
import OrbitAudio
import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor private final class ArrowInput: SpeechRecognizer {
    typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
    var inputs: [Callback] = []
    var sent: [DirectArrow] = []
    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
        XCTAssertEqual(mode, .continuous)
        XCTAssertFalse(configuration.appleNetwork)
        inputs.append(receive)
    }
    func cancel() {}
    func finish() { XCTFail("An interrupted turn cannot finalize speech.") }
}

@MainActor final class ArrowControlsTests: XCTestCase {
    private let site = "https://puzzle.invalid"

    private func task(
        id: String = "a", time: Double = 101, origin: String? = nil, generation: Int = 7,
        state: Agent.State = .waitingForUser, eligible: Bool? = true, goal: String = "Open page",
        history: [String] = [], masks: Bool = false, target: String = "web", mode: Mode = .autonomous,
        proposal: Bool = false
    ) throws -> Agent {
        var item: [String: Any] = [
            "id": id, "target": target, "mode": mode.rawValue, "goal": goal, "provider": "openai",
            "state": state.rawValue, "summary": "Synthetic",
            "created_at": 100, "updated_at": time, "priority": 5, "history": history, "metrics": [:],
            "awaiting_instruction": state == .waitingForUser,
            "preview": [
                "source": "playwright", "origin": origin ?? site, "generation": generation,
                "masked_regions": masks ? [["x": 100]] : [],
            ] as [String: Any],
        ]
        item["arrow_eligible"] = eligible
        if proposal {
            item["confirmation"] = [
                "nonce": "review", "description": "Wait", "verb": "press", "expires_at": 999_999,
            ]
        }
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: item))
    }

    private func fixture(arm: Bool = false, continuous: Bool = true) throws -> (Studio, ArrowInput) {
        let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
        app.preferences.continuousVoice = continuous
        app.preferences.provider = .openai
        app.preferences.localOnly = false
        app.preferences.sites = [site]
        app.connection = .online
        app.target = "automatic"
        app.mode = .background
        app.environment.foreground = {
            XCTFail("A direction must not inspect the foreground.")
            throw UserIssue("Unavailable")
        }
        app.apply(Snapshot(tasks: [try task()]))
        app.activeCommand = "a"
        app.selected = "a"
        app.activeScopes["a"] = site
        app.runPolicy["a"] = app.policy(target: "web", scope: site)
        app.remoteEndpoints["a"] = ["https://planner.invalid"]
        app.automaticTasks["a"] = ContinuationAuthority(CommandScope(app))
        let input = ArrowInput()
        app.arrows = ArrowControls { _, command in input.sent.append(command) }
        if arm { try enable(app) }
        return (app, input)
    }

    private func enable(_ app: Studio) throws {
        app.arrows.request(app)
        let review = try XCTUnwrap(app.arrows.review)
        XCTAssertEqual(review.page.origin, site)
        app.arrows.enable(app, id: review.id)
        XCTAssertNotNil(app.arrows.grant)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw UserIssue("Synthetic arrow turn did not settle.")
    }

    #if ORBIT_ENGINE_TEST
        func testArrowControlsFitBothAppearances() async throws {
            _ = NSApplication.shared
            for dark in [false, true] {
                for arm in [false, true] {
                    let (studio, _) = try fixture(arm: arm)
                    if !arm {
                        studio.arrows.request(studio)
                        XCTAssertNotNil(studio.arrows.review)
                    }
                    let root = CommandBar(studio)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let view = NSHostingView(rootView: root)
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: 646, height: 360),
                        styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    try await Task.sleep(for: .milliseconds(90))
                    let size = view.fittingSize
                    XCTAssertEqual(size.width, 646, accuracy: 1)
                    XCTAssertGreaterThan(size.height, arm ? 150 : 225)
                    XCTAssertLessThan(size.height, 540)
                    window.setContentSize(size)
                    view.layoutSubtreeIfNeeded()
                    let cache = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: cache)
                    let data = try XCTUnwrap(cache.representation(using: .png, properties: [:]))
                    XCTAssertGreaterThan(data.count, 500)
                    if ProcessInfo.processInfo.environment["ORBIT_SEQUENCE_RENDERS"] == "1" {
                        let file = "arrows-\(dark ? "dark" : "light")-\(arm ? "on" : "review").png"
                        let path = URL(filePath: #filePath).deletingLastPathComponent()
                            .deletingLastPathComponent().deletingLastPathComponent()
                            .appending(path: ".build/\(file)")
                        try data.write(to: path, options: .atomic)
                    }
                    studio.arrows.stop(studio)
                    window.contentView = nil
                }
            }
        }
    #endif

    func testExplicitConsentWithNoAmbientActivationOrFallback() throws {
        let (app, input) = try fixture()
        app.draft = "left"
        app.submit()
        XCTAssertNil(app.pendingRemote)
        XCTAssertNil(app.arrows.turn)
        XCTAssertFalse(app.launching)
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertTrue(app.arrows.canRequest(app))
        app.arrows.request(app)
        let old = try XCTUnwrap(app.arrows.review)
        app.testTranscript("move left", final: true)
        XCTAssertNil(app.arrows.grant)
        app.apply(Snapshot(tasks: [try task(time: 102)]))
        app.arrows.enable(app, id: old.id)
        XCTAssertNil(app.arrows.turn)
        try enable(app)
        defer { app.arrows.stop(app) }
        for invalid in ["Open example.org", "left twice", "approve", "Move up and click", "left?"] {
            app.draft = invalid
            app.submit()
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.arrows.busy)
            XCTAssertFalse(app.launching)
        }
        XCTAssertEqual(app.arrows.grant?.remaining, 24)
        XCTAssertTrue(input.sent.isEmpty)
    }

    func testDirectionOnlyMicrophoneLeaseCannotStartOtherTasksOrBecomePermanent() async throws {
        let (app, input) = try fixture(continuous: false)
        let original = app.preferences
        XCTAssertFalse(app.canListenBetweenTurns)
        try enable(app)
        app.listening.start(app, using: input) { false }
        XCTAssertTrue(input.inputs.isEmpty)
        app.arrows.stop(app)
        app.arrows.request(app)
        let id = try XCTUnwrap(app.arrows.review?.id)
        app.arrows.enable(app, id: id, listen: true)
        XCTAssertTrue(app.canListenBetweenTurns)
        XCTAssertFalse(app.preferences.continuousVoice)
        // Test mode suppresses all real audio devices. Attach a synthetic source.
        app.listening.start(app, using: input) { false }
        let first = try XCTUnwrap(input.inputs.first)
        first(.final("Open a different website", confident: true, latencyMs: 1))
        try await waitFor { input.inputs.count == 2 }
        XCTAssertTrue(input.sent.isEmpty)
        XCTAssertFalse(app.launching)
        XCTAssertTrue(app.draft.isEmpty)
        let next = input.inputs[1]
        next(.final("Move left.", confident: true, latencyMs: 2))
        try await waitFor { input.sent.count == 1 }
        app.apply(
            Snapshot(tasks: [try task(time: 102, goal: "Move left.", history: ["press · VERIFIED"])]))
        try await waitFor { input.inputs.count == 3 }
        let overdue = input.inputs[2]
        let end = try XCTUnwrap(app.arrows.grant?.expires)
        app.arrows.reconcile(app, now: end)
        XCTAssertFalse(app.canListenBetweenTurns)
        XCTAssertFalse(app.listening.active)
        XCTAssertFalse(app.microphoneActive)
        XCTAssertEqual(original, app.preferences)
        overdue(.final("Open a new tab", confident: true, latencyMs: 3))
        XCTAssertEqual(input.sent.count, 1)
        XCTAssertFalse(app.launching)
        XCTAssertTrue(app.draft.isEmpty)
    }

    func testEligibilityRequiresExplicitEngineFlagAndVisibleUnmaskedPrivateBrowser() throws {
        let (app, _) = try fixture()
        for agent in [
            try task(eligible: nil), try task(eligible: false), try task(origin: ""),
            try task(state: .paused), try task(masks: true), try task(target: "chrome:abc"),
            try task(target: "demo"), try task(mode: .guide), try task(proposal: true),
        ] {
            app.apply(Snapshot(tasks: [agent]))
            XCTAssertFalse(app.arrows.canRequest(app))
        }
        app.apply(Snapshot(tasks: [try task(), try task(id: "another", proposal: true)]))
        XCTAssertFalse(app.arrows.canRequest(app))
        app.apply(Snapshot(tasks: [try task()]))
        app.preferences.readOnly = true
        XCTAssertFalse(app.arrows.canRequest(app))
        app.preferences.readOnly = false
        app.appleSpeechNetwork = true
        XCTAssertFalse(app.arrows.canRequest(app))
        app.appleSpeechNetwork = false
        XCTAssertTrue(app.arrows.canRequest(app))
        app.runPolicy["a"]?.hiddenIds = ["hidden"]
        XCTAssertFalse(app.arrows.canRequest(app))
    }

    func testBoundToEachReadyTurnAndNoQueueOrRenewal() async throws {
        let (app, input) = try fixture(arm: true)
        let deadline = try XCTUnwrap(app.arrows.grant?.expires)
        XCTAssertLessThanOrEqual(ContinuousClock.now.duration(to: deadline), .seconds(120))
        var history = [String]()
        for i in 0..<24 {
            let stamp = 101 + Double(i)
            let phrase = i.isMultiple(of: 2) ? "Press   Arrow Right!" : "Move up."
            app.draft = phrase
            app.submit()
            app.draft = "left"
            app.submit()
            app.draft = ""
            try await waitFor { input.sent.count == i + 1 }
            XCTAssertEqual(input.sent.last?.readyAt, stamp)
            XCTAssertEqual(input.sent.last?.goal, phrase)
            XCTAssertEqual(input.sent.last?.id, "a")
            XCTAssertEqual(app.arrows.grant?.expires, deadline)
            app.apply(
                Snapshot(tasks: [
                    try task(
                        time: stamp + 0.25, state: .executing, eligible: false, goal: phrase,
                        history: history)
                ]))
            XCTAssertTrue(app.arrows.busy)
            history.append("press · VERIFIED")
            app.apply(Snapshot(tasks: [try task(time: stamp + 1, goal: phrase, history: history)]))
            XCTAssertFalse(app.arrows.busy)
        }
        XCTAssertNil(app.arrows.turn)
        XCTAssertNil(app.pendingRemote)
        XCTAssertEqual(input.sent.count, 24)
    }

    func testWithdrawalAlsoCancelsScheduledDispatch() async throws {
        for change in 0...13 {
            let (app, input) = try fixture(arm: true)
            app.draft = "down"
            app.submit()
            XCTAssertTrue(app.arrows.busy)
            switch change {
            case 0: app.apply(Snapshot(tasks: [try task(generation: 8)]))
            case 1: app.activeCommand = "b"
            case 2: app.apply(Snapshot(tasks: [try task(origin: "https://other.invalid")]))
            case 3: app.arrows.stop(app)
            case 4: app.endCommandEntry()
            case 5: app.preferences.readOnly = true
            case 6: app.lockCredentials()
            case 7: app.emergencyStop()
            case 8: app.control(.cancel, "a")
            case 9: app.apply(Snapshot(tasks: [try task(proposal: true)]))
            case 11: app.foregroundChanged()
            case 12: app.selected = "another"
            case 10: app.arrows.reconcile(app, now: ContinuousClock.now.advanced(by: .seconds(121)))
            default: app.apply(Snapshot(tasks: [try task(time: 102)]))
            }
            XCTAssertNil(app.arrows.turn, "Withdrawal \(change)")
            await Task.yield()
            XCTAssertTrue(input.sent.isEmpty)
        }
    }

    func testSpeechCannotOutliveAnEditOrAWindowSwitch() async throws {
        let (app, input) = try fixture(arm: true)
        app.listening.start(app, using: input) { false }
        let first = try XCTUnwrap(input.inputs.first)
        first(.partial("move"))
        app.draft = "waiting"
        app.draft = ""
        first(.final("move right", confident: true, latencyMs: 2))
        try await waitFor { input.inputs.count == 2 }
        let second = input.inputs[1]
        second(.partial("move down"))
        app.foregroundChanged()
        second(.final("move down", confident: true, latencyMs: 1))
        XCTAssertNil(app.arrows.turn)
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        await Task.yield()
        XCTAssertTrue(input.sent.isEmpty)
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.launching)
    }

    func testOnlyFreshConfidentLocalFinalCanDispatch() async throws {
        let (app, input) = try fixture()
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        let prior = try XCTUnwrap(input.inputs.first)
        try enable(app)
        prior(.final("right", confident: true, latencyMs: 1))
        try await waitFor { input.inputs.count == 2 }
        let turn = input.inputs[1]
        turn(.partial("press down"))
        XCTAssertEqual(app.voiceTranscript, "press down")
        XCTAssertTrue(input.sent.isEmpty)
        turn(.final("press down", confident: true, latencyMs: 2))
        turn(.final("up", confident: true, latencyMs: 1))
        try await waitFor { input.sent.count == 1 }
        XCTAssertEqual(input.sent.first?.goal, "press down")
        XCTAssertFalse(app.microphoneActive)
        app.apply(
            Snapshot(tasks: [try task(time: 102, goal: "press down", history: ["press · VERIFIED"])]))
        try await waitFor { input.inputs.count == 3 }
        turn(.final("left", confident: true, latencyMs: 1))
        let next = input.inputs[2]
        next(.final("up", confident: false, latencyMs: 1))
        XCTAssertEqual(app.draft, "up")
        XCTAssertEqual(input.sent.count, 1)
        app.draft = ""
        try await waitFor { input.inputs.count == 4 }
        let delayed = input.inputs[3]
        app.endCommandEntry()
        delayed(.final("Open unrelated.invalid", confident: true, latencyMs: 1))
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertNil(app.pendingRemote)
        XCTAssertEqual(input.sent.count, 1)
    }

    #if ORBIT_ENGINE_TEST
        /// A synthetic listener, production IPC and isolated browser. The
        /// loopback witness receives a request from each actual DOM event.
        func testRealArrowFollowupsOverIPCAndSimultaneousStop() async throws {
            let root = URL(fileURLWithPath: "/private/tmp/orbit-arrows-\(UUID().uuidString)")
            let files = FileManager.default
            try files.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let app = Studio(testDirectory: root)
            let witness = Process()
            let input = ArrowInput()
            let page = #"""
                from pathlib import Path
                import runpy, sys
                serve = runpy.run_path(sys.argv[1])['serve']
                html = b"""<!doctype html><meta charset="utf-8">
                    <h1>Route board</h1><p id="move">Start</p>
                    <script>
                    document.addEventListener('keydown', (event) => {
                        if (!/^Arrow(Up|Down|Right|Left)$/.test(event.key)) return;
                        event.preventDefault();
                        document.getElementById("move").textContent += " " + event.key;
                        fetch(event.key, {method:'POST',credentials:'omit'});
                    });
                    </script>"""
                serve(Path(sys.argv[2]), "arrows", html, ("ArrowLeft","ArrowRight","ArrowUp","ArrowDown"))
                """#
            func events() throws -> String {
                try String(contentsOf: root.appending(path: "events"), encoding: .ascii)
            }
            func until(_ step: String, _ done: () throws -> Bool) async throws {
                for _ in 0..<600 {
                    if let problem = app.problem { throw UserIssue(problem) }
                    guard witness.isRunning, !app.confirmRemote, app.review == nil else {
                        throw UserIssue("Unsafe or interrupted synthetic arrow trial.")
                    }
                    if try done() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw UserIssue("The local arrow page did not reach \(step).")
            }
            func close() async {
                await app.shutdown()
                if witness.isRunning { witness.terminate() }
                for _ in 0..<100 where witness.isRunning {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertFalse(witness.isRunning)
                if !witness.isRunning { try? files.removeItem(at: root) }
            }
            do {
                let helper = app.config.projectRoot.appending(path: "engine/tests/desktop_practice.py")
                witness.executableURL = app.config.python
                witness.arguments = ["-I", "-B", "-c", page, helper.path, root.path]
                witness.environment = ["LANG": "C"]
                try witness.run()
                let ready = root.appending(path: "ready")
                try await until("fixture") { files.fileExists(atPath: ready.path) }
                let url = try String(contentsOf: ready, encoding: .ascii)
                guard let origin = Studio.webOrigin(url), origin.hasPrefix("http://127.0.0.1:"),
                    url.hasPrefix(origin + "/")
                else { throw UserIssue("Expected a local fixture.") }
                app.target = "automatic"
                app.mode = .background
                app.preferences.continuousVoice = true
                app.preferences.sites = [origin]
                await app.connect()
                guard app.canDispatch else { throw UserIssue("Local test engine did not start.") }
                app.draft = "Open \(url)"
                app.submit()
                try await until("Ready") { app.arrows.canRequest(app) }
                let id = try XCTUnwrap(app.commandAgent?.id)
                app.arrows.request(app)
                let review = try XCTUnwrap(app.arrows.review)
                XCTAssertEqual(review.page.origin, origin)
                app.arrows.enable(app, id: review.id)
                app.draft = "Press left arrow!"
                app.submit()
                try await until("first direction") {
                    try !app.arrows.busy && events() == "ArrowLeft\n"
                }
                XCTAssertEqual(app.arrows.grant?.remaining, 23)
                app.listening.start(app, using: input) { false }
                let turn = try XCTUnwrap(input.inputs.last)
                turn(.partial("Move up"))
                XCTAssertEqual(try events(), "ArrowLeft\n")
                turn(.final("Move up.", confident: true, latencyMs: 1))
                try await until("second direction") {
                    try !app.arrows.busy && events() == "ArrowLeft\nArrowUp\n"
                }
                let result = try XCTUnwrap(app.commandAgent)
                XCTAssertEqual(result.id, id)
                XCTAssertEqual(result.goal, "Move up.")
                XCTAssertEqual(result.history.suffix(2), ["press · VERIFIED", "press · VERIFIED"])
                XCTAssertEqual(result.metrics["direct_arrows"]?.double, 2)
                XCTAssertEqual(result.metrics["combined_model_calls"]?.double, 0)
                XCTAssertEqual(result.metrics["screenshots_transmitted"]?.double, 0)
                XCTAssertEqual(app.arrows.grant?.remaining, 22)
                try await until("next turn") { input.inputs.count == 2 }
                turn(.final("Down", confident: true, latencyMs: 1))
                XCTAssertFalse(app.arrows.busy)
                input.inputs.last?(.final("Right", confident: true, latencyMs: 1))
                XCTAssertTrue(app.arrows.busy)
                app.emergencyStop()
                try await until("emergency stop") { app.snapshot.stopped && !app.awaitingStop }
                XCTAssertEqual(try events(), "ArrowLeft\nArrowUp\n")
                XCTAssertNil(app.arrows.turn)
                XCTAssertFalse(app.microphoneActive)
            } catch {
                await close()
                throw error
            }
            await close()
        }
    #endif
}
