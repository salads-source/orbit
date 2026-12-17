import Foundation
import XCTest

@testable import OrbitCore

final class OnDeviceFieldTests: XCTestCase {
    private func query(
        _ goal: String, label: String = "Room code", additional: String = "Search",
        history: [String] = ["click · VERIFIED"],
        actions: [String] = ["type", "click", "read", "ask_user", "finish"]
    ) -> LocalInput {
        LocalInput(
            role: .planner, instruction: goal, origin: "https://club.test", source: "playwright",
            actions: actions, history: history,
            controls: [
                .init(number: 1, role: "button", text: "Submit"),
                .init(number: 2, role: "textbox", text: additional),
                .init(number: 3, role: "textbox", text: label),
                .init(number: 4, role: "text", text: "Use the room code from your reservation."),
            ])
    }
    private let goal = "Prepare the booking with the room code “Lark 408”."
    func testLiteralMustComeFromUserAndUnambiguouslyMatch() throws {
        let field = try XCTUnwrap(QuotedField(query(goal)))
        XCTAssertEqual(field.number, 3)
        XCTAssertEqual(field.value, "Lark 408")
        XCTAssertEqual(QuotedField(query("Set Room code to \"Haze\""))?.value, "Haze")
        XCTAssertNil(QuotedField(query(goal, label: "Code")))
        XCTAssertNil(QuotedField(query(goal, additional: "room code")))
        XCTAssertNil(QuotedField(query(goal, additional: "Room code: previous")))
        XCTAssertNil(QuotedField(query(goal, label: "Room code: existing")))
        XCTAssertNil(QuotedField(query(goal, history: ["type · VERIFIED"])))
        XCTAssertNil(QuotedField(query(goal, actions: ["read", "ask_user", "finish"])))
    }
    func testNoConstraintForQuestionsNegationsOrMixedArguments() {
        for instruction in [
            "What happened with the room code “Lark 408”?", "Do not fill Room code with “X”.",
            "If possible set Room code to “X”.", "Set Room code to “X” or “Y”.",
            "Set Room code to “<TOKEN_1>”", "Set Room code to “X” then send.",
            "Set Room code to “[REDACTED]”", "Discuss what the page says",
            "Set Room code to “X\u{000D}Y”",
        ] {
            XCTAssertNil(QuotedField(query(instruction)), instruction)
        }
    }
    #if ORBIT_APPLE_MODEL_TEST
        @MainActor func testAppleProposesTheLiteralInTheVisibleField() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let reply = try await OnDeviceModel.generate(query(goal))
            XCTAssertGreaterThan(reply.inputTokens, 0)
            XCTAssertEqual(reply.step?.verb, "type")
            XCTAssertEqual(reply.step?.element, 3)
            XCTAssertEqual(reply.step?.entry, "Lark 408")
        }
    #endif
}
