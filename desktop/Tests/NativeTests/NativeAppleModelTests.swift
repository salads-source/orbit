#if ORBIT_ENGINE_TEST && ORBIT_APPLE_MODEL_TEST
    import Foundation
    import InteractionSupport
    import OrbitIPC
    import XCTest

    @testable import OrbitAccessibility
    @testable import OrbitCore

    /// Real Foundation Models requests, real engine and real AppKit widgets.
    /// The harness can reject an unexpected proposal, never construct a step.
    @MainActor final class NativeAppleModelTests: XCTestCase {
        private let fixture = FixtureChannel()
        private let term =
            (["Cedar", "Willow", "Maple", "Aspen"].randomElement() ?? "Cedar")
            + String(Int.random(in: 1000...9999))
        private var goal: String { "Type \(term) in Search, then click Run search." }
        private var client: EngineClient?
        private var taskID: String?
        private var gate: NativeGate?
        private var plans: [String] = []
        private var writes: [Action.Verb] = []
        private var failure: Error?

        func testOnDeviceSearchInInactiveAppKitWindow() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let root = URL(fileURLWithPath: "/private/tmp/orbit-native-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let config = EngineConfiguration.local(testDirectory: root)
            try await fixture.start(root: config.projectRoot, temporary: root)
            let engine = EngineClient { [weak self] event in
                if case .native(let request) = event {
                    Task { await self?.handle(request) }
                }
            }
            client = engine
            gate = NativeGate(
                mode: .background, readOnly: false, allowVisual: false, ttl: 60,
                connected: { engine.available })
            let start = ContinuousClock.now
            do {
                let initial = try await fixture.view()
                XCTAssertEqual(initial["fixture-search"], "Search")
                XCTAssertEqual(initial["fixture-result"], "Ready")
                _ = try await engine.start(config)
                try await search(engine)
                // Query the actual field and result again through the app's own
                // pipe after the engine has declared the task complete.
                let final = try await fixture.view()
                XCTAssertEqual(final["fixture-search"], term)
                XCTAssertEqual(final["fixture-result"], "Results for \(term)")
                XCTAssertNotEqual(final.fingerprint, initial.fingerprint)
                print(
                    "AppKit result \(final["fixture-result"] ?? "missing"), \(start.duration(to: .now))")
            } catch {
                failure = error
            }
            gate?.cancel(revoke: true)
            await engine.shutdown()
            let stopped = await fixture.stop()
            XCTAssertTrue(stopped)
            client = nil
            if let failure { throw failure }
        }

        private func search(_ engine: EngineClient) async throws {
            var policy = Policy()
            policy.allowedTargets = [FixtureChannel.target]
            var request = Start(
                goal: goal, mode: .background, target: FixtureChannel.target,
                provider: Provider(kind: .apple, stream: true), policy: policy, ttlSeconds: 60)
            request.maxRetries = 0
            request.maxSteps = 8
            let id = try await engine.create(request)
            taskID = id
            var approved = Set<String>()
            let deadline = ContinuousClock.now.advanced(by: .seconds(45))
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(60))
                if let failure { throw failure }
                let snapshot = try await engine.snapshot()
                let task = try XCTUnwrap(snapshot.tasks.first { $0.id == id })
                guard task.provider == "apple", task.mode == .background,
                    task.target == FixtureChannel.target
                else { throw UserIssue("Unexpected task.") }
                if let review = task.confirmation {
                    guard approved.insert(review.nonce).inserted else { continue }
                    let typing =
                        writes.isEmpty && review.verb == .type
                        && review.description.contains(term)
                        && review.description.contains("fixture-search")
                    let clicking =
                        writes == [.type] && review.verb == .click
                        && review.description.contains("fixture-submit")
                    guard typing || clicking else {
                        throw UserIssue("Unexpected proposal withheld. \(review.description)")
                    }
                    gate?.permitOneAction(review)
                    try await engine.approve(id: id, nonce: review.nonce, allow: true)
                } else if task.state == .completed {
                    let calls = task.metrics["llm_calls"]?.double ?? 0
                    let tokens = task.metrics["output_tokens"]?.double ?? 0
                    let modelMS = task.metrics["model_ms"]?.double ?? 0
                    print(
                        "Apple plans \(plans), \(calls) calls, \(tokens) output tokens, \(modelMS) model ms, \(task.history)"
                    )
                    XCTAssertEqual(calls, Double(plans.count))
                    XCTAssertGreaterThanOrEqual(calls, 3)
                    XCTAssertGreaterThan(tokens, 0)
                    XCTAssertGreaterThan(modelMS, 0)
                    XCTAssertEqual(plans.last, "finish")
                    XCTAssertEqual(approved.count, 2)
                    XCTAssertEqual(writes, [.type, .click])
                    XCTAssertTrue(task.history.contains("type · VERIFIED"))
                    XCTAssertTrue(task.history.contains("click · VERIFIED"))
                    return
                } else if task.state.isTerminal || task.state == .paused || task.state == .waitingForUser
                {
                    throw UserIssue("Stopped after \(plans). \(task.summary)")
                }
            }
            throw UserIssue("Timed out after \(plans).")
        }

        private func handle(_ request: NativeRequest) async {
            guard let client, let gate else { return }
            do {
                for _ in 0..<20 where taskID == nil { try await Task.sleep(for: .milliseconds(5)) }
                guard request.taskId == taskID, request.target == FixtureChannel.target,
                    request.shareImage != true, request.image == nil
                else { throw UserIssue("Unexpected native request.") }
                switch request.operation {
                case .infer:
                    guard let input = request.localInput, input.role == .planner,
                        input.source == "application", input.instruction == goal, gate.active,
                        !input.controls.contains(where: { $0.text.contains("dummy-fixture-only") })
                    else { throw UserIssue("Unexpected on-device request.") }
                    let reply = try await OnDeviceModel.generate(input)
                    let step = try XCTUnwrap(reply.step)
                    print("Apple \(term) \(step.verb) on control \(step.element)")
                    // Confirm the model saw the app's live state after each
                    // approved write. Never inject an expected result into its prompt.
                    let row = input.controls.first { $0.number == step.element }
                    switch step.verb {
                    case "type":
                        XCTAssertEqual(row?.text, "Search")
                        XCTAssertEqual(step.entry, term)
                    case "click":
                        XCTAssertEqual(row?.text, "Run search")
                        XCTAssertTrue(input.controls.contains { $0.text == term })
                    case "finish":
                        XCTAssertTrue(input.controls.contains { $0.text == "Results for \(term)" })
                    default: break
                    }
                    plans.append(step.verb)
                    try await client.nativeResult(request, reply)
                case .observe:
                    guard request.mode == .background else { throw UserIssue("Wrong mode.") }
                    _ = try gate.begin()
                    try await client.nativeResult(request, fixture.view())
                case .execute:
                    guard request.mode == .background, request.generation == 1,
                        let action = request.action, let fingerprint = request.fingerprint,
                        action.target?.type == .element, plans.last == action.action.rawValue
                    else { throw UserIssue("Missing exact reviewed operation.") }
                    let epoch = try gate.begin(action.action, nonce: request.approvalNonce)
                    let typing =
                        writes.isEmpty && action.action == .type
                        && action.target?.id == "fixture-search" && action.value == term
                    let clicking =
                        writes == [.type] && action.action == .click
                        && action.target?.id == "fixture-submit" && action.value == nil
                    guard typing || clicking else { throw UserIssue("Out of scope action.") }
                    try gate.check(epoch)
                    let after = try await fixture.view(after: action, fingerprint: fingerprint)
                    let changed =
                        after.fingerprint != fingerprint && after["fixture-search"] == term
                        && after["fixture-result"] == (typing ? "Ready" : "Results for \(term)")
                    writes.append(action.action)
                    try await client.nativeResult(
                        request, Receipt(changed ? .verified : .failed, "AppKit fixture state"))
                case .close:
                    gate.cancel(revoke: true)
                    try await client.nativeResult(request, Empty())
                case .ocr: throw UserIssue("The native test cannot receive image data.")
                }
            } catch {
                failure = error
                try? await client.nativeFailure(request, "Invalid fixture operation.")
            }
        }
    }
#endif
