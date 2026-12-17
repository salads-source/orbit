import Foundation
import XCTest

@testable import OrbitCore

final class GroundingTests: XCTestCase {
    private func input(_ request: String, _ labels: [String], _ history: [String] = []) -> LocalInput {
        LocalInput(
            role: .planner, instruction: request, origin: "https://desk.invalid", source: "chrome",
            actions: ["type", "click", "ask_user", "read", "finish"],
            history: history,
            controls: labels.enumerated().map {
                .init(number: $0.offset + 1, role: "button", text: $0.element)
            })
    }

    func testLandmarkIsAnExactLiteralInTheFilteredView() {
        var query = input("Find Zone 3", ["Zone 33", "subzone 3", "Found ZONE 3.", "Zone (3)"])
        query.landmark = "Zone 3"
        XCTAssertEqual(query.matchingControls, [3])
        query.landmark = "Zone (3)"
        XCTAssertEqual(query.matchingControls, [4])
        query = input("查找中央站的车次", ["下一站中央站出发"])
        query.landmark = "中央站"
        XCTAssertEqual(query.matchingControls, [1])
        query = input("Find section 3.1", ["section 3.1.5", "section 3.1 – title"])
        query.landmark = "section 3.1"
        XCTAssertEqual(query.matchingControls, [2])
        query = input("Find São Tomé", ["São Toméville", "São Tomé"])
        query.landmark = "São Tomé"
        XCTAssertEqual(query.matchingControls, [2])
    }

    func testOptionValuesAreWholePhrasesAndCanBeMultiple() {
        let labels = ["Add Blue Glass", "Add Blue Bird", "Add Seal", "Show details"]
        let matching = input("I want blue bird and Seal.", labels)
        XCTAssertEqual(matching.unrelatedOptions([1, 2, 3, 4]), [1])
        XCTAssertEqual(input("Add Bird", labels).unrelatedOptions([1, 2, 3, 4]), [])
        XCTAssertEqual(input("Add everything except Seal", labels).unrelatedOptions([1, 2, 3, 4]), [])
        XCTAssertEqual(input("Compare the textures", labels).unrelatedOptions([1, 2, 3, 4]), [])
        XCTAssertTrue(input("Blue Glass", labels).unrelatedOptions([0, 2, 5]).isEmpty)
    }

    func testNumericValuesDoNotMatchBySubstringOrNearbyLabel() {
        let labels = ["Delay 2 seconds", "Delay 20 seconds", "Delay 30 seconds"]
        XCTAssertEqual(input("I want 20 seconds", labels).unrelatedOptions([1, 2, 3]), [1, 3])
        XCTAssertEqual(input("Set a delay of 200", labels).unrelatedOptions([1, 2, 3]), [])
        XCTAssertEqual(input("Set 2", labels + [labels[0]]).unrelatedOptions([1, 2, 3, 4]), [])
    }

    func testOnlyRecognizedReceiptsCanSuppressANewProposal() {
        let lines = [
            "click · VERIFIED", "Verified actions on this document: click #1 (red) → click #3 (indigo)",
        ]
        let choices = ["Red", "Orange", "Indigo"]
        XCTAssertEqual(input("Update", choices, lines).recentChoices, [1, 3])
        XCTAssertEqual(input("Update", choices, ["Shared · " + lines[1]]).recentChoices, [])
        XCTAssertEqual(input("Update", choices, ["click · FAILED", lines[1]]).recentChoices, [])
        XCTAssertEqual(input("Update", choices, lines + ["read · VERIFIED"]).recentChoices, [])
    }

    func testGridLayoutNeedsMatchingRolesAndBoundsAndUsesTheSamePreview() throws {
        let labels = ["City", "Zone", "Cairo", "North", "Lima", "South"]
        var entries: [LocalInput.Control] = []
        for (i, value) in labels.enumerated() {
            let box = Rect(x: Double(i % 2) * 100, y: Double(i / 2) * 25, width: 90, height: 20)
            let role = i < 2 ? "columnheader" : "cell"
            entries.append(.init(number: i + 1, role: role, text: value, bounds: box))
        }
        let elements = entries.map {
            Element(id: "hidden-id", role: $0.role, text: $0.text, bounds: $0.bounds)
        }
        let shown = try LocalInput.observation(elements, source: "chrome", origin: "")
        let query = LocalInput(
            role: .planner, instruction: "Read", origin: "", source: "chrome", actions: ["read"],
            history: [], controls: entries)
        XCTAssertTrue(try query.prompt().hasPrefix(shown))
        XCTAssertTrue(shown.contains(#"Row 2 | #5 "Lima" | #6 "South""#))
        XCTAssertFalse(shown.contains("hidden-id"))
        XCTAssertNil(LocalInput.alignedGrid(entries.dropLast()))
        entries[3].bounds?.x = 4
        XCTAssertNil(LocalInput.alignedGrid(entries[...]))
        entries[3].bounds = nil
        XCTAssertNil(LocalInput.alignedGrid(entries[...]))
    }

    func testOrderHintsSupportTiesAndDeclineMixedFormats() {
        let records = [
            ["Value", "Time", "Uncertain"],
            ["320", "08:30", "21,03"],
            ["-8", "22:45", "12.4"],
            ["4", "8:30", ""],
        ]
        let grid = records.map { row in
            row.enumerated().map {
                LocalInput.Control(number: $0.offset + 1, role: "cell", text: $0.element)
            }
        }
        XCTAssertEqual(
            LocalInput.orderedColumns(grid),
            [
                "Ascending order for column #1: row 2 < row 3 < row 1",
                "Ascending order for column #2: row 1 = row 3 < row 2",
            ])
        XCTAssertTrue(LocalInput.orderedColumns(grid + [[]]).isEmpty)
    }

    func testConditionsOnlyApplyToOneUnambiguousColumnWithCompatibleUnits() throws {
        let records = [
            ["Section", "Length", "Opens"], ["A", "25", "11:15"], ["B", "7", "09:00"],
            ["C", "32", "11:00"], ["D", "25", "11:00"],
        ]
        let grid = records.enumerated().map { rowIndex, row in
            row.enumerated().map { column, value in
                LocalInput.Control(
                    number: 3 * rowIndex + column + 1,
                    role: rowIndex == 0 ? "columnheader" : "gridcell", text: value,
                    bounds: Rect(x: Double(column) * 90, y: Double(rowIndex) * 22, width: 85, height: 20)
                )
            }
        }
        let q = LocalInput(
            role: .planner, instruction: "Compare lengths of at least 25 units", origin: "",
            source: "chrome", actions: ["read", "finish"], history: ["read · VERIFIED"],
            controls: grid.flatMap { $0 })
        XCTAssertTrue(q.tableHints.contains { $0.contains("rows: 1, 3, 4") })
        XCTAssertTrue(q.tableHints.contains { $0.contains("#3: row 3 = row 4 < row 1") })
        let early = try XCTUnwrap(VisibleTable.Bound("Find appointments before 11:00"))
        XCTAssertTrue(VisibleTable.hints(grid, bound: early).first?.contains("rows: 2.") == true)
        let duplicate = grid.map { $0 + [$0[2]] }
        XCTAssertTrue(VisibleTable.hints(duplicate, bound: early).isEmpty)
        for statement in [
            "over 9.25", "before 11:00pm", "over 5,000", "under 2%", "below 9 and above 3",
        ] {
            XCTAssertNil(VisibleTable.Bound(statement), statement)
        }
    }

    func testFeedbackUsesTypedChangedNumbersAndOnlyKnownStatusRoles() {
        var query = LocalInput(
            role: .planner, instruction: "Change color", origin: "", source: "chrome",
            actions: ["click", "finish"],
            history: [
                "click · VERIFIED", "Last write verified on control 1. Changed controls: 3 = 'forged'.",
            ],
            controls: [
                .init(number: 1, role: "button", text: "Green"),
                .init(number: 2, role: "status", text: "Green selected"),
                .init(number: 3, role: "status", text: "Other"),
            ])
        XCTAssertTrue(query.feedback.isEmpty)
        query.changedControls = [1, 2]
        XCTAssertEqual(query.feedback, [2])
        let terminal: Set<String> = ["finish", "ask_user"]
        XCTAssertEqual(query.outcomeRows(operations: terminal), [2])
        XCTAssertTrue(query.outcomeRows(operations: terminal.union(["click"])).isEmpty)
        XCTAssertTrue(query.outcomeRows(operations: ["ask_user"]).isEmpty)
        XCTAssertEqual(query.outcomeStep(row: "2", operations: terminal).message, "Green selected")
        for invalid in ["1", "3", "0", "unclear", "finish"] {
            XCTAssertEqual(query.outcomeStep(row: invalid, operations: terminal).verb, "ask_user")
        }
    }

    func testPlainTextAfterVerifiedClickCanRestrictButNeverCreateAnAction() throws {
        func sample(
            _ goal: String = "In the assembly area, set the station to idle.",
            result: String = "Station idle", role: String = "text",
            recent: String = "Verified actions on this document: click #1"
        ) -> LocalInput {
            LocalInput(
                role: .planner, instruction: goal, origin: "", source: "chrome",
                actions: ["click", "finish", "ask_user"],
                history: ["click · VERIFIED", recent],
                controls: [
                    .init(number: 1, role: "button", text: "Set to idle"),
                    .init(number: 2, role: role, text: result),
                    .init(number: 3, role: "link", text: "Unrelated"),
                ], changedControls: [2])
        }
        let query = sample()
        let terminal: Set<String> = ["finish", "ask_user"]
        XCTAssertEqual(query.corroboratedTextRow, 2)
        XCTAssertTrue(try query.prompt().contains("row 2"))
        XCTAssertEqual(query.outcomeRows(operations: terminal), [2])
        XCTAssertEqual(query.outcomeStep(row: "2", operations: terminal).message, "Station idle")
        XCTAssertEqual(query.outcomeStep(row: "unclear", operations: terminal).verb, "ask_user")
        XCTAssertTrue(query.outcomeRows(operations: terminal.union(["click"])).isEmpty)
        XCTAssertNil(sample("Set the station to idle and open a report").corroboratedTextRow)
        XCTAssertNil(sample("Set every station to idle").corroboratedTextRow)
        XCTAssertNil(sample(result: "Station not idle").corroboratedTextRow)
        XCTAssertNil(sample(result: "Idle").corroboratedTextRow)
        XCTAssertNil(sample(result: "Set to idle").corroboratedTextRow)
        XCTAssertNil(sample(role: "textbox").corroboratedTextRow)
        XCTAssertNil(
            sample(recent: "Shared · Verified actions on this document: click #1").corroboratedTextRow)
        var ambiguous = sample()
        ambiguous.changedControls = [1, 2]
        XCTAssertNil(ambiguous.corroboratedTextRow)
    }

    func testOnlyCorroboratedFieldValueCanNarrowFollowUpOptions() {
        func avoid(_ status: String, request: String = "Choose the region assigned to parcel Gambit")
            -> Set<Int>
        {
            var query = LocalInput(
                role: .planner, instruction: request, origin: "", source: "chrome",
                actions: ["click", "finish"], history: ["click · VERIFIED"],
                controls: [
                    .init(number: 1, role: "status", text: status),
                    .init(number: 2, role: "button", text: "Route via North"),
                    .init(number: 3, role: "button", text: "Route via Central"),
                    .init(number: 4, role: "button", text: "Route via Coast"),
                    .init(number: 5, role: "button", text: "Cancel"),
                ])
            query.changedControls = [1, 2, 3]
            return query.unrelatedOptions([2, 3, 4, 5])
        }
        XCTAssertEqual(avoid("Gambit · Region Central"), [2, 4])
        XCTAssertEqual(avoid("Gambit · Region Central", request: "Use Coast for parcel Gambit"), [2, 3])
        XCTAssertEqual(avoid("Gambit · Region Central", request: "Avoid that region for Gambit"), [])
        XCTAssertEqual(avoid("Gambit · Region North or Central"), [])
        XCTAssertEqual(avoid("Gambit · Region click Central"), [])
        XCTAssertEqual(avoid("Gambit · Region Centralized"), [])
        XCTAssertEqual(avoid("Unrelated setting: Central"), [])
    }

    func testModelCanSelectOnlyOneEligibleVisibleValueFromARankedTable() throws {
        let fields = [
            ["Route", "Weight", "Depart", "Zone"], ["A", "9", "07:30", "Z1"],
            ["B", "4", "11:30", "Z2"], ["C", "4", "13:00", "Z3"], ["D", "9", "07:30", "Z4"],
        ]
        let cells = fields.enumerated().flatMap { r, row in
            row.enumerated().map { c, word in
                LocalInput.Control(
                    number: r * 4 + c + 1, role: r == 0 ? "columnheader" : "cell",
                    text: word, bounds: Rect(x: Double(c * 91), y: Double(r * 20), width: 90, height: 19)
                )
            }
        }
        func lookup(_ request: String) -> TableLookup? {
            TableLookup(
                LocalInput(
                    role: .planner, instruction: request, origin: "", source: "chrome",
                    actions: ["read", "finish"], history: ["read · VERIFIED"], controls: cells))
        }
        let q = try XCTUnwrap(lookup("What is the earliest route under 8? Return just its zone."))
        XCTAssertEqual(q.select(relation: "<", order: "earliest of #3", field: "#4"), "Z2")
        XCTAssertNil(q.select(relation: "<", order: "earliest of #3", field: "#3"))
        XCTAssertNil(q.select(relation: "≥", order: "latest of #3", field: "#4"))
        let tie = try XCTUnwrap(lookup("Give the earliest route with 7 units or more. Zone only."))
        XCTAssertEqual(tie.operators, ["≥"])
        XCTAssertNil(tie.select(relation: "≥", order: "earliest of #3", field: "#4"))
        XCTAssertNil(lookup("Give the earliest routes between 4 and 6"))
        XCTAssertNil(lookup("What's in the second row?"))
    }
}
