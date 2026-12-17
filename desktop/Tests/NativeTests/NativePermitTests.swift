import Foundation
import InteractionSupport
import OrbitCore
import XCTest

/// Pure review checks. No application, model or credential access.
final class NativePermitTests: XCTestCase {
    private let nonce = String(repeating: "a", count: 48)
    private let observation = String(repeating: "b", count: 32)
    private let fingerprint = String(repeating: "c", count: 64)
    private let type = "Type “Lilac431” → native:org.orbit.fixture · textbox “Search” (fixture-search)"
    private let click = "Click → native:org.orbit.fixture · button “Run search” (fixture-submit)"

    private func permit(
        _ description: String, verb: Action.Verb = .type,
        expires: Double = Date().timeIntervalSince1970 + 90,
        expected: Action.Verb = .type
    ) -> FixtureChannel.Permit? {
        FixtureChannel.Permit(
            review: .init(nonce: nonce, description: description, verb: verb, expiresAt: expires),
            observation: observation, fingerprint: fingerprint, term: "Lilac431", expected: expected)
    }

    func testExactDescriptionAndOrder() {
        XCTAssertNotNil(permit(type))
        XCTAssertNotNil(permit(click, verb: .click, expected: .click))
        XCTAssertNil(permit(click, verb: .click))
        XCTAssertNil(permit(type, verb: .click))
        XCTAssertNil(permit(type, expires: 1))
        XCTAssertNil(permit(type + " and click"))
        XCTAssertNil(permit(type.replacingOccurrences(of: "431", with: "4311")))
        XCTAssertNil(permit(type.replacingOccurrences(of: "textbox", with: "text")))
        XCTAssertNil(permit(type.replacingOccurrences(of: "fixture-search", with: "fixture-submit")))
        XCTAssertNil(permit(click + " ", verb: .click, expected: .click))
    }

    private func request(
        typing: Bool = true, edits: [String: Any] = [:], command: [String: Any] = [:]
    ) throws -> NativeRequest {
        var action: [String: Any] = [
            "action": typing ? "type" : "click",
            "target": ["type": "element", "id": typing ? "fixture-search" : "fixture-submit"],
            "observation_id": observation,
            "expected_result": "Synthetic step",
        ]
        if typing { action["value"] = "Lilac431" }
        action.merge(command) { _, new in new }
        var message: [String: Any] = [
            "operation": "execute", "task_id": "local", "request_id": "request", "mode": "background",
            "target": FixtureChannel.target, "generation": 1,
            "fingerprint": fingerprint, "approval_nonce": nonce, "action": action,
        ]
        message.merge(edits) { _, new in new }
        return try Wire.decode(NativeRequest.self, JSONSerialization.data(withJSONObject: message))
    }

    func testExactObservationFingerprintAndOperation() throws {
        let typing = try XCTUnwrap(permit(type))
        let button = try XCTUnwrap(permit(click, verb: .click, expected: .click))
        XCTAssertTrue(typing.accepts(try request()))
        XCTAssertTrue(button.accepts(try request(typing: false)))
        XCTAssertFalse(typing.accepts(try request(typing: false)))
        XCTAssertFalse(button.accepts(try request(typing: false, command: ["value": "extra"])))
        let substitutions: [[String: Any]] = [
            ["target": "native:org.other"], ["mode": "companion"], ["operation": "observe"],
            ["generation": 2], ["fingerprint": String(repeating: "d", count: 64)],
            ["approval_nonce": String(repeating: "d", count: 48)],
        ]
        for fields in substitutions {
            XCTAssertFalse(typing.accepts(try request(edits: fields)))
        }
        let changed: [[String: Any]] = [
            ["action": "press"], ["observation_id": String(repeating: "d", count: 32)],
            ["value": "Lilac432"], ["target": ["type": "element", "id": "fixture-submit"]],
            ["target": ["type": "element", "id": "fixture-search", "x": 2, "y": 3]],
        ]
        for fields in changed {
            XCTAssertFalse(typing.accepts(try request(command: fields)))
        }
    }
}
