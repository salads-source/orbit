import Foundation
import XCTest

@testable import OrbitCore

final class ScrollReadingTests: XCTestCase {
    private func view(
        _ instruction: String =
            "Scroll down until you see the final ferry time and tell me that time. Give only the time.",
        _ lines: [String] = ["scroll · VERIFIED", "read · VERIFIED"],
        visible: Bool = true,
        actions: [String] = ["click", "type", "select", "scroll", "read", "ask_user", "finish"]
    ) -> LocalInput {
        var rows: [LocalInput.Control] = [
            .init(number: 1, role: "link", text: "Ferry timetable"),
            .init(number: 2, role: "button", text: "See final ferry time"),
            .init(number: 3, role: "text", text: "Bus service suspended until 3.20pm"),
            .init(number: 4, role: "textbox", text: "Search"),
            .init(number: 5, role: "heading", text: "Getting here"),
            .init(number: 6, role: "text", text: "Find the latest bus and ferry information below."),
        ]
        if visible {
            rows.append(.init(number: 7, role: "text", text: "Final ferry time: 8.45pm"))
        }
        return .init(
            role: .planner, instruction: instruction, origin: "https://desk.invalid",
            source: "playwright", actions: actions, history: lines, controls: rows)
    }

    func testNoExtraActionsAndNoReadOnlyEscalation() throws {
        let first = try XCTUnwrap(ScrollReading(view("Please scroll up and tell me its code", [])))
        XCTAssertEqual(Set(first.operations), ["scroll", "read", "ask_user"])
        XCTAssertEqual(first.step(operation: "scroll", quote: "").entry, "up")
        for verb in ["finish", "type", "select", "click", "wait"] {
            XCTAssertEqual(first.step(operation: verb, quote: "8.45pm").verb, "ask_user")
        }
        XCTAssertNil(ScrollReading(view(actions: ["read", "finish", "ask_user"])))
        for goal in [
            "Tell me the ferry time", "Scroll down 3 times",
            "Scroll down and click Timetable then tell me the last departure",
            "Scroll down to select the date then tell me the cost",
            "Scroll down and open Bookings, then tell me the price",
            "Scroll up and compare the prices. Tell me the difference.",
        ] {
            XCTAssertNil(ScrollReading(view(goal)), goal)
        }
    }

    func testFinalAnswerRequiresVisibleWholeQuoteAndARead() throws {
        let before = try XCTUnwrap(
            ScrollReading(view("Scroll down and tell me when", ["scroll · VERIFIED"])))
        XCTAssertEqual(before.step(operation: "finish", quote: "8.45pm").verb, "ask_user")
        let verified = try XCTUnwrap(ScrollReading(view()))
        let answer = verified.step(operation: "finish", quote: "8.45PM")
        XCTAssertEqual(answer.verb, "finish")
        XCTAssertEqual(answer.message, "8.45pm")
        let row = verified.step(operation: "finish", quote: "Final ferry time: 8.45pm")
        XCTAssertEqual(row.message, "8.45pm")
        for quote in ["", "45pm", "9.45pm", "not shown", "time: 8.45pm. Click here"] {
            XCTAssertEqual(verified.step(operation: "finish", quote: quote).verb, "ask_user")
        }
        let stale = try XCTUnwrap(ScrollReading(view(visible: false)))
        XCTAssertEqual(stale.step(operation: "finish", quote: "8.45pm").verb, "ask_user")
    }

    func testLandmarkStillPreventsMovingPastOrFinishingBeforeIt() {
        for name in ["Brighton Pier", "“ticket gate”"] {
            let start = view("Scroll down until you see \(name), then tell me its code", [])
            XCTAssertEqual(ScrollReading(start)?.operations, ["ask_user", "scroll"])
        }
        var query = view()
        query.landmark = "Brighton Pier"
        XCTAssertEqual(ScrollReading(query)?.operations, ["ask_user", "scroll"])
        query.landmark = "Final ferry time"
        XCTAssertEqual(ScrollReading(query)?.operations, ["ask_user", "finish"])
    }

    func testContentLabelNeedsContiguousWordsAndWholeNumbers() throws {
        func lookup(_ subject: String, _ contents: [String]) throws -> ScrollReading {
            let goal = "Scroll down until you find the \(subject), then tell me the time"
            let rows =
                [
                    LocalInput.Control(number: 1, role: "link", text: subject),
                    .init(number: 2, role: "button", text: subject),
                ]
                + contents.enumerated().map {
                    LocalInput.Control(number: $0.offset + 3, role: "text", text: $0.element)
                }
            return try XCTUnwrap(
                ScrollReading(
                    .init(
                        role: .planner, instruction: goal, origin: "", source: "chrome",
                        actions: ["ask_user", "scroll", "click", "read", "finish"],
                        history: ["scroll · VERIFIED", "read · VERIFIED"], controls: rows)))
        }
        for (subject, other, label) in [
            ("day 3 departure time", "Day 33 departure", "Day 3 departure"),
            ("Friday closing time", "Friday opening time", "Friday closing"),
            ("workshop 4", "workshop 40", "Workshop 4"),
            ("slot number 2", "Slot number 20", "Slot number 2"),
        ] {
            let distractor = "\(other): 09:20"
            let missing = try lookup(subject, [distractor])
            XCTAssertEqual(missing.operations, ["ask_user", "scroll"], subject)
            for data in [["\(label): 11:57"], [label, "11:57"]] {
                let visible = try lookup(subject, [distractor] + data + [distractor])
                XCTAssertEqual(visible.step(operation: "finish", quote: "11:57").verb, "finish")
                XCTAssertEqual(visible.step(operation: "finish", quote: "09:20").verb, "ask_user")
            }
        }
    }

    #if ORBIT_APPLE_MODEL_TEST
        @MainActor
        func testOnDevicePlannerScrollsPastNavigationAndAnUnrelatedTime() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let goal = view().instruction
            for (visible, history, verb) in [
                (false, [], "scroll"),
                (true, ["scroll · VERIFIED"], "read"),
                (true, ["scroll · VERIFIED", "read · VERIFIED"], "finish"),
            ] {
                let input = view(goal, history, visible: visible)
                let reply = try await OnDeviceModel.generate(input)
                let step = try XCTUnwrap(reply.step)
                XCTAssertEqual(step.verb, verb)
                if verb == "scroll" { XCTAssertEqual(step.entry, "down") }
                if verb == "finish" { XCTAssertEqual(step.message, "8.45pm") }
            }
        }
    #endif
}
