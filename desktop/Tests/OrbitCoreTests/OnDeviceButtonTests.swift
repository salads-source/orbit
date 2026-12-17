import Foundation
import XCTest

@testable import OrbitCore

final class OnDeviceButtonTests: XCTestCase {
    private func query(
        _ instruction: String = "Click Renew loan", label: String = "Renew loan",
        control: String = "button", extra: LocalInput.Control? = nil, history: [String] = [],
        role: LocalInput.Role = .planner, omitted: [Int] = [], feedback: String = "status",
        actions: [String] = ["type", "select", "click", "read", "scroll", "finish", "ask_user"]
    ) -> LocalInput {
        var rows: [LocalInput.Control] = [
            .init(number: 1, role: "button", text: "Return loan"),
            .init(number: 2, role: "textbox", text: "Search"),
            .init(number: 3, role: "button", text: "Renew all loans"),
            .init(number: 4, role: control, text: label),
            .init(number: 5, role: feedback, text: history.isEmpty ? "Loan active" : "Loan renewed"),
        ]
        if let extra { rows.append(extra) }
        return LocalInput(
            role: role, instruction: instruction, origin: "https://library.test", source: "chrome",
            actions: actions, history: history, controls: rows, omittedClicks: omitted,
            changedControls: history.isEmpty ? [] : [5])
    }

    func testOnlySingleWholeLabelClickOrClarificationSurvive() throws {
        for goal in [
            "Click Renew loan", "Click the RENEW LOAN button.",
            "Please click on “Renew loan”!", "Could you please click 'Renew loan'?",
            "Orbit, click on the Renew loan button", "Click \"Renew loan\"",
        ] {
            let button = try XCTUnwrap(NamedButton(query(goal)), goal)
            XCTAssertEqual(button, .offer(4))
            XCTAssertTrue(button.permits("click", at: 4))
            XCTAssertTrue(button.permits("ask_user", at: 0))
            XCTAssertFalse(button.permits("click", at: 1))
            for action in ["type", "select", "scroll", "read", "wait", "finish"] {
                XCTAssertFalse(button.permits(action, at: 4), action)
            }
        }
        XCTAssertEqual(
            NamedButton(query("Click Listar São Paulo", label: "Listar São Paulo", control: "AXButton")),
            .offer(4))
    }

    func testNotForVagueRepeatedConditionalMixedOrAmbiguousRequests() {
        for goal in [
            "Click", "Click the first button", "Click it", "Click something",
            "Click Renew", "Click Renew loan then open Messages", "Click Renew loan twice",
            "Click Renew loan if available", "Click Renew loan and return", "Click Select or Cancel",
            "Click Renew loan, wait", "Do not click Renew loan", "What happens if I click Renew loan?",
            "Type “Click Renew loan”", "Click Renew loan\nClick Return loan",
        ] {
            XCTAssertNil(NamedButton(query(goal)), goal)
        }
        XCTAssertNil(NamedButton(query("Click Renew loan then return", label: "Renew loan then return")))
        XCTAssertNil(NamedButton(query(role: .decision)))
        XCTAssertNil(NamedButton(query(control: "link")))
        XCTAssertNil(
            NamedButton(query(extra: .init(number: 6, role: "button", text: "renew Loan"), omitted: [6]))
        )
        XCTAssertNil(NamedButton(query(extra: .init(number: 6, role: "link", text: "Renew loan"))))
        XCTAssertNil(NamedButton(query(extra: .init(number: 6, role: "AXCheckBox", text: "Renew loan"))))
        XCTAssertNil(
            NamedButton(
                query(
                    "Click Renew loan button",
                    extra: .init(number: 6, role: "button", text: "Renew loan button"))))
        var scrolling = query()
        scrolling.landmark = "Renew loan"
        XCTAssertNil(NamedButton(scrolling))
    }

    func testNoPromotionOfVetoedUnavailableOrUncertainClick() {
        for view in [
            query(omitted: [4]), query(actions: ["read", "ask_user"]),
            query(history: ["click · INCONCLUSIVE"]), query(history: ["click · FAILED"]),
        ] {
            XCTAssertEqual(NamedButton(view), .clarify)
        }
        XCTAssertEqual(NamedButton(query(omitted: [1, 3])), .offer(4))
    }

    func testVerifiedClickRemainsReviewOnlyAcrossReads() throws {
        let receipt = ["click · VERIFIED", "Verified actions on this document: click #4"]
        for history in [receipt, receipt + ["read · VERIFIED"]] {
            let review = try XCTUnwrap(NamedButton(query(history: history, omitted: [4])))
            XCTAssertEqual(review, .review)
            for verb in ["finish", "read", "ask_user"] {
                XCTAssertTrue(review.permits(verb, at: 0))
            }
            for verb in ["click", "type", "scroll", "wait", "select"] {
                XCTAssertFalse(review.permits(verb, at: 4))
            }
        }
    }

    func testDisappearedButtonRequiresAReceiptAndWholeLabelHintForReview() {
        let hint = "Verified actions on this document: click (Renew loan)"
        XCTAssertEqual(
            NamedButton(query(label: "Collect", history: ["click · VERIFIED", hint])), .review)
        XCTAssertNil(NamedButton(query(label: "Collect", history: [hint])))
        XCTAssertNil(
            NamedButton(
                query(
                    label: "Collect",
                    history: [
                        "click · VERIFIED", "Verified actions on this document: click (loan)",
                    ])))
    }

    #if ORBIT_APPLE_MODEL_TEST
        @MainActor func testAppleProposesTheNamedButtonAndReviewsItsVisibleResult() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let proposed = try await OnDeviceModel.generate(query())
            XCTAssertGreaterThan(proposed.inputTokens, 0)
            XCTAssertGreaterThan(proposed.outputTokens, 0)
            XCTAssertEqual(proposed.step?.verb, "click")
            XCTAssertEqual(proposed.step?.element, 4)
            let changed = query(history: [
                "click · VERIFIED", "Verified actions on this document: click #4",
                "Last write verified on control 4. Changed controls: 5 = 'Loan renewed'.",
            ])
            let result = try await OnDeviceModel.generate(changed)
            XCTAssertEqual(result.step?.verb, "finish")
            let paragraph = try await OnDeviceModel.generate(
                query(history: changed.history, feedback: "paragraph"))
            XCTAssertTrue(["finish", "read", "ask_user"].contains(paragraph.step?.verb ?? ""))
            let blocked = try await OnDeviceModel.generate(query(omitted: [4]))
            XCTAssertEqual(blocked.step?.verb, "ask_user")
        }
    #endif
}
