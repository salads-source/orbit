#if ORBIT_ENGINE_TEST
    import AppKit
    import OrbitIPC
    import XCTest

    @testable import OrbitAccessibility
    @testable import OrbitCore

    /// A real engine and two offscreen AppKit windows. Only the first window
    /// is granted. No external AX client, microphone or model is used.
    @MainActor private final class NativeConversation {
        struct Permit {
            let review: Confirmation
            let observation, fingerprint, id: String
            let value: String?
        }

        let room = ReadingRoom()
        let other = ReadingRoom()
        var generation = 1
        private(set) var taskID = ""
        private(set) var writes = [Action.Verb]()
        private(set) var observations = 0
        private(set) var inferences = 0
        private(set) var closed = false
        private var permit: Permit?
        private var gate: NativeGate?
        private var failure: Error?
        private var stubInference = false
        private var nonces = Set<String>()

        lazy var engine = EngineClient { [weak self] event in
            guard let self else { return }
            switch event {
            case .native(let request):
                Task { await self.handle(request) }
            case .cancelNative(let id, let willResume):
                guard id == self.taskID else { XCTFail("Unexpected native task"); return }
                XCTAssertFalse(willResume, "Continuing a parked task must preserve the original gate.")
                self.gate?.cancel()
                self.permit = nil
            default: break
            }
        }

        func start(_ goal: String, ttl: Int = 30, stubInference: Bool = false) async throws {
            let hidden = try room.inspect().named("Blue bookmark")
            var policy = Policy(hiddenIds: [hidden.id])
            policy.allowedTargets = [ReadingRoom.target]
            var run = Start(
                goal: goal, mode: .background, target: ReadingRoom.target,
                provider: Provider(kind: stubInference ? .apple : .mock, stream: stubInference),
                policy: policy,
                ttlSeconds: ttl)
            run.keepReady = true
            run.maxRetries = 0
            run.maxSteps = 12
            self.stubInference = stubInference
            gate = NativeGate(
                mode: .background, readOnly: false, allowVisual: false, ttl: ttl,
                connected: { [engine] in engine.available })
            taskID = try await engine.create(run)
        }

        func follow(_ goal: String, ready: Agent) async throws {
            try await engine.followup(id: taskID, goal: goal, readyAt: ready.updatedAt)
        }

        func wait(_ condition: (Agent) -> Bool) async throws -> Agent {
            let until = ContinuousClock.now.advanced(by: .seconds(6))
            while ContinuousClock.now < until {
                if let failure { throw failure }
                let snapshot = try await engine.snapshot()
                let task = try XCTUnwrap(snapshot.tasks.first)
                guard snapshot.tasks.count == 1, task.id == taskID, task.target == ReadingRoom.target,
                    task.mode == .background, task.provider == (stubInference ? "apple" : "mock"),
                    task.preview?["image"]?.string == nil,
                    task.preview?.formatted.contains("bookmark") != true,
                    !task.summary.contains("bookmark"), !task.history.joined().contains("bookmark")
                else { throw UserIssue("The task, selected window or privacy scope changed.") }
                if condition(task) { return task }
                if task.state.isTerminal || task.state == .paused {
                    throw UserIssue("Unexpected native state \(task.state.rawValue): \(task.summary)")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UserIssue("The native task did not reach the expected state.")
        }

        func ready(after prior: Agent? = nil) async throws -> Agent {
            let task = try await wait {
                $0.awaitingInstruction == true && $0.updatedAt != prior?.updatedAt
            }
            XCTAssertEqual(task.state, .waitingForUser)
            XCTAssertNil(task.confirmation)
            XCTAssertTrue(task.canFollowUp)
            if let prior { XCTAssertEqual(task.createdAt, prior.createdAt) }
            return task
        }

        func checkClosed() async throws {
            for _ in 0..<100 where !closed { try await Task.sleep(for: .milliseconds(10)) }
            if let failure { throw failure }
            XCTAssertTrue(closed, "The engine must release the native session when the task ends.")
            XCTAssertNil(permit)
        }

        func approve(_ label: String, value: String? = nil) async throws -> String {
            let waiting = try await wait { $0.confirmation != nil }
            let review = try XCTUnwrap(waiting.confirmation)
            let current = try room.inspect()
            let item = try current.named(label)
            let prefix = value.map { "Type “\($0)”" } ?? "Click"
            let exact = "\(prefix) → \(ReadingRoom.target) · \(item.role) “\(label)” (\(item.id))"
            guard waiting.awaitingInstruction != true, review.description == exact,
                review.verb == (value == nil ? .click : .type), review.routineNavigation == nil,
                let observation = waiting.preview?["observation_id"]?.string, permit == nil,
                nonces.insert(review.nonce).inserted
            else { throw UserIssue("Unexpected approval for the synthetic target.") }
            permit = Permit(
                review: review, observation: observation, fingerprint: current.view.fingerprint,
                id: item.id, value: value)
            gate?.permitOneAction(review)
            try await engine.approve(id: taskID, nonce: review.nonce, allow: true)
            return review.nonce
        }

        private func handle(_ request: NativeRequest) async {
            do {
                for _ in 0..<20 where taskID.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                guard request.taskId == taskID, request.target == ReadingRoom.target,
                    request.shareImage != true, request.image == nil, !closed, let gate,
                    request.operation == .infer || request.mode == .background
                else { throw UserIssue("The fixture cannot access this target.") }
                switch request.operation {
                case .observe:
                    _ = try gate.begin()
                    observations += 1
                    let view = try room.inspect().view
                    try await engine.nativeResult(
                        request,
                        RawView(
                            target: view.target, generation: generation, fingerprint: view.fingerprint,
                            width: view.width, height: view.height, scale: view.scale, origin: "",
                            elements: view.elements, source: "accessibility"))
                case .execute:
                    let result = try execute(request, gate: gate)
                    try await engine.nativeResult(request, result)
                case .close:
                    closed = true
                    gate.cancel(revoke: true)
                    try await engine.nativeResult(request, Empty())
                case .infer:
                    // A test double at the reverse-RPC boundary lets us count
                    // planner requests even on a Mac without Apple Intelligence.
                    inferences += 1
                    guard stubInference, let input = request.localInput, input.role == .planner,
                        input.instruction == "Type Botany into Collection",
                        !input.controls.contains(where: { $0.text.contains("bookmark") })
                    else { throw UserIssue("A new turn reached inference without validation.") }
                    let typed = input.history.contains { $0.hasPrefix("type · VERIFIED") }
                    let field = try XCTUnwrap(
                        input.controls.first { $0.text == (typed ? "Botany" : "Collection") })
                    let reply = LocalReply(
                        step: .init(
                            verb: typed ? "finish" : "type", element: typed ? 0 : field.number,
                            entry: typed ? "" : "Botany", message: "The field shows Botany."),
                        decision: nil, inputTokens: 1, outputTokens: 1, firstTokenMs: 0)
                    try await engine.nativeResult(request, reply)
                case .ocr: throw UserIssue("No images are permitted.")
                }
            } catch {
                failure = error
                try? await engine.nativeFailure(request, "The fixture declined the request.")
            }
        }

        private func execute(_ request: NativeRequest, gate: NativeGate) throws -> Receipt {
            guard let permit, let action = request.action, action.target?.type == .element,
                action.target?.id == permit.id, action.target?.x == nil, action.target?.y == nil,
                action.observationId == permit.observation, action.action == permit.review.verb,
                action.value == permit.value, request.generation == generation,
                request.fingerprint == permit.fingerprint, request.approvalNonce == permit.review.nonce
            else { throw UserIssue("Missing or stale approval.") }
            self.permit = nil
            let epoch = try gate.begin(action.action, nonce: request.approvalNonce)
            let current = try room.inspect()
            guard current.view.fingerprint == permit.fingerprint, let cell = current.controls[permit.id],
                cell.isAccessibilityEnabled()
            else { throw UserIssue("The control moved before dispatch.") }
            try gate.check(epoch)
            let changed: Bool
            writes.append(action.action)
            switch action.action {
            case .type where cell.accessibilityRole() == .textField:
                guard cell.isAccessibilitySelectorAllowed(#selector(NSCell.setAccessibilityValue(_:)))
                else { throw UserIssue("The fixture field is read-only.") }
                let value = try XCTUnwrap(permit.value)
                cell.setAccessibilityValue(value)
                changed = room.field.stringValue == value
            case .click where cell.accessibilityRole() == .button:
                guard cell.isAccessibilitySelectorAllowed(#selector(NSCell.accessibilityPerformPress))
                else { throw UserIssue("The fixture button is disabled.") }
                let before = room.result.stringValue
                _ = cell.accessibilityPerformPress()
                changed = room.result.stringValue != before
            default: throw UserIssue("Only a reviewed type or click is supported.")
            }
            let fresh = try room.inspect()
            let verified = changed && fresh.view.fingerprint != permit.fingerprint
            return Receipt(verified ? .verified : .inconclusive, "Local AppKit readback")
        }
    }

    @MainActor final class LiveNativeContinuityTests: XCTestCase {
        private func fixture(_ body: @MainActor (NativeConversation) async throws -> Void) async throws {
            let root = URL(filePath: "/private/tmp/orbit-turns-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let controls = NativeConversation()
            defer {
                controls.room.window.close()
                controls.other.window.close()
                try? FileManager.default.removeItem(at: root)
            }
            let untouched = try controls.other.inspect().view.fingerprint
            do {
                _ = try await controls.engine.start(.local(testDirectory: root))
                try await body(controls)
                try await controls.checkClosed()
                XCTAssertEqual(try controls.other.inspect().view.fingerprint, untouched)
                XCTAssertEqual(controls.other.lookups + controls.other.resets, 0)
                XCTAssertFalse(controls.room.window.isVisible || controls.other.window.isVisible)
            } catch {
                await controls.engine.shutdown()
                XCTFail("Native conversation failed. \(error.localizedDescription)")
                return
            }
            await controls.engine.shutdown()
        }

        private func rejected(_ operation: () async throws -> Void) async throws {
            do {
                try await operation()
                XCTFail("An invalid turn or approval was accepted.")
            } catch IPCError.rejected { return }
        }

        func testOneTaskUsesFreshApprovalsAndClosesWithoutPolling() async throws {
            try await fixture { session in
                try await session.start("Type Botany into Collection")
                let first = try await session.approve("Collection", value: "Botany")
                let typed = try await session.ready()
                XCTAssertEqual(session.room.field.stringValue, "Botany")
                XCTAssertEqual(session.room.lookups, 0)
                let requests = session.observations
                try await Task.sleep(for: .milliseconds(850))
                XCTAssertEqual(session.observations, requests)
                try await rejected {
                    try await session.engine.followup(id: typed.id, goal: "Click Reset")
                }
                try await rejected { try await session.follow("Open selected app", ready: typed) }
                try await session.follow("Click Find shelf", ready: typed)
                _ = try await session.wait { $0.confirmation != nil }
                try await rejected { try await session.follow("Click Reset", ready: typed) }
                try await rejected {
                    try await session.engine.approve(id: typed.id, nonce: first, allow: true)
                }
                XCTAssertEqual(session.writes, [.type])
                _ = try await session.approve("Find shelf")
                let clicked = try await session.ready(after: typed)
                XCTAssertEqual(session.room.result.stringValue, "Fern alcove")
                try await rejected { try await session.follow("Click Reset", ready: typed) }
                try await session.follow("Read the visible text", ready: clicked)
                let read = try await session.ready(after: clicked)
                XCTAssertTrue(read.preview?["elements"]?.formatted.contains("Fern alcove") == true)
                let steps = try XCTUnwrap(read.decisions)
                XCTAssertEqual(steps.map(\.verb), [.type, .click, .read])
                XCTAssertEqual(steps.map(\.reviewed), [true, true, false])
                XCTAssertTrue(steps.allSatisfy { $0.outcome == .verified })
                XCTAssertGreaterThan(
                    try XCTUnwrap(read.metrics["steps_used"]?.double),
                    try XCTUnwrap(typed.metrics["steps_used"]?.double))
                XCTAssertEqual(session.room.lookups, 1)
                XCTAssertEqual(session.room.resets, 0)
                XCTAssertEqual(session.writes, [.type, .click])
                try await session.engine.control(.finishWorkspace, id: typed.id)
                let finished = try await session.wait { $0.state.isTerminal }
                XCTAssertEqual(finished.state, .completed)
                XCTAssertFalse(finished.canFollowUp)
                try await rejected { try await session.follow("Click Reset", ready: read) }
            }
        }

        func testHiddenChangeOrNewGenerationBlocksInferenceAndDispatch() async throws {
            for generationChanged in [false, true] {
                try await fixture { session in
                    try await session.start("Type Botany into Collection", stubInference: true)
                    _ = try await session.approve("Collection", value: "Botany")
                    let held = try await session.ready()
                    let calls = session.inferences
                    XCTAssertGreaterThan(calls, 0)
                    let snapshot = try session.room.inspect()
                    if generationChanged {
                        session.generation += 1
                    } else {
                        let hidden = try snapshot.named("Blue bookmark")
                        let label = try XCTUnwrap(
                            snapshot.controls[hidden.id]?.controlView as? NSTextField)
                        label.stringValue = "Orange bookmark"
                        XCTAssertNotEqual(
                            try session.room.inspect().view.fingerprint, snapshot.view.fingerprint)
                    }
                    try await session.follow("Click Find shelf", ready: held)
                    let paused = try await session.wait { $0.state == .paused }
                    XCTAssertEqual(paused.requiresRestart, true)
                    XCTAssertFalse(paused.canFollowUp)
                    XCTAssertNil(paused.confirmation)
                    XCTAssertEqual(session.inferences, calls)
                    XCTAssertEqual(session.writes, [.type])
                    XCTAssertEqual(session.room.lookups, 0)
                    try await rejected { try await session.engine.control(.resume, id: held.id) }
                    try await session.engine.control(.cancel, id: held.id)
                }
            }
        }

        func testRevokingPendingSecondTurnRejectsTheExactApproval() async throws {
            try await fixture { session in
                try await session.start("Read the visible text")
                let held = try await session.ready()
                try await session.follow("Click Find shelf", ready: held)
                let pending = try await session.wait { $0.confirmation != nil }
                let review = try XCTUnwrap(pending.confirmation)
                try await session.engine.control(.revoke, id: held.id)
                let revoked = try await session.wait { $0.state == .cancelled }
                XCTAssertNil(revoked.confirmation)
                try await rejected {
                    try await session.engine.approve(id: held.id, nonce: review.nonce, allow: true)
                }
                XCTAssertTrue(session.writes.isEmpty)
                XCTAssertEqual(session.room.lookups, 0)
            }
        }

        func testTurnCannotRenewOriginalPermission() async throws {
            try await fixture { session in
                try await session.start("Read the visible text", ttl: 3)
                let first = try await session.ready()
                try await Task.sleep(for: .milliseconds(1500))
                try await session.follow("Read the visible text", ready: first)
                let next = try await session.ready(after: first)
                let expired = try await session.wait { $0.state.isTerminal }
                XCTAssertEqual(expired.state, .cancelled)
                XCTAssertLessThan(expired.updatedAt - first.createdAt, 4)
                try await rejected { try await session.follow("Click Reset", ready: next) }
                XCTAssertTrue(session.writes.isEmpty)
            }
        }

        #if ORBIT_NATIVE_IDLE_TEST
            /// The normal, unmodified engine timer. The longer grant leaves
            /// room to distinguish idle completion from a permission expiry.
            func testTwoMinuteIdleEndsWithoutPollingOrInput() async throws {
                try await fixture { session in
                    try await session.start("Read the visible text", ttl: 150)
                    let parked = try await session.ready()
                    let requests = session.observations
                    XCTAssertGreaterThan(requests, 0)
                    try await Task.sleep(for: .seconds(118))
                    let unchanged = try await session.ready()
                    XCTAssertEqual(unchanged.updatedAt, parked.updatedAt)
                    XCTAssertFalse(session.closed)
                    let finished = try await session.wait { $0.state.isTerminal }
                    XCTAssertEqual(finished.state, .completed)
                    XCTAssertGreaterThanOrEqual(finished.updatedAt - parked.updatedAt, 119)
                    XCTAssertLessThan(finished.updatedAt - parked.updatedAt, 125)
                    XCTAssertFalse(finished.canFollowUp)
                    try await rejected { try await session.follow("Click Reset", ready: parked) }
                    XCTAssertEqual(session.observations, requests)
                    XCTAssertTrue(session.writes.isEmpty)
                    XCTAssertEqual(session.room.resets, 0)
                }
            }
        #endif
    }
#endif
