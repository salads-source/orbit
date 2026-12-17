import Foundation
import OrbitCore
import XCTest

final class ContractsTests: XCTestCase {
    func testDecisionSourcesAreLocalMetadataOnly() throws {
        let message = """
            {"tasks":[{"id":"a","goal":"Example","state":"WAITING_FOR_USER","mode":"background",
            "target":"chrome:b","provider":"openai","summary":"Review","created_at":1,"updated_at":2,
            "priority":5,"history":[],"metrics":{},
            "decisions":[{"verb":"read","outcome":"VERIFIED","proposed_by":"startup","reviewed":false},
            {"verb":"click","outcome":"INCONCLUSIVE","proposed_by":"ordered_model","reviewed":true}],
            "confirmation":{"nonce":"n","verb":"type","expires_at":1000,"description":"Field","proposed_by":"model"}}],
            "bindings":[],"browser_connected":true,"stopped":false,"max_concurrency":2}
            """
        let snapshot = try Wire.decode(Snapshot.self, Data(message.utf8))
        let task = try XCTUnwrap(snapshot.tasks.first)
        let steps = try XCTUnwrap(task.decisions)
        XCTAssertEqual(steps.map(\.proposedBy), [.startup, .orderedModel])
        XCTAssertEqual(steps.map(\.reviewed), [false, true])
        XCTAssertEqual(steps.last?.outcome, .inconclusive)
        XCTAssertEqual(task.confirmation?.proposedBy, .model)
    }

    func testLocalDefaults() throws {
        let encoded = try Wire.encode(Start(goal: "Search for Orbit"))
        let obj = try JSONDecoder().decode(JSONValue.self, from: encoded)
        XCTAssertEqual(obj["mode"], .string("dry_run"))
        XCTAssertEqual(obj["target"], .string("demo"))
        XCTAssertEqual(obj["policy"]?["share_image"], .bool(false))
        XCTAssertEqual(obj["provider"]?["kind"], .string("mock"))
        XCTAssertEqual(obj["provider"]?["allow_remote"], .bool(false))
        XCTAssertNil(obj["provider"]?["api_key"])
        XCTAssertEqual(obj["ttl_seconds"], .int(600))
    }

    func testSnapshotRetainsPreviewIncludingWireKeys() throws {
        let message = """
            {"tasks":[{"id":"a","goal":"Example","state":"PAUSED","mode":"background",
            "target":"chrome:b","provider":"mock","summary":"Paused","created_at":1.5,"updated_at":2,
            "priority":5,"history":["Start"],"metrics":{"retries":0},"confirmation":null,
            "preview":{"observation_id":"123","elements":[{"id":"hidden","text":"[redacted]"}]}}],
            "bindings":[{"id":"b","origin":"https://example.test","tab_id":1,"window_id":2}],
            "browser_connected":true,"stopped":false,"max_concurrency":2}
            """
        let snapshot = try Wire.decode(Snapshot.self, Data(message.utf8))
        let task = try XCTUnwrap(snapshot.tasks.first)
        XCTAssertEqual(snapshot.bindings.first?.target, task.target)
        XCTAssertEqual(task.state, .paused)
        XCTAssertNil(task.decisions)
        XCTAssertFalse(task.active)
        XCTAssertEqual(task.preview?["observation_id"], .string("123"))
        XCTAssertEqual(task.metrics["retries"], .int(0))
    }

    func testUnknownNativeCommandFailsDecoding() throws {
        let message = """
            {"request_id":"r","task_id":"a","target":"native:org.orbit.fixture","operation":"execute",
            "action":{"action":"arbitrary","observation_id":"o","expected_result":"invalid"}}
            """
        XCTAssertThrowsError(try Wire.decode(NativeRequest.self, Data(message.utf8)))
        let valid = message.replacingOccurrences(of: "arbitrary", with: "double_click")
        XCTAssertEqual(
            try Wire.decode(NativeRequest.self, Data(valid.utf8)).action?.action, .doubleClick)
    }

    func testCoordinateValidation() {
        XCTAssertTrue(Rect(x: 1, y: 2, width: 1, height: 4).valid)
        XCTAssertFalse(Rect(x: 1, y: .nan, width: 1, height: 4).valid)
        XCTAssertFalse(Rect(x: 1, y: 2, width: -1, height: 4).valid)
    }
}
