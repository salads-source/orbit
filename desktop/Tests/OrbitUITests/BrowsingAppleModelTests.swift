#if ORBIT_APPLE_MODEL_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    @MainActor final class BrowsingAppleModelTests: XCTestCase {
        private struct Departure: Decodable {
            let station: String
            let platform: String
            let others: [String]
            let depth: Int
        }

        func testDiscoverPlatformBeyondViewport() async throws {
            try await browse { "scroll down until you see \($0), then tell me its platform" }
        }

        func testFindDepartureFartherDown() async throws {
            try await browse { "find \($0) farther down the departures page and tell me its platform" }
        }

        func testLookFurtherDownTimetable() async throws {
            try await browse {
                "look further down the timetable for \($0) and tell me which platform it uses"
            }
        }

        private func browse(instruction: (String) -> String) async throws {
            try await AutomaticAppleFixture.browsing.run { studio, url, origin, root in
                let departure = try JSONDecoder().decode(
                    Departure.self, from: Data(contentsOf: root.appending(path: "oracle")))
                // Only the destination enters the command. Orbit gets neither
                // the platform nor a number of scrolls nor a completion marker.
                let goal = instruction(departure.station)
                studio.preferences.quickScroll = true
                studio.preferences.plannerScroll = true
                studio.newAgent()
                XCTAssertTrue(studio.verifyText.isEmpty)
                studio.draft = "Open \(url) and \(goal)"
                studio.submit()
                let result = try await outcome(studio, goal: goal)
                let events = try String(contentsOf: root.appending(path: "events"), encoding: .ascii)
                let calls = result.metrics["llm_calls"]?.double ?? 0
                if case .array(let visible) = result.preview?["elements"] {
                    print(
                        "Automatic Apple browsing final view", visible.compactMap { $0["text"]?.string })
                }
                print(
                    "Automatic Apple browsing", goal, "expected", departure.platform,
                    "depth", departure.depth, "events", events.split(separator: "\n"),
                    result.state, result.summary, result.history, "model calls", calls)
                guard result.state == .waitingForUser, result.awaitingInstruction == true else {
                    throw UserIssue("The model did not answer. \(result.summary)")
                }
                let moves = result.history.filter { $0 == "scroll · VERIFIED" }.count
                XCTAssertEqual(moves, departure.depth)
                XCTAssertEqual(result.metrics["planner_scrolls"]?.double, Double(moves))
                XCTAssertEqual(result.metrics["direct_scrolls"]?.double ?? 0, 0)
                XCTAssertEqual(
                    events,
                    "initial\n" + String(repeating: "farther\n", count: departure.depth - 1)
                        + "visible\n")
                XCTAssertGreaterThanOrEqual(calls, Double(moves + 1))
                XCTAssertGreaterThan(result.metrics["combined_tokens"]?.double ?? 0, 0)
                XCTAssertEqual(result.metrics["screenshots_transmitted"]?.double, 0)
                XCTAssertEqual(result.preview?["origin"]?.string, origin)
                guard case .array(let rows) = result.preview?["elements"] else {
                    throw UserIssue("Missing filtered departure board.")
                }
                XCTAssertTrue(
                    rows.contains {
                        $0["text"]?.string == "\(departure.station) - Platform \(departure.platform)"
                    })
                XCTAssertTrue(result.summary.hasPrefix("Model response · "))
                XCTAssertTrue(result.summary.localizedCaseInsensitiveContains(departure.platform))
                for other in departure.others {
                    XCTAssertFalse(result.summary.localizedCaseInsensitiveContains(other))
                }
            }
        }

        private func outcome(_ studio: Studio, goal: String) async throws -> Agent {
            for _ in 0..<1800 {
                if let problem = studio.problem { throw UserIssue(problem) }
                guard !studio.confirmRemote && studio.pendingRemote == nil else {
                    throw UserIssue("Unexpected provider prompt.")
                }
                if let task = studio.commandAgent {
                    guard task.mode == .autonomous, task.target == "web",
                        studio.target == "automatic", task.goal == goal, task.provider == "apple",
                        task.directScroll == nil, task.plannerScroll == true,
                        studio.snapshot.bindings.isEmpty
                    else { throw UserIssue("Unexpected browsing assignment or planner. \(task.goal)") }
                    if let prompt = task.confirmation {
                        throw UserIssue("Unexpected approval. \(prompt.description)")
                    }
                    if task.state.isTerminal || task.state == .paused || task.state == .waitingForUser {
                        return task
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw UserIssue("Timed out waiting for a local browsing answer.")
        }
    }
#endif
