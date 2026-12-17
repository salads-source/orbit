#if ORBIT_APPLE_MODEL_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Opt-in, never part of offline model-free CI. The only target is the
    /// intercepted fixture. This invokes the actual on-device language model.
    @MainActor final class AppleModelTests: XCTestCase {
        func testOnDevicePlannerThroughSupervisor() async throws {
            try await check(
                "In the sample inbox, mark the message as read.",
                result: "Message read", writes: ["click"])
        }

        func testOnDeviceRecognizesAnEffectWithoutBeingGivenTheExpectedText() async throws {
            try await check(
                "In the sample inbox, mark the message as read.",
                result: "Message read", writes: ["click"], requireText: false)
        }

        func testOnDeviceSearchThroughSupervisor() async throws {
            try await check(
                "Look up Aurora in the catalogue using the search box and search button.",
                result: "Results for Aurora", writes: ["type", "click"])
        }

        func testSearchFinishesWithoutSharingNewResultWithPlanner() async throws {
            try await check(
                "Look up Aurora in the catalogue using the search box and search button.",
                result: "Results for Aurora", writes: ["type", "click"], finishLocally: true)
        }

        func testOnDeviceAnswerWithAdvisor() async throws {
            try await check(
                "What item is listed in the editable table?",
                result: "Notebook", writes: [], advisor: true)
        }

        func testOnDeviceWorkflowRepairThroughSupervisor() async throws {
            try await check(
                "Search for Iris using the search box and button.",
                result: "Results for Iris", writes: ["type", "click"], repair: true)
        }

        private func startChangedWorkflow(
            _ studio: Studio, goal: String, expected: String
        ) async throws {
            let stale = RecordedBrowserSteps(
                version: 1, origin: "https://demo.orbit.invalid",
                steps: [
                    .init(
                        action: "click", id: "submit", role: "stale-role",
                        bounds: Rect(x: 0.1, y: 0.2, width: 0.1, height: 0.1), parameter: nil)
                ])
            let recipe = try await studio.client.call(
                "save_workflow", SaveWorkflow(name: "Fixture search", taskId: nil, recording: stale),
                as: WorkflowID.self)
            var request = Start(
                goal: "Fixture search", mode: .autonomous,
                policy: studio.policy(target: "demo", scope: "demo"))
            request.verifyText = expected
            request.maxSteps = 5
            var run = PlayWorkflow(workflowId: recipe.id, request: request, arguments: [:])
            try run.withRecovery(goal, using: .apple)
            _ = try await studio.playWorkflow(run, scope: "demo")
        }

        private func check(
            _ instruction: String, result expected: String, writes: [String], advisor: Bool = false,
            repair: Bool = false, finishLocally: Bool = false, requireText: Bool = true
        ) async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let scratch = URL(fileURLWithPath: "/private/tmp/orbit-on-device-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let studio = Studio(testDirectory: scratch)
            func cleanup() async {
                await studio.shutdown()
                try? FileManager.default.removeItem(at: scratch)
            }
            do {
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No fixture engine") }
                studio.preferences.provider = .apple
                studio.preferences.decision = advisor ? .apple : nil
                studio.preferences.shareImage = false
                studio.preferences.localOnly = true
                studio.preferences.maxSteps = 5
                studio.selectTarget("demo")
                studio.mode = writes.isEmpty ? .guide : .autonomous
                studio.verifyText = writes.isEmpty || !requireText ? "" : expected
                studio.finishOnMatch = finishLocally
                studio.draft = instruction
                if repair {
                    try await startChangedWorkflow(studio, goal: instruction, expected: expected)
                } else {
                    studio.submit()
                }
                for _ in 0..<1800 {
                    if let issue = studio.problem { throw UserIssue(issue) }
                    if let task = studio.commandAgent,
                        task.state.isTerminal || task.state == .paused || task.state == .waitingForUser
                    {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let result = try XCTUnwrap(studio.commandAgent)
                print(
                    "Apple fixture result", result.state, result.summary, result.history,
                    ["llm_calls", "model_ms", "model_ttft_ms", "combined_tokens", "duplicates_blocked"]
                        .map {
                            "\($0)=\(result.metrics[$0]?.double ?? 0)"
                        })
                XCTAssertEqual(result.provider, "apple")
                XCTAssertEqual(result.target, "demo")
                XCTAssertEqual(result.state, .completed)
                let changes = result.history.compactMap { item -> String? in
                    guard let verb = item.split(separator: " ").first,
                        !["wait", "read", "extract", "highlight", "Workflow"].contains(verb)
                    else { return nil }
                    return String(verb)
                }
                XCTAssertEqual(changes, writes)
                XCTAssertTrue(String(describing: result.preview).contains(expected))
                if writes.isEmpty {
                    XCTAssertTrue(result.summary.localizedCaseInsensitiveContains(expected))
                }
                if advisor { XCTAssertGreaterThan(result.metrics["decision_llm_calls"]?.double ?? 0, 0) }
                if repair {
                    XCTAssertEqual(result.metrics["replans"]?.double, 1)
                    XCTAssertEqual(result.metrics["cache_hits"]?.double, 0)
                    XCTAssertEqual(result.reusable, true)
                }
                if finishLocally {
                    XCTAssertFalse(studio.finishOnMatch)
                    XCTAssertEqual(result.metrics["local_completions"]?.double, 1)
                    XCTAssertEqual(result.metrics["llm_calls"]?.double, 2)
                    XCTAssertTrue(result.summary.contains("verified locally"))
                }
                XCTAssertGreaterThanOrEqual(result.metrics["llm_calls"]?.double ?? 0, 2)
                XCTAssertGreaterThan(result.metrics["combined_tokens"]?.double ?? 0, 0)
                XCTAssertEqual(result.metrics["screenshots_transmitted"]?.double, 0)
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }
#endif
