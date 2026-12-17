#if DEBUG && ORBIT_ENGINE_TEST
    import Foundation
    import OrbitAccessibility
    import OrbitAudio
    import OrbitCore
    import OrbitIPC
    import XCTest

    @testable import OrbitUI

    @MainActor private final class WindowSpeech: SpeechRecognizer {
        typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
        var receive: Callback?
        func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
            XCTAssertEqual(mode, .continuous)
            XCTAssertFalse(configuration.appleNetwork)
            self.receive = receive
        }
        func finish() { XCTFail("No system audio") }
        func cancel() { receive = nil }
    }

    /// The process connection is real. This test supplies the Ready event and
    /// stops at the consent sheet. It never sends a request to a provider.
    @MainActor final class LiveNativeReadyEngineTests: XCTestCase {
        private let bundle = "org.orbit.synthetic.inventory"
        private var target: String { "native:" + bundle }
        private var assignment: NativeTarget {
            NativeTarget(bundle: bundle, application: URL(filePath: "/synthetic/inventory.app"))
        }
        private let key = "synthetic-held"
        private let question = "What is its status?"
        private func task(at: Double = 1001, ended: Bool = false) throws -> Agent {
            let data: [String: Any] = [
                "id": key, "target": target, "mode": "background",
                "goal": "Read the stock count", "provider": "openai",
                "state": ended ? Agent.State.completed.rawValue : Agent.State.waitingForUser.rawValue,
                "summary": "Synthetic", "created_at": 1000, "updated_at": at,
                "priority": 5, "history": [], "metrics": [:], "awaiting_instruction": !ended,
            ]
            return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: data))
        }

        private func setup(
            own: Bool = true, _ test: @MainActor (Studio) async throws -> Void
        ) async throws {
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let app = Studio(testDirectory: root)
            app.preferences.onboarded = true
            app.preferences.localOnly = false
            app.preferences.provider = .openai
            app.preferences.startMode = .background
            app.preferences.shareImage = false
            app.environment.foreground = {
                XCTFail("A dependent question must not fall through to the foreground app")
                throw UserIssue("Foreground lookup")
            }
            app.environment.focusedWindow = { _, _ in
                XCTFail("A pinned follow-up must not look up a new window")
                throw UserIssue("Window lookup")
            }
            await app.connect()
            do {
                guard app.connection == .online else { throw UserIssue("Missing test engine") }
                app.newAgent()
                app.live.start(app, listen: false, window: false, lookup: false)
                XCTAssertTrue(app.live.active)
                let held = try task()
                let policy = app.policy(target: target, scope: target)
                var request = Start(goal: held.goal, mode: .background, target: target, policy: policy)
                request.keepReady = true
                app.native.install(
                    key, assignment: assignment, request: request,
                    preferences: app.preferences, client: app.client)
                app.apply(Snapshot(tasks: [held]))
                if own { app.live.track(key, session: app.live.id) }
                app.registerWorkspace(key, scope: target, request: request)
                app.remoteEndpoints[key] = ["https://planner.invalid"]
                app.automaticTasks[key] = ContinuationAuthority(CommandScope(app))
                XCTAssertEqual(app.readyWorkspace, key)
                try await test(app)
            } catch {
                app.live.stop(app, cancelWork: false)
                await app.shutdown()
                throw error
            }
            app.live.stop(app, cancelWork: false)
            await app.shutdown()
        }

        private func waitForRoute(_ app: Studio) async throws {
            for _ in 0..<200 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(app.launching)
        }

        func testOnlySemanticLiveWindowRequestsMayWait() {
            let session = UUID()
            let route = ResolvedCommand(
                target: target, title: "Inventory", mode: .background,
                goal: question, native: assignment)
            var request = Start(goal: question, mode: .background, target: target)
            request.policy.allowedTargets = [target]
            XCTAssertTrue(route.canHoldWindow(request, liveID: session))
            XCTAssertFalse(route.canHoldWindow(request, liveID: nil))
            for change: (inout Start) -> Void in [
                { $0.target = "native:other" }, { $0.goal = "Open application" },
                { $0.policy.shareImage = true },
                { $0.policy.allowedOrigins = ["https://other.invalid"] },
                { $0.policy.allowedTargets.append("native:other") }, { $0.mode = .companion },
                { $0.livePreview = true }, { $0.followCues = true }, { $0.allowVisualInput = true },
                { $0.verifyText = "Ready" }, { $0.openOnly = true }, { $0.plannerScroll = true },
            ] {
                var invalid = request
                change(&invalid)
                XCTAssertFalse(route.canHoldWindow(invalid, liveID: session))
            }
            let open = ResolvedCommand(
                target: target, title: "Inventory", mode: .background,
                goal: "Open application", native: assignment)
            request.goal = open.goal
            XCTAssertFalse(open.canHoldWindow(request, liveID: session))
        }

        func testImplicitAndInspectorQuestionsKeepTheOriginalWindowUntilConsent() async throws {
            try await setup { app in
                XCTAssertNil(app.pinnedAutomaticWebsite)
                XCTAssertEqual(app.pinnedAutomaticWorkspace?.id, key)
                for manual in [false, true] {
                    if manual { app.beginFollowup(try task()) }
                    app.draft = question
                    app.submit()
                    try await waitForRoute(app)
                    let review = try XCTUnwrap(app.pendingRemote, app.problem ?? "")
                    XCTAssertEqual(review.followup, key)
                    XCTAssertEqual(review.route?.readyAt, 1001)
                    XCTAssertEqual(review.route?.readyOrigin, target)
                    XCTAssertEqual(review.route?.target, target)
                    XCTAssertNil(review.route?.binding)
                    XCTAssertEqual(review.endpoints, ["https://planner.invalid"])
                    XCTAssertTrue(app.readyTurnStillCurrent(review.route))
                    if manual {
                        app.apply(Snapshot(tasks: [try task(at: 1002)]))
                        XCTAssertNil(app.pendingRemote)
                        XCTAssertFalse(app.readyTurnStillCurrent(review.route))
                    } else {
                        app.declineRemote()
                    }
                }
            }
        }

        func testTypedAndSpokenSearchTextCannotChangeTheReadyWindow() async throws {
            try await setup { app in
                app.foregroundChanged()
                let typed = "Type “this window” into Search"
                app.draft = typed
                app.submit()
                try await waitForRoute(app)
                let route = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? "")
                XCTAssertEqual(route.target, target)
                XCTAssertEqual(route.continuation, key)
                XCTAssertEqual(route.readyAt, 1001)
                XCTAssertEqual(route.goal, typed)
                app.declineRemote()
                app.draft = ""

                let speech = WindowSpeech()
                app.live.unmute(app, using: speech)
                let receive = try XCTUnwrap(speech.receive)
                receive(.partial("Type my screen"))
                XCTAssertNil(app.pendingRemote)
                let spoken = "Type my screen into Search"
                receive(.final(spoken, confident: true, latencyMs: 10))
                try await waitForRoute(app)
                let next = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? "")
                XCTAssertEqual(next.target, target)
                XCTAssertEqual(next.continuation, key)
                XCTAssertEqual(next.readyAt, 1001)
                XCTAssertEqual(next.goal, spoken)
            }
        }

        func testOtherSessionCannotReuseWindow() async throws {
            try await setup(own: false) { app in
                XCTAssertNil(app.pinnedAutomaticWorkspace)
                app.draft = question
                app.submit()
                try await waitForRoute(app)
                XCTAssertNil(app.pendingRemote)
                XCTAssertNotNil(app.problem)
            }
        }

        func testRevocationAndExpiryNeverRetarget() async throws {
            try await setup { app in
                app.activeScopes[key] = "native:elsewhere"
                XCTAssertNil(app.pinnedAutomaticWorkspace)
                app.activeScopes[key] = target
                app.runPolicy[key]?.allowedTargets.append("native:elsewhere")
                XCTAssertNil(app.pinnedAutomaticWorkspace)
                app.runPolicy[key] = app.policy(target: target, scope: target)
                XCTAssertNotNil(app.pinnedAutomaticWorkspace)
                app.native.halt(key, revoke: true)
                XCTAssertNil(app.pinnedAutomaticWorkspace)
                for expired in [false, true] {
                    if expired { app.apply(Snapshot(tasks: [try task(at: 1002, ended: true)])) }
                    app.draft = question
                    app.submit()
                    try await waitForRoute(app)
                    XCTAssertEqual(app.draft, question)
                    XCTAssertNil(app.pendingRemote)
                    XCTAssertNotNil(app.problem)
                    app.problem = nil
                }
            }
        }

        func testAddressedQuestionDuringFocusChangeIsStillBound() async throws {
            try await setup { app in
                let speech = WindowSpeech()
                app.live.unmute(app, using: speech)
                let receive = try XCTUnwrap(speech.receive)
                receive(.partial("Orbit, what is its"))
                app.foregroundRevision = UUID()
                receive(.final("Orbit, what is its status?", confident: true, latencyMs: 10))
                try await waitForRoute(app)
                let review = try XCTUnwrap(app.pendingRemote, app.problem ?? "")
                XCTAssertEqual(review.route?.target, target)
                XCTAssertEqual(review.route?.readyAt, 1001)
                app.live.stop(app, cancelWork: false)
                XCTAssertNil(app.pendingRemote)
                XCTAssertNil(app.pinnedAutomaticWorkspace)
                receive(.final("Orbit, what is its status?", confident: true, latencyMs: 10))
                XCTAssertNil(app.pendingRemote)
            }
        }
    }
#endif
