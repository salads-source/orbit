#if ORBIT_APPLE_MODEL_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Shared disposable website, test-only preferences and the real on-device planner.
    @MainActor enum AutomaticAppleFixture {
        case practice, browsing, routes, paging

        func run(_ test: (Studio, String, String, URL) async throws -> Void) async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let files = FileManager.default
            let root = URL(fileURLWithPath: "/private/tmp/orbit-\(self)-\(UUID().uuidString)")
            try files.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let studio = Studio(testDirectory: root)
            let site = Process()
            func close() async {
                await studio.shutdown()
                if site.isRunning { site.terminate() }
                for _ in 0..<80 where site.isRunning {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertFalse(site.isRunning)
                if !site.isRunning { try? files.removeItem(at: root) }
            }
            do {
                let helper = studio.config.projectRoot.appending(
                    path: "engine/tests/desktop_\(self).py")
                site.executableURL = studio.config.python
                site.arguments = ["-I", "-B", helper.path, root.path]
                try site.run()
                let ready = root.appending(path: "ready")
                for _ in 0..<200 where site.isRunning && !files.fileExists(atPath: ready.path) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let url = try String(contentsOf: ready, encoding: .utf8)
                guard site.isRunning, let origin = Studio.webOrigin(url),
                    origin.hasPrefix("http://127.0.0.1:"), url.hasPrefix(origin + "/")
                else { throw UserIssue("Expected a disposable loopback site.") }
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No private engine.") }
                studio.environment.foreground = {
                    XCTFail("Named websites must not inspect the foreground.")
                    throw UserIssue("No foreground lookup permitted.")
                }
                studio.preferences.onboarded = true
                studio.preferences.provider = .apple
                studio.preferences.localOnly = true
                studio.preferences.shareImage = false
                studio.preferences.openSitesInChrome = false
                studio.preferences.headless = true
                studio.preferences.sites = [origin]
                studio.preferences.startMode = .background
                studio.preferences.maxSteps = 6
                try await test(studio, url, origin, root)
            } catch {
                await close()
                throw error
            }
            await close()
        }
    }

    /// Only the two known, ordered fixture buttons can receive approval.
    @MainActor final class AutomaticAppleModelTests: XCTestCase {
        func testNamedPracticeSiteThroughAutomatic() async throws {
            try await AutomaticAppleFixture.practice.run { studio, url, origin, root in
                studio.newAgent()
                studio.verifyText = "Practice round complete"
                studio.finishOnMatch = true
                let request = "Hey can you open \(url) and play a practice round"
                studio.testTranscript(request, final: false)
                XCTAssertFalse(studio.launching)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                studio.testTranscript(request, final: true)
                try await review(studio, origin: origin, events: root.appending(path: "events"))
            }
        }

        private func review(_ studio: Studio, origin: String, events: URL) async throws {
            let labels = ["Start practice", "Play round"]
            var approvals = Set<String>()
            var taskID: String?
            for _ in 0..<1800 {
                if let problem = studio.problem { throw UserIssue(problem) }
                guard !studio.confirmRemote && studio.pendingRemote == nil else {
                    throw UserIssue("Unexpected provider prompt.")
                }
                if let task = studio.commandAgent {
                    taskID = taskID ?? task.id
                    guard task.id == taskID, task.mode == .autonomous, task.target == "web",
                        studio.target == "automatic", task.goal == "play a practice round",
                        task.provider == "apple", studio.snapshot.bindings.isEmpty
                    else { throw UserIssue("Unexpected practice destination or planner.") }
                    if task.state.isTerminal || task.state == .paused
                        || (task.state == .waitingForUser && task.confirmation == nil)
                    {
                        print(
                            "Automatic Apple fixture", task.state, task.summary, task.history,
                            "model calls", task.metrics["llm_calls"]?.double ?? 0,
                            "approvals", approvals.count)
                        guard task.state == .completed else {
                            throw UserIssue("Practice stalled. \(task.summary)")
                        }
                        XCTAssertEqual(approvals.count, labels.count)
                        XCTAssertEqual(task.history.filter { $0 == "click · VERIFIED" }.count, 2)
                        XCTAssertEqual(task.metrics["local_completions"]?.double, 1)
                        XCTAssertGreaterThanOrEqual(task.metrics["llm_calls"]?.double ?? 0, 2)
                        XCTAssertGreaterThan(task.metrics["combined_tokens"]?.double ?? 0, 0)
                        XCTAssertEqual(task.metrics["screenshots_transmitted"]?.double, 0)
                        XCTAssertEqual(task.preview?["origin"]?.string, origin)
                        XCTAssertTrue(
                            try elements(task).contains {
                                $0["text"]?.string == "Practice round complete"
                            })
                        XCTAssertEqual(try String(contentsOf: events, encoding: .ascii), "start\nplay\n")
                        return
                    }
                    if let prompt = task.confirmation, !approvals.contains(prompt.nonce) {
                        let buttons = try elements(task).filter { $0["role"]?.string == "button" }
                        let index = approvals.count
                        guard index < labels.count, prompt.verb.rawValue == "click",
                            task.preview?["origin"]?.string == origin, buttons.count == 1,
                            buttons[0]["text"]?.string == labels[index],
                            let id = buttons[0]["id"]?.string,
                            prompt.description
                                == "Click → web · \(origin) · button “\(labels[index])” (\(id))",
                            try String(contentsOf: events, encoding: .ascii)
                                == (index == 0 ? "" : "start\n")
                        else { throw UserIssue("Unexpected practice action. \(prompt.description)") }
                        approvals.insert(prompt.nonce)
                        studio.decide(task, allow: true)
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw UserIssue("Timed out waiting for the local practice result.")
        }

        private func elements(_ task: Agent) throws -> [JSONValue] {
            guard case .array(let controls) = task.preview?["elements"] else {
                throw UserIssue("Missing filtered practice view.")
            }
            return controls
        }
    }
#endif
