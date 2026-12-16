import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

final class LibraryTests: XCTestCase {
    func testFileParametersIncludeOnlyRelevantValues() throws {
        let expected: [FileOperation: Set<String>] = [
            .create: ["destination", "text"], .move: ["source", "destination"],
            .edit: ["source", "text"], .trash: ["source"],
        ]
        for (operation, fields) in expected {
            let request = FileRequest(
                folder: "/tmp/synthetic", task: "532c9226-d14a-408c-abfb-c60bca93b2b9",
                operation: operation, source: "draft.txt", destination: "approved.txt", text: "sample")
            let payload = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Wire.encode(request)) as? [String: Any])
            XCTAssertEqual(Set(payload.keys), fields.union(["folder", "task_id", "operation"]))
        }
    }

    func testWorkflowWireParameters() throws {
        var start = Start(goal: "Replay", mode: .autonomous)
        start.verifyText = "Results for Aster"
        let selection = PlayWorkflow(
            workflowId: "one", request: start, arguments: ["input_1": "Aster"],
            startAt: 135_612_540.0, whenVisible: "Ready")
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Wire.encode(selection)) as? [String: Any])
        XCTAssertEqual(payload["start_at"] as? Double, 135_612_540.0)
        XCTAssertEqual(payload["when_visible"] as? String, "Ready")
        XCTAssertEqual(payload["repair"] as? Bool, false)
        let request = try XCTUnwrap(payload["request"] as? [String: Any])
        XCTAssertEqual(request["verify_text"] as? String, "Results for Aster")
        XCTAssertEqual((request["provider"] as? [String: Any])?["kind"] as? String, "mock")
    }

    func testWorkflowRecoveryRequiresAnExplicitLocalGoal() throws {
        var playback = PlayWorkflow(
            workflowId: "one", request: Start(goal: "Scroll down"), arguments: [:])
        XCTAssertThrowsError(try playback.withRecovery("Read", using: .mock))
        playback.request.mode = .background
        playback.request.policy.shareImage = true
        playback.request.decision = Provider(kind: .compatible, allowRemote: true)
        XCTAssertThrowsError(try playback.withRecovery("  ", using: .mock))
        XCTAssertThrowsError(try playback.withRecovery("Read", using: .openai))
        XCTAssertFalse(playback.repair)
        try playback.withRecovery(" Read the page ", using: .mock)
        XCTAssertEqual(playback.request.goal, "Read the page")
        XCTAssertTrue(playback.repair)
        XCTAssertFalse(playback.request.policy.shareImage)
        XCTAssertNil(playback.request.decision)
    }

    func testRecordingInputIsBounded() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data(repeating: 32, count: 65_537).write(to: temporary)
        XCTAssertThrowsError(try RecordedBrowserSteps.load(temporary))
        let content = """
            {"version":1,"origin":"https://fixture.invalid","steps":[{"id":"e_1","role":"button","action":"click","bounds":{"x":0.2,"y":0.1,"width":0.2,"height":0.05}}]}
            """
        try Data(content.utf8).write(to: temporary)
        XCTAssertEqual(try RecordedBrowserSteps.load(temporary).steps.count, 1)
        try Data(content.replacingOccurrences(of: "click", with: "run").utf8).write(to: temporary)
        XCTAssertThrowsError(try RecordedBrowserSteps.load(temporary))
    }
}
