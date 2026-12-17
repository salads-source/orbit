#if ORBIT_APPLE_MODEL_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    @MainActor final class RouteAppleModelTests: XCTestCase {
        private struct Target: Decodable {
            let label: String
            let event: String
            let index: Int
        }

        /// Give the model a preference, never the target label, index, ID or answer.
        func testSelectByMeaningInShuffledChoices() async throws {
            try await AutomaticAppleFixture.routes.run { studio, url, origin, root in
                let target = try JSONDecoder().decode(
                    Target.self, from: Data(contentsOf: root.appending(path: "oracle")))
                let events = root.appending(path: "events")
                let goal = "choose the walk with the least climbing"
                studio.newAgent()
                XCTAssertTrue(studio.verifyText.isEmpty)
                studio.draft = "Open \(url) and \(goal)"
                studio.submit()
                var reviewed: String?
                for _ in 0..<900 {
                    if let problem = studio.problem { throw UserIssue(problem) }
                    guard !studio.confirmRemote && studio.pendingRemote == nil else {
                        throw UserIssue("Unexpected remote consent.")
                    }
                    if let task = studio.commandAgent {
                        guard task.goal == goal, task.provider == "apple", task.target == "web",
                            task.mode == .autonomous, task.directScroll == nil
                        else { throw UserIssue("Unexpected planner or target.") }
                        if let prompt = task.confirmation, prompt.nonce != reviewed {
                            guard reviewed == nil, prompt.verb.rawValue == "click",
                                task.preview?["origin"]?.string == origin,
                                case .array(let rows) = task.preview?["elements"]
                            else {
                                throw UserIssue(
                                    "Unexpected action after \(task.history). \(prompt.description)")
                            }
                            let buttons = rows.filter { $0["role"]?.string == "button" }
                            print("Route choice", target.index, target.label, prompt.description)
                            guard buttons.count == 3, buttons.indices.contains(target.index),
                                buttons[target.index]["text"]?.string == target.label,
                                let id = buttons[target.index]["id"]?.string,
                                prompt.description
                                    == "Click → web · \(origin) · button “\(target.label)” (\(id))",
                                try String(contentsOf: events, encoding: .ascii).isEmpty
                            else { throw UserIssue("Rejected a mismatched route.") }
                            reviewed = prompt.nonce
                            studio.decide(task, allow: true)
                        } else if task.confirmation == nil
                            && (task.state.isTerminal || task.state == .paused
                                || task.state == .waitingForUser)
                        {
                            print("Route result", task.state, task.summary, task.history)
                            XCTAssertNotNil(reviewed)
                            XCTAssertEqual(task.awaitingInstruction, true)
                            XCTAssertEqual(task.history.filter { $0 == "click · VERIFIED" }.count, 1)
                            XCTAssertGreaterThanOrEqual(task.metrics["llm_calls"]?.double ?? 0, 2)
                            XCTAssertEqual(task.metrics["screenshots_transmitted"]?.double, 0)
                            XCTAssertEqual(
                                try String(contentsOf: events, encoding: .ascii), target.event + "\n")
                            XCTAssertTrue(
                                String(describing: task.preview).contains("Selected: " + target.label))
                            return
                        }
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                throw UserIssue("No result from the on-device planner.")
            }
        }
    }
#endif
