#if ORBIT_APPLE_MODEL_TEST
    import Foundation
    import OrbitCore
    import XCTest

    @testable import OrbitUI

    @MainActor final class PagingAppleModelTests: XCTestCase {
        struct Item: Decodable {
            let name: String
            let depth: Int
        }

        func testReadSeveralPagesWithOneReviewedControl() async throws {
            try await page(localCheck: true)
        }

        func testInstructionStopsAtItemWithoutAnExtraCheck() async throws {
            try await page(localCheck: false)
        }

        private func page(localCheck: Bool) async throws {
            try await AutomaticAppleFixture.paging.run { studio, url, origin, root in
                let item = try JSONDecoder().decode(
                    Item.self, from: Data(contentsOf: root.appending(path: "oracle")))
                studio.newAgent()
                // Neither case gives the model the page order or click count.
                if localCheck {
                    studio.verifyText = item.name
                    studio.finishOnMatch = true
                } else {
                    XCTAssertTrue(studio.verifyText.isEmpty)
                }
                studio.draft = "Open \(url) and click Next page until you see \(item.name)"
                studio.submit()
                var approval: String?
                for _ in 0..<900 {
                    try await Task.sleep(for: .milliseconds(50))
                    if let issue = studio.problem { throw UserIssue(issue) }
                    guard let task = studio.commandAgent else { continue }
                    guard task.mode == .autonomous, task.provider == "apple",
                        task.target == "web", studio.snapshot.bindings.isEmpty,
                        !studio.confirmRemote, studio.pendingRemote == nil
                    else { throw UserIssue("Unexpected planner or target.") }
                    if let prompt = task.confirmation {
                        if prompt.nonce == approval { continue }
                        guard approval == nil, prompt.verb.rawValue == "click",
                            (prompt.routineNavigation ?? 0) >= item.depth - 1,
                            task.preview?["origin"]?.string == origin,
                            case .array(let rows) = task.preview?["elements"],
                            let id = rows.first(where: {
                                $0["role"]?.string == "button" && $0["text"]?.string == "Next page"
                            })?["id"]?.string,
                            prompt.description == "Click → web · \(origin) · button “Next page” (\(id))"
                        else { throw UserIssue("Unexpected action or additional confirmation.") }
                        approval = prompt.nonce
                        studio.decide(task, allow: true, routineNavigation: true)
                        continue
                    }
                    guard task.state.isTerminal || task.state == .paused || task.state == .waitingForUser
                    else { continue }
                    let events = try String(contentsOf: root.appending(path: "events"), encoding: .ascii)
                    print(
                        "Apple paging expected", item.depth, task.state, task.summary,
                        task.history, events.split(separator: "\n"))
                    if localCheck {
                        XCTAssertEqual(task.state, .completed)
                        XCTAssertEqual(task.metrics["local_completions"]?.double, 1)
                    } else {
                        XCTAssertTrue(task.state == .completed || task.awaitingInstruction == true)
                        XCTAssertEqual(task.metrics["instruction_stops"]?.double, 1)
                    }
                    XCTAssertNotNil(approval)
                    XCTAssertEqual(
                        events.split(separator: "\n").map(String.init),
                        (0...item.depth).map { "page\($0)" })
                    XCTAssertEqual(task.history.filter { $0 == "click · VERIFIED" }.count, item.depth)
                    XCTAssertEqual(task.metrics["routine_clicks"]?.double, Double(item.depth - 1))
                    XCTAssertEqual(task.metrics["screenshots_transmitted"]?.double, 0)
                    XCTAssertGreaterThanOrEqual(
                        task.metrics["llm_calls"]?.double ?? 0, Double(item.depth))
                    return
                }
                throw UserIssue("No verified result before the deadline.")
            }
        }
    }
#endif
