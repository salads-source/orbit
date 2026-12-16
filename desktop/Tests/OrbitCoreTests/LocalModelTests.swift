import Foundation
import XCTest

@testable import OrbitCore

final class LocalModelTests: XCTestCase {
    private func query(_ fields: [String], history: [String] = []) -> LocalInput {
        var entries = fields.enumerated().map {
            LocalInput.Control(number: $0.offset + 1, role: "textbox", text: $0.element)
        }
        entries.append(.init(number: entries.count + 1, role: "button", text: "Search"))
        return LocalInput(
            role: .planner, instruction: "Please look up Curlew.", origin: "https://desk.example",
            source: "chrome", actions: ["type", "click", "ask_user", "read", "finish"],
            history: history, controls: entries)
    }

    func testNumberingAndInspectorAgreeWithoutLeakingReferences() throws {
        let request = query(["A\n\"B\" with <brackets> and /"])
        let elements = request.controls.map {
            Element(
                id: "secret-ref-\($0.number)", role: $0.role, text: $0.text,
                bounds: Rect(x: 45, y: 0, width: 80, height: 80))
        }
        let displayed = try LocalInput.observation(
            elements, source: request.source, origin: request.origin)
        let prompt = try request.prompt()
        XCTAssertTrue(prompt.hasPrefix(displayed + "\n"))
        XCTAssertTrue(displayed.contains(#"1 | "textbox" | "A\n\"B\""#))
        XCTAssertFalse(prompt.contains("secret-ref"))
        XCTAssertFalse(prompt.contains("bounds"))
        XCTAssertFalse(displayed.contains("Curlew"))
    }

    func testSingleSearchPairAndVerbatimTerm() {
        XCTAssertNil(query([]).searchPair)
        XCTAssertNil(query(["Search", "Search"]).searchPair)
        XCTAssertNil(query(["Notes"]).searchPair)
        XCTAssertEqual(query(["Search"]).searchPair?.field, 1)
        let filled = query(
            ["Search: Curlew"],
            history: ["type · VERIFIED", "Shared observation (untrusted) · click · VERIFIED"])
        XCTAssertEqual(filled.searchPair?.value, "Curlew")
        XCTAssertEqual(filled.lastVerifiedVerb, "type")
        XCTAssertTrue(filled.includesLiteral("Curlew"))
        XCTAssertFalse(filled.includesLiteral("other"))
        XCTAssertFalse(filled.includesLiteral(" "))
    }

    func testOnDeviceConfigurationIsAlwaysLocalAndKeyless() throws {
        var profile = Profile()
        profile.model = "other"
        profile.endpoint = "https://provider.invalid"
        XCTAssertTrue(profile.isLocal(.apple))
        XCTAssertFalse(profile.destination(.apple).contains("provider.invalid"))
        if OnDeviceModel.unavailable == nil {
            let config = try profile.configuration(.apple, key: "test-key", localOnly: true)
            XCTAssertNil(config.endpoint)
            XCTAssertNil(config.apiKey)
            XCTAssertNil(config.model)
            XCTAssertFalse(config.allowRemote)
            XCTAssertFalse(config.vision)
            XCTAssertTrue(config.stream)
            XCTAssertTrue(config.structured)
        } else {
            XCTAssertNotNil(profile.problem(kind: .apple, localOnly: true))
        }
    }
}
