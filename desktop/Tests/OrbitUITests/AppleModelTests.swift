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

        func testOnDeviceSearchThroughSupervisor() async throws {
            try await check(
                "Look up Aurora in the catalogue using the search box and search button.",
                result: "Results for Aurora", writes: ["type", "click"])
        }

        func testOnDeviceAnswerWithAdvisor() async throws {
            try await check(
                "What item is listed in the editable table?",
                result: "Notebook", writes: [], advisor: true)
        }

        private func check(
            _ instruction: String, result expected: String, writes: [String], advisor: Bool = false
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
                studio.verifyText = writes.isEmpty ? "" : expected
                studio.draft = instruction
                studio.submit()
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
                        !["wait", "read", "extract", "highlight"].contains(verb)
                    else { return nil }
                    return String(verb)
                }
                XCTAssertEqual(changes, writes)
                XCTAssertTrue(String(describing: result.preview).contains(expected))
                if writes.isEmpty {
                    XCTAssertTrue(result.summary.localizedCaseInsensitiveContains(expected))
                }
                if advisor { XCTAssertGreaterThan(result.metrics["decision_llm_calls"]?.double ?? 0, 0) }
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
