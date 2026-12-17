#if ORBIT_ENGINE_TEST && ORBIT_NATIVE_FIXTURE_TEST
    import AppKit
    import ApplicationServices
    import Darwin
    import InteractionSupport
    import OrbitCore
    import OrbitIPC
    import XCTest

    @testable import OrbitAccessibility

    /// The test process must already be trusted. The app's private pipe is
    /// an independent witness and later simulates an edit outside Orbit.
    /// Both reviewed inputs go through cross-process Accessibility only.
    @MainActor final class ExternalWindowContinuityTests: XCTestCase {
        private let fixture = FixtureChannel()
        private let bundle = "org.orbit.fixture"
        private let term = "Citron"
        private var native: NativeSession?
        private var id = ""
        private var lastView: RawView?
        private var nonces = Set<String>()
        private var permit: Permit?
        private var dispatched = [Action.Verb]()
        private var failure: Error?
        private var closed = false

        private struct Permit {
            let nonce, fingerprint, observation, control: String
            let verb: Action.Verb
            let entry: String?
        }

        private lazy var engine = EngineClient { [weak self] event in
            guard let self else { return }
            switch event {
            case .native(let request):
                Task { await self.answer(request) }
            case .cancelNative(let task, _):
                guard task == self.id else { XCTFail("Unexpected native cancellation."); return }
                self.native?.gate.cancel()
                self.permit = nil
            default: break
            }
        }

        func testTwoReadyTurnsThenExternalEditInvalidatesFollowup() async throws {
            guard AXIsProcessTrusted() else {
                throw XCTSkip("Accessibility is unavailable. No prompt, engine or fixture was started.")
            }
            let root = URL(filePath: "/private/tmp/orbit-external-\(UUID().uuidString)")
            let config = EngineConfiguration.local(testDirectory: root)
            let app = config.projectRoot.appending(path: "build/OrbitFixture.app")
            guard Bundle(url: app)?.bundleIdentifier == bundle,
                NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
            else { throw UserIssue("The dedicated external fixture must be built and idle.") }
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            try await fixture.start(root: config.projectRoot, temporary: root)
            do {
                let target = try await pinChild(app)
                let initial = try await fixture.view()
                guard initial["fixture-search"] == "Search", initial["fixture-result"] == "Ready"
                else { throw UserIssue("Unexpected initial fixture state.") }
                _ = try await engine.start(config)
                let gate = NativeGate(
                    mode: .background, readOnly: false, allowVisual: false, ttl: 60,
                    connected: { [engine] in engine.available })
                native = NativeSession(target, gate: gate) { _, _ in XCTFail("Unexpected overlay.") }
                try await exercise()
            } catch {
                failure = error
            }
            native?.gate.cancel(revoke: true)
            await engine.shutdown()
            let stopped = await fixture.stop()
            XCTAssertTrue(stopped, "The private child must stop normally and never take focus.")
            if let failure { throw failure }
        }

        private func pinChild(_ app: URL) async throws -> NativeTarget {
            var target = NativeTarget(bundle: bundle, application: app)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                guard let running = try target.process() else { continue }
                // FixtureChannel launches one direct child from the verified
                // bundle. Check parentage before enumerating its windows.
                let pid = running.processIdentifier
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                guard AXIsProcessTrusted(), !running.isActive, pid > 0,
                    proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                    info.pbi_ppid == UInt32(getpid())
                else { throw UserIssue("Cannot verify the background fixture process.") }
                let choices = try await target.choices()
                if choices.isEmpty { continue }
                guard choices.count == 1, let window = choices.first, window.owner == pid,
                    window.title == "Orbit Fixture"
                else { throw UserIssue("The fixture window could not be pinned uniquely.") }
                target.window = window
                return target
            }
            throw UserIssue("The external fixture did not expose its window.")
        }

        private func exercise() async throws {
            var policy = Policy()
            policy.allowedTargets = [FixtureChannel.target]
            var run = Start(
                goal: "Type \(term) into Search", mode: .background, target: FixtureChannel.target,
                provider: Provider(kind: .mock), policy: policy, ttlSeconds: 60)
            run.keepReady = true
            run.maxRetries = 0
            run.maxSteps = 10
            id = try await engine.create(run)
            try await approve(.type, label: "Search", role: kAXTextFieldRole, value: term)
            let typed = try await wait { $0.awaitingInstruction == true }
            let first = try await fixture.view()
            guard typed.state == .waitingForUser, typed.canFollowUp,
                first["fixture-search"] == term, first["fixture-result"] == "Ready",
                dispatched == [.type]
            else { throw UserIssue("The first reviewed AX turn did not set the field.") }

            try await Task.sleep(for: .milliseconds(500))
            try await engine.followup(id: id, goal: "Click Run search", readyAt: typed.updatedAt)
            try await approve(.click, label: "Run search", role: kAXButtonRole, value: nil)
            let clicked = try await wait {
                $0.awaitingInstruction == true && $0.updatedAt > typed.updatedAt
            }
            let second = try await fixture.view()
            guard clicked.state == .waitingForUser, clicked.canFollowUp,
                clicked.createdAt == typed.createdAt, second["fixture-search"] == term,
                second["fixture-result"] == "Results for \(term)", dispatched == [.type, .click],
                first.fingerprint != second.fingerprint,
                let decisions = clicked.decisions, decisions.map(\.verb) == dispatched,
                decisions.allSatisfy({ $0.reviewed && $0.outcome == .verified })
            else { throw UserIssue("The second AX turn lacks matching fixture evidence.") }

            // Only after the two verified AX turns, change the app externally
            // using its own synthetic edit API. No system keyboard events.
            let change = try Wire.decode(
                Action.self,
                JSONSerialization.data(withJSONObject: [
                    "action": "type", "target": ["type": "element", "id": "fixture-search"],
                    "observation_id": UUID().uuidString, "expected_result": "Changed app state",
                    "value": "Juniper",
                ]))
            let edited = try await fixture.view(after: change, fingerprint: second.fingerprint)
            guard edited["fixture-search"] == "Juniper", edited.fingerprint != second.fingerprint
            else { throw UserIssue("The fixture did not record the intervening edit.") }
            try await engine.followup(id: id, goal: "Click Run search", readyAt: clicked.updatedAt)
            let paused = try await wait { $0.state == .paused || $0.confirmation != nil }
            XCTAssertEqual(paused.state, .paused)
            XCTAssertEqual(paused.requiresRestart, true)
            XCTAssertFalse(paused.canFollowUp)
            XCTAssertNil(paused.confirmation)
            XCTAssertEqual(dispatched, [.type, .click])
            let after = try await fixture.view()
            XCTAssertEqual(after.fingerprint, edited.fingerprint)
            XCTAssertEqual(after["fixture-result"], "Results for \(term)")
            try await engine.control(.cancel, id: id)
            for _ in 0..<100 where !closed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(closed)
        }

        private func wait(_ matches: (Agent) -> Bool) async throws -> Agent {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while ContinuousClock.now < deadline {
                if let failure { throw failure }
                let tasks = try await engine.snapshot().tasks
                guard tasks.count == 1, let task = tasks.first, task.id == id,
                    task.target == FixtureChannel.target, task.provider == "mock",
                    task.mode == .background, task.preview?["image"]?.string == nil,
                    task.preview?.formatted.contains("dummy-fixture-only") != true
                else { throw UserIssue("Unexpected task scope or exposure.") }
                if matches(task) { return task }
                guard task.state != .paused, !task.state.isTerminal, task.confirmation == nil
                else { throw UserIssue("Unexpected state in the external AX test.") }
                try await Task.sleep(for: .milliseconds(40))
            }
            throw UserIssue("Timed out waiting for the external AX turn.")
        }

        private func approve(
            _ verb: Action.Verb, label: String, role: String, value: String?
        ) async throws {
            let task = try await wait { $0.confirmation != nil }
            let prefix = value.map { "Type “\($0)”" } ?? "Click"
            guard let view = lastView, permit == nil, let review = task.confirmation,
                let observation = task.preview?["observation_id"]?.string,
                review.verb == verb, review.routineNavigation == nil,
                nonces.insert(review.nonce).inserted
            else { throw UserIssue("Missing one-use approval.") }
            let controls = view.elements.filter { $0.role == role && $0.text == label && !$0.sensitive }
            guard controls.count == 1, let element = controls.first,
                review.description
                    == "\(prefix) → \(FixtureChannel.target) · \(role) “\(label)” (\(element.id))"
            else { throw UserIssue("The proposed action did not match the visible fixture control.") }
            permit = Permit(
                nonce: review.nonce, fingerprint: view.fingerprint, observation: observation,
                control: element.id, verb: verb, entry: value)
            native?.gate.permitOneAction(review)
            try await engine.approve(id: id, nonce: review.nonce, allow: true)
        }

        private func answer(_ request: NativeRequest) async {
            do {
                for _ in 0..<20 where id.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                guard let native, !closed, request.taskId == id, request.target == FixtureChannel.target,
                    request.mode == .background, request.shareImage != true, request.image == nil
                else { throw UserIssue("Unscoped external fixture request.") }
                if request.operation == .close {
                    native.gate.cancel(revoke: true)
                    try await engine.nativeResult(request, Empty())
                    closed = true
                    return
                }
                guard AXIsProcessTrusted(), let running = try native.target.process(),
                    running.processIdentifier == native.target.window?.owner, !running.isActive
                else { throw UserIssue("Lost the pinned background fixture.") }
                switch request.operation {
                case .observe:
                    let view = try await native.observe(shareImage: false)
                    guard view.source == "accessibility", view.target == request.target,
                        view.image == nil,
                        !view.elements.contains(where: {
                            $0.text.contains("dummy-fixture-only")
                        })
                    else { throw UserIssue("Unexpected native observation.") }
                    lastView = view
                    try await engine.nativeResult(request, view)
                case .execute:
                    guard let permit, let action = request.action, action.action == permit.verb,
                        action.value == permit.entry, action.observationId == permit.observation,
                        action.target?.type == .element, action.target?.id == permit.control,
                        action.target?.x == nil, action.target?.y == nil,
                        request.approvalNonce == permit.nonce, request.fingerprint == permit.fingerprint,
                        let generation = request.generation, generation == lastView?.generation
                    else { throw UserIssue("Unexpected or stale AX operation.") }
                    self.permit = nil
                    dispatched.append(action.action)
                    let result = try await native.perform(
                        action, generation: generation, fingerprint: permit.fingerprint,
                        approvalNonce: permit.nonce, explicitMasks: false)
                    guard result.verified == .verified else { throw UserIssue(result.detail) }
                    try await engine.nativeResult(request, result)
                default: throw UserIssue("Only the scoped AX fixture is available.")
                }
            } catch {
                failure = error
                try? await engine.nativeFailure(request, "The external AX test declined a request.")
            }
        }
    }
#endif
