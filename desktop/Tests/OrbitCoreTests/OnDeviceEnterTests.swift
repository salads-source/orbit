import Foundation
import XCTest

@testable import OrbitCore

final class OnDeviceEnterTests: XCTestCase {
    private let instruction = "Type Amber Coast into the Search field, then press Enter"
    private let typed = [
        "type · VERIFIED", "Verified actions on this document: type (search)",
        "Last write verified on control 2. Changed controls: 2 = 'Search: Amber Coast'.",
    ]
    private let pressed = [
        "type · VERIFIED", "press · VERIFIED",
        "Last write verified on the view. Changed controls: 4 = 'Results for Amber Coast'.",
    ]

    private func query(
        _ goal: String, field: String = "Search", kind: String = "textbox",
        history: [String] = [], changes: [Int] = [], other: String? = nil,
        source: String = "playwright", role: LocalInput.Role = .planner,
        actions: [String] = ["type", "press", "click", "read", "scroll", "finish", "ask_user"]
    ) -> LocalInput {
        var rows: [LocalInput.Control] = [
            .init(number: 1, role: "heading", text: "Travel notes"),
            .init(number: 2, role: kind, text: field),
            .init(number: 3, role: "button", text: "Search"),
        ]
        if let other { rows.append(.init(number: 4, role: "textbox", text: other)) }
        if history.contains("press · VERIFIED") {
            rows.append(.init(number: 4, role: "status", text: "Results for Amber Coast"))
        }
        return LocalInput(
            role: role, instruction: goal, origin: "https://desk.invalid", source: source,
            actions: actions, history: history, controls: rows, changedControls: changes)
    }

    func testOneNamedFieldAndOneExplicitKey() {
        for kind in ["textbox", "searchbox", "TextArea", "input"] {
            XCTAssertEqual(
                BrowserEnter(query("Press Return in Notes", field: "Notes: A", kind: kind)),
                .press(2), kind)
        }
        XCTAssertEqual(
            BrowserEnter(
                query("Please press Enter in the Search box.", other: "Title", source: "chrome")),
            .press(2))
        XCTAssertEqual(BrowserEnter(query("Press Return in Title", other: "Title: X")), .press(4))
        XCTAssertEqual(BrowserEnter(query("Press Enter in Title", other: "Other")), .clarify)
        XCTAssertEqual(BrowserEnter(query("Press Enter in Search", other: "Search")), .clarify)
        XCTAssertEqual(
            BrowserEnter(query("Press Enter in Search", field: "Search: [redacted]")), .clarify)
        XCTAssertEqual(BrowserEnter(query("Press Enter in Search", kind: "password")), .clarify)
        XCTAssertEqual(BrowserEnter(query("Press Enter in Search", kind: "button")), .clarify)
        XCTAssertEqual(BrowserEnter(query("Press Enter in Search", kind: "axtextfield")), .clarify)
    }

    func testTypeThenEnterRequiresTheFreshVerifiedField() {
        XCTAssertEqual(BrowserEnter(query(instruction)), .type(2, "Amber Coast"))
        let value = "Search: Amber Coast"
        XCTAssertEqual(
            BrowserEnter(query(instruction, field: value, history: typed, changes: [2])), .press(2))
        let other = [
            "type · VERIFIED",
            "Last write verified on control 3. Changed controls: 2 = 'Search: Amber Coast'.",
        ]
        for input in [
            query(instruction, field: value, history: typed, changes: [4]),
            query(instruction, field: value, history: other, changes: [2]),
            query(instruction, field: value, history: ["type · VERIFIED"], changes: [2]),
            query(instruction, field: value, history: typed + ["read · VERIFIED"], changes: [2]),
            query(instruction, field: "Search: Amber", history: typed, changes: [2]),
            query(instruction, field: "Search: Amber Coasts", history: typed, changes: [2]),
            query(instruction, field: value, history: typed, changes: [2], other: value),
            query(instruction, history: ["type · INCONCLUSIVE"]),
            query(instruction, history: ["press · INCONCLUSIVE"]),
        ] {
            XCTAssertEqual(BrowserEnter(input), .clarify)
        }
        XCTAssertEqual(BrowserEnter(query(instruction, history: pressed, changes: [4])), .review)
        XCTAssertEqual(
            BrowserEnter(query(instruction, history: pressed, actions: ["finish", "ask_user"])), .review)
        XCTAssertEqual(BrowserEnter(query(instruction, history: ["press · VERIFIED"])), .clarify)
    }

    func testQuestionsInPlaceholdersAreMatchedWithoutCombiningDifferentFields() {
        let goal = "Type Echo into the Which location field, then press Enter"
        XCTAssertEqual(
            BrowserEnter(query(goal, field: "Which location?", other: "What needs filing?")),
            .type(2, "Echo"))
        XCTAssertEqual(
            BrowserEnter(query(goal, field: "Which location?", other: "Which location")),
            .clarify)
        XCTAssertEqual(
            BrowserEnter(query("Press Return in What needs filing", field: "What needs filing?: Echo")),
            .press(2))
        let receipt = [
            "type · VERIFIED",
            "Last write verified on control 2. Changed controls: 2 = 'Which location?: Echo'.",
        ]
        for command in [goal, "Type “Echo” into the Which location? field, then press Return"] {
            XCTAssertEqual(
                BrowserEnter(
                    query(command, field: "Which location?: Echo", history: receipt, changes: [2])),
                .press(2))
        }
    }

    func testNoNativeImplicitRepeatedOrConditionalShortcut() {
        XCTAssertNil(BrowserEnter(query("Type blue into the Search field")))
        XCTAssertNil(BrowserEnter(query("Search for blue", field: "Press Enter")))
        XCTAssertNil(BrowserEnter(query("Press Enter in Search", source: "native")))
        XCTAssertNil(BrowserEnter(query("Press Enter in Search", role: .decision)))
        XCTAssertEqual(
            BrowserEnter(query("Press Enter in Search", actions: ["read", "ask_user"])), .clarify)
        for goal in [
            "Press Enter", "Press Return twice", "Don't press Enter in Search",
            "Do not press Enter in Search", "If ready press Return in Search",
            "Press Return in Search and press Enter", "Press Enter in Search or Title",
            "Type “press Enter” into Search", "Press Enter in Search then click Accept",
        ] {
            XCTAssertEqual(BrowserEnter(query(goal)), .clarify, goal)
        }
    }

    private var afterNavigation: LocalInput {
        LocalInput(
            role: .planner, instruction: instruction, origin: "https://desk.invalid",
            source: "playwright", actions: ["click", "press", "type", "ask_user", "finish"],
            history: [
                "type · VERIFIED", "press · VERIFIED",
                "Last write verified on the view. Changed controls: 1 = 'Results for Amber Coast'.",
            ],
            controls: [
                .init(number: 1, role: "heading", text: "Results for Amber Coast"),
                .init(number: 2, role: "textbox", text: "Search"),
                .init(number: 3, role: "link", text: "Amber Coast map"),
            ], changedControls: [1])
    }

    func testFreshViewMayReuseAnOrdinalButCannotInviteASecondPress() {
        XCTAssertEqual(BrowserEnter(afterNavigation), .review)
        let direct = "Press Return in the Search box"
        let standalone = Array(pressed.dropFirst())
        XCTAssertEqual(BrowserEnter(query(direct, history: standalone, changes: [4])), .review)
        XCTAssertEqual(BrowserEnter(query(instruction, history: standalone, changes: [4])), .clarify)
    }

    #if ORBIT_APPLE_MODEL_TEST
        @MainActor
        func testModelProposesOneNamedPressAndStops() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let plan: [(LocalInput, String, Int, String)] = [
                (
                    query(instruction, actions: ["type", "press", "click", "ask_user"]), "type", 2,
                    "Amber Coast"
                ),
                (
                    query(instruction, field: "Search: Amber Coast", history: typed, changes: [2]),
                    "press", 2, "Enter"
                ),
                (query(instruction, history: pressed, changes: [4]), "finish", 0, ""),
                (afterNavigation, "finish", 0, ""),
                (
                    query("Press Return in Search", field: "Search: Birch", source: "chrome"), "press",
                    2, "Enter"
                ),
                (query("Press Enter in Search", other: "Search"), "ask_user", 0, ""),
                (
                    query(
                        "Type Echo into the Which location field, then press Enter",
                        field: "Which location?", other: "What needs filing?"),
                    "type", 2, "Echo"
                ),
                (
                    query("Type Birch in the Search field", actions: ["type", "click", "ask_user"]),
                    "type", 2, "Birch"
                ),
            ]
            for (input, verb, number, entry) in plan {
                let reply = try await OnDeviceModel.generate(input)
                let step = try XCTUnwrap(reply.step)
                XCTAssertEqual(step.verb, verb, input.instruction)
                XCTAssertEqual(step.element, number, input.instruction)
                XCTAssertEqual(step.entry, entry, input.instruction)
                XCTAssertFalse(step.message.isEmpty)
            }
        }
    #endif
}
