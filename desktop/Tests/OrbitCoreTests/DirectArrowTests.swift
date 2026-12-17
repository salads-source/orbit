import Foundation
import OrbitCore
import XCTest

final class DirectArrowTests: XCTestCase {
    func testSingleWholeCommandOnly() {
        for direction in ["left", "right", "up", "down"] {
            for command in [direction, "arrow \(direction)", "\(direction) arrow"] {
                for prefix in ["", "press ", "move "] {
                    XCTAssertTrue(DirectArrow.recognizes(prefix + command))
                    XCTAssertTrue(DirectArrow.recognizes("  \t" + prefix + command.uppercased() + "!\n"))
                }
            }
        }
        XCTAssertTrue(DirectArrow.recognizes("Press   arrow \tRight."))
        XCTAssertTrue(DirectArrow.recognizes(String(repeating: " ", count: 60) + "left"))
        for input in [
            "", "\n", "arrow", "move", "turn left", "Press ArrowLeft", "move left twice",
            "left then right", "go right", "right?", "press arrow right arrow",
            "please move up", "down! now", "left!!", "LEFT .", "left,right", "RIGHT\nUP",
            "MOVE ℓeft", "←", "arrow 3", "tap down", "the left", "don't press up",
            "up\u{200b}", "left\u{0000}", String(repeating: " ", count: 61) + "left",
        ] {
            XCTAssertFalse(DirectArrow.recognizes(input), input)
        }
    }

    func testOnlyTheExactUserTurnReachesTheWire() throws {
        let phrase = "Press  arrow Left!"
        let turn = try XCTUnwrap(DirectArrow(id: "agent", goal: phrase, readyAt: 1760000001.125))
        XCTAssertEqual(
            try Wire.decode(JSONValue.self, Wire.encode(turn)),
            .object([
                "id": .string("agent"), "goal": .string(phrase), "direct_arrow": .bool(true),
                "ready_at": .number(1760000001.125),
            ]))
        XCTAssertNil(DirectArrow(id: "", goal: "left", readyAt: 120))
        XCTAssertNil(DirectArrow(id: "a", goal: "press left or up", readyAt: 120))
        for stamp in [0, -1, Double.infinity, Double.nan] {
            XCTAssertNil(DirectArrow(id: "a", goal: "left", readyAt: stamp))
        }
    }
}
