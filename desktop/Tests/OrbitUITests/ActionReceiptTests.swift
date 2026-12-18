import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class ActionReceiptTests: XCTestCase {
    private func task(
        _ sources: [String], provider: String = "openai", history: [String] = ["hidden-activity"]
    ) throws -> Agent {
        let steps = sources.enumerated().map { index, source in
            [
                "verb": "press", "proposed_by": source, "reviewed": index == 0,
                "outcome": index == 0 ? "VERIFIED" : "INCONCLUSIVE",
            ] as [String: Any]
        }
        let sample: [String: Any] = [
            "id": "hidden-id", "goal": "private-goal", "target": "hidden-site",
            "state": "COMPLETED", "mode": "autonomous", "provider": provider,
            "summary": "hidden-field-value", "created_at": 1, "updated_at": 2, "priority": 5,
            "history": history, "metrics": ["llm_calls": 17, "hidden-counter": 9],
            "preview": ["title": "hidden-image"], "decisions": steps,
        ]
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: sample))
    }

    func testInlineDecisionsRequireExactVerbAndOutcomeAlignment() throws {
        let history = ["press · VERIFIED · Details", "press · INCONCLUSIVE"]
        let sample = try task(["ordered_model", "command"], history: history)
        XCTAssertEqual(sample.activityRows.map(\.source), [.orderedModel, .command])
        XCTAssertEqual(sample.activityRows.map(\.event), history)
        for older in [
            ["press · VERIFIED"],
            ["click · VERIFIED", history[1]],
            [history[0], "press · VERIFIED"],
            ["press · VERIFIED extra", history[1]],
            [history[0], "Workflow changed", history[1]],
        ] {
            let row = try task(["model", "mock"], history: older)
            XCTAssertTrue(row.activityRows.allSatisfy { $0.source == nil })
            XCTAssertEqual(row.activityRows.map(\.event), older)
        }
        var previous = sample
        previous.decisions = nil
        XCTAssertTrue(previous.activityRows.allSatisfy { $0.source == nil })
    }

    func testControllerCountsComeFromActionsNotProviderOrUsage() throws {
        var attempt = try task(["model"] + Array(repeating: "cues", count: 9))
        attempt.cueWorkspace = true
        XCTAssertEqual(attempt.inspectorProvider, "Configured · OpenAI")
        let receipt = try XCTUnwrap(ActionReceipt(attempt))
        XCTAssertEqual(receipt.summary, "Model planner × 1  ·  Local visual tracking × 9")
        let replay = try task(["workflow", "workflow", "verifier"])
        XCTAssertEqual(replay.inspectorProvider, "Configured · OpenAI")
        XCTAssertEqual(
            ActionReceipt(replay)?.summary, "Saved workflow × 2  ·  Local verification × 1")
    }

    func testNoAttributionIsGuessedForEarlierBuilds() throws {
        var previous = try task([])
        XCTAssertNil(ActionReceipt(previous))
        previous.decisions = nil
        XCTAssertNil(ActionReceipt(previous))
        XCTAssertThrowsError(try task(["undocumented_source"]))
    }

    func testMixedSourcesSurviveClosedSchemaExportAndExcludePrivateData() throws {
        let original = try task(["command", "ordered_model", "model", "command"])
        let receipt = try XCTUnwrap(ActionReceipt(original))
        let data = try receipt.data()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["format_version", "steps", "limit", "scope"])
        let steps = try XCTUnwrap(json["steps"] as? [[String: Any]])
        XCTAssertEqual(steps.count, 4)
        for step in steps {
            XCTAssertEqual(Set(step.keys), ["verb", "outcome", "proposed_by", "reviewed"])
        }
        XCTAssertEqual(steps.compactMap { $0["reviewed"] as? Bool }, [true, false, false, false])
        XCTAssertEqual(steps[1]["proposed_by"] as? String, "ordered_model")
        XCTAssertEqual(steps[2]["outcome"] as? String, "INCONCLUSIVE")
        let text = String(decoding: data, as: UTF8.self)
        for restricted in ["hidden", "private", "openai", "llm_calls"] {
            XCTAssertFalse(text.contains(restricted))
        }
    }

    func testLatestFortyDoNotIncludeEarlierInputs() throws {
        let receipt = try XCTUnwrap(
            ActionReceipt(try task(["mock"] + Array(repeating: "apple", count: 40))))
        XCTAssertEqual(receipt.steps.count, 40)
        XCTAssertEqual(receipt.summary, "On-device planner × 40")
    }
}
