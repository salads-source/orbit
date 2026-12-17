import Foundation
import XCTest

@testable import OrbitCore

final class OnDeviceRowTests: XCTestCase {
    private func query(
        _ goal: String, _ matrix: [[String]], _ buttons: [String],
        status: String = "Pick an entry", changed: Bool = false, omit: [Int] = []
    ) -> LocalInput {
        var controls = [LocalInput.Control(number: 1, role: "status", text: status)]
        for (row, cells) in matrix.enumerated() {
            for (column, text) in cells.enumerated() {
                let bounds = Rect(
                    x: Double(column * 100), y: Double(25 * (row + 1)), width: 95, height: 20)
                let role = row == 0 ? "columnheader" : (column == 0 ? "rowheader" : "cell")
                controls.append(
                    .init(number: controls.count + 1, role: role, text: text, bounds: bounds))
            }
        }
        for label in buttons {
            controls.append(.init(number: controls.count + 1, role: "button", text: label))
        }
        return LocalInput(
            role: .planner, instruction: goal, origin: "https://example.invalid", source: "playwright",
            actions: ["read", "click", "scroll", "wait", "ask_user", "finish"],
            history: changed
                ? [
                    "click · VERIFIED",
                    "Last write verified on the view. Changed controls: 1 = '\(status)'.",
                ] : [],
            controls: controls, omittedClicks: omit, changedControls: changed ? [1] : [])
    }

    private func candidates(_ input: LocalInput) -> TableChoices? {
        let offered = Set(input.controls.filter { $0.role == "button" }.map(\.number))
            .subtracting(input.omittedClicks ?? [])
        return TableChoices(input, offered: offered)
    }

    private func subscriptions(_ following: Set<String> = ["Nova"]) -> LocalInput {
        let matrix = [
            ["Journal", "Edition", "Frequency"],
            ["Atlas", "Regional", "Monthly"], ["Sage", "Regional", "Weekly"],
            ["North", "National", "Weekly"], ["Nova", "National", "Monthly"],
            ["Venus", "Regional", "Weekly"],
        ]
        let titles = ["North", "Venus", "Atlas", "Sage", "Nova"]
        let buttons = titles.map { (following.contains($0) ? "Unfollow " : "Follow ") + $0 }
        return query(
            "Follow the two regional journals published weekly. Keep existing subscriptions.",
            matrix, buttons, status: "Following: " + following.sorted().joined(separator: ", "),
            changed: true)
    }

    private func capacity(_ minimum: Int) -> LocalInput {
        query(
            "Deploy Catalog on the smallest available node that fits the entire workload.",
            [
                ["Node", "Slots", "State"], ["Ash", "22", "Available"],
                ["Crow", "12", "Available"], ["Toad", "15", "Offline"],
                ["Hen", "16", "Available"], ["Jay", "10", "Available"],
            ],
            ["Assign Jay", "Assign Ash", "Assign Crow", "Assign Hen"],
            status: "Catalog needs \(minimum) slots.", changed: true)
    }

    private let times = [
        ["Route", "Departure", "Berths", "State"],
        ["Moor", "13:40", "4", "Open"], ["Sea", "09:10", "9", "Full"],
        ["Hill", "17:00", "6", "Open"], ["Grove", "14:45", "8", "Open"],
    ]
    private let reserve = ["Reserve Sea", "Reserve Grove", "Reserve Moor", "Reserve Hill"]

    func testEveryCriterionAppliesToOneRowAndOnlyRemainingActionsAreOffered() throws {
        let first = try XCTUnwrap(candidates(subscriptions()))
        XCTAssertEqual(Set(first.options), [21, 23])
        XCTAssertFalse(first.review)
        let next = try XCTUnwrap(candidates(subscriptions(["Nova", "Sage"])))
        XCTAssertEqual(next.options, [21])
        let complete = try XCTUnwrap(candidates(subscriptions(["Nova", "Sage", "Venus"])))
        XCTAssertTrue(complete.options.isEmpty)
        XCTAssertTrue(complete.review)
    }

    func testBoundAndStatusBeforeRankingNeverSubstituteAnOmittedControl() throws {
        let request = "Reserve the earliest open departure with at least 6 berths."
        XCTAssertEqual(candidates(query(request, times, reserve))?.options, [23])
        let blocked = try XCTUnwrap(candidates(query(request, times, reserve, omit: [23])))
        XCTAssertTrue(blocked.options.isEmpty)
        XCTAssertFalse(blocked.review)
        let time = "Reserve the latest departure before 16:00 excluding full routes."
        XCTAssertEqual(candidates(query(time, times, reserve))?.options, [23])
        var tied = times
        tied[3][1] = "14:45"
        XCTAssertEqual(candidates(query(request, tied, reserve))?.options, [])
    }

    func testStatusQuantitiesStayConditionalAndUseOnlyExistingRowAndControlReferences() throws {
        let view = capacity(15)
        let result = try XCTUnwrap(candidates(view))
        XCTAssertEqual(result.options.count, 4)
        XCTAssertTrue(result.hints.contains { $0.contains("row 4, button #23") })
        let elements = view.controls.map {
            Element(id: "hidden", role: $0.role, text: $0.text, bounds: $0.bounds)
        }
        let shown = try LocalInput.observation(elements, source: view.source, origin: view.origin)
        let prompt = try view.prompt(options: result.options, rowHints: result.hints)
        XCTAssertTrue(prompt.hasPrefix(shown))
        XCTAssertTrue(shown.contains("row 4 → #23"))
        XCTAssertFalse(prompt.contains("hidden"))
    }

    func testAmbiguityMissingGeometryOrExtraActionsUseNormalPlanner() {
        let request = "Reserve the earliest open departure with at least 6 berths."
        var duplicate = times
        duplicate[2][0] = duplicate[1][0]
        XCTAssertNil(candidates(query(request, duplicate, reserve)))
        XCTAssertNil(candidates(query(request, times, reserve + ["Confirm"])))
        XCTAssertNil(candidates(query("Compare open or full options", times, reserve)))
        XCTAssertNil(candidates(query("Reserve an option", times, reserve)))
        XCTAssertNil(candidates(query("Reserve one open departure", times, reserve)))
        XCTAssertNil(candidates(query("Reserve the two open departures", times, reserve)))
        XCTAssertNil(candidates(query("Do not reserve the latest open departure", times, reserve)))
        XCTAssertNil(candidates(query("Which is the earliest open departure?", times, reserve)))
        XCTAssertEqual(
            candidates(query("Reserve all open departures", times, reserve))?.options.count, 3)
        var cells = subscriptions().controls
        cells[3].bounds = nil
        XCTAssertNil(VisibleRowActions(cells))
    }

    #if ORBIT_APPLE_MODEL_TEST
        @MainActor func testAppleCitesTheCorrectRemainingActionsAndStops() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            var selected: Set<String> = ["Nova"]
            for _ in 0..<2 {
                let input = subscriptions(selected)
                let reply = try await OnDeviceModel.generate(input)
                let step = try XCTUnwrap(reply.step)
                XCTAssertEqual(step.verb, "click")
                guard [21, 23].contains(step.element) else { return XCTFail("Wrong option") }
                let label = input.controls[step.element - 1].text
                XCTAssertTrue(label.hasPrefix("Follow "))
                XCTAssertTrue(selected.insert(String(label.dropFirst(7))).inserted)
            }
            XCTAssertEqual(selected, ["Nova", "Sage", "Venus"])
            let result = try await OnDeviceModel.generate(subscriptions(selected))
            XCTAssertEqual(result.step?.verb, "finish")
        }

        @MainActor func testAppleComparesNumericAndTimeRequirements() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let timed = query(
                "Reserve the earliest open departure with at least 6 berths.", times, reserve)
            for (view, number) in [
                (capacity(15), 23), (capacity(9), 20), (capacity(17), 21), (timed, 23),
            ] {
                let result = try await OnDeviceModel.generate(view)
                XCTAssertEqual(result.step?.verb, "click", view.controls[0].text)
                XCTAssertEqual(result.step?.element, number, view.controls[0].text)
                XCTAssertGreaterThan(result.outputTokens, 0)
            }
        }
    #endif
}
