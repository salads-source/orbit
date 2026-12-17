import Foundation
import XCTest

@testable import OrbitCore

final class SelectionGroundingTests: XCTestCase {
    private let review: Set<String> = ["finish", "ask_user"]

    private func query(
        _ goal: String = "Choose Birch in the dropdown", value: String = "Birch",
        control: String = "combobox", last: String = "select · VERIFIED",
        target: Int = 2, extra: [LocalInput.Control] = [],
        actions: [String] = ["select", "click", "read", "finish", "ask_user"]
    ) -> LocalInput {
        LocalInput(
            role: .planner, instruction: goal, origin: "https://desk.invalid", source: "playwright",
            actions: actions,
            history: [
                last, "Verified actions on this document: select",
                "Last write verified on control \(target). Changed controls: 2 = '\(value)'.",
            ],
            controls: [
                .init(number: 1, role: "heading", text: "Wood samples"),
                .init(number: 2, role: control, text: value),
                .init(number: 3, role: "button", text: "Save"),
            ] + extra, changedControls: [2])
    }

    func testOneVerifiedMenuChangeCanOnlyBeReviewed() {
        for (goal, value) in [
            ("Choose Birch in the dropdown", "Birch"),
            ("Could you please pick “Night Train” from the menu?", "Night Train"),
            ("Select option 33.", "33"),
            ("Choose 'São Tomé' from the drop-down list", "São Tomé"),
        ] {
            let input = query(goal, value: value)
            XCTAssertEqual(input.corroboratedOutcomeRow, 2, goal)
            XCTAssertEqual(input.outcomeRows(operations: review), [2])
            XCTAssertTrue(input.outcomeRows(operations: review.union(["select"])).isEmpty)
            let outcome = input.outcomeStep(row: "2", operations: review)
            XCTAssertEqual(outcome.verb, "finish")
            XCTAssertEqual(outcome.message, value)
            XCTAssertEqual(input.outcomeStep(row: "3", operations: review).verb, "ask_user")
            XCTAssertEqual(input.outcomeStep(row: "unclear", operations: review).verb, "ask_user")
        }
    }

    func testSelectionReviewNeedsTheFreshWriteAndExactlyOneChangedMenu() {
        var noChanges = query()
        noChanges.changedControls = nil
        var otherChanges = query()
        otherChanges.changedControls = [2, 3]
        var differentChange = query()
        differentChange.changedControls = [1]
        for input in [
            noChanges, otherChanges, differentChange, query(last: "select · INCONCLUSIVE"),
            query(last: "click · VERIFIED"), query(target: 3), query(control: "listbox"),
            query(control: "textbox"), query(actions: ["select", "finish"]),
            query(actions: ["select", "ask_user"]),
            query(extra: [.init(number: 4, role: "combobox", text: "Oak")]),
        ] {
            XCTAssertNil(input.corroboratedOutcomeRow)
            XCTAssertTrue(input.outcomeRows(operations: review).isEmpty)
        }
    }

    func testSameControlRemainsAvailableForFurtherStepsAndDifferentValues() {
        for (goal, value) in [
            ("Select 3", "33"), ("Choose Birch", "White Birch"), ("Choose White Birch", "Birch"),
            ("Select Oak in the dropdown", "Birch"), ("Select Birch twice", "Birch"),
            ("Select Birch again", "Birch"), ("Choose Birch in the dropdown then save", "Birch"),
            ("Choose Birch then Oak in the same dropdown", "Birch"),
            ("Choose Birch then Oak in the same dropdown", "Oak"),
            ("Pick Birch or Oak", "Birch or Oak"), ("Select Birch again", "Birch again"),
            ("Select Birch and save", "Birch and save"),
        ] {
            let input = query(goal, value: value)
            XCTAssertNil(input.corroboratedOutcomeRow, goal)
            XCTAssertTrue(input.outcomeRows(operations: review).isEmpty, goal)
        }
    }

    #if ORBIT_APPLE_MODEL_TEST
        @MainActor
        func testAppleReviewsOneVerifiedChoiceWithoutAnotherAction() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let reply = try await OnDeviceModel.generate(query())
            XCTAssertGreaterThan(reply.inputTokens, 0)
            XCTAssertGreaterThan(reply.outputTokens, 0)
            XCTAssertEqual(reply.step?.verb, "finish")
            XCTAssertEqual(reply.step?.message, "Birch")
        }
    #endif
}
