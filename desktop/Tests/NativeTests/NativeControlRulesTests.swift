import Foundation
import OrbitCore
import XCTest

@testable import OrbitAccessibility

final class NativeControlRulesTests: XCTestCase {
    private let visible = Rect(x: 2, y: 10, width: 72, height: 18)

    private func matches(_ value: String?, _ rows: [Element], clipped: Bool = false) -> Bool {
        NativeControlRules.matchesSelection(
            id: "chosen", value: value, elements: rows,
            viewport: CGSize(width: 100, height: 70), clipped: clipped)
    }

    func testNativeSelectionRequiresExactTextAtSameVisibleID() {
        for role in ["AXRow", "AXCell"] {
            let blue = Element(id: "chosen", role: role, text: "Blue", bounds: visible)
            let red = Element(id: "chosen", role: role, text: "Red", bounds: visible)
            let other = Element(id: "other", role: role, text: "Blue", bounds: visible)
            XCTAssertTrue(matches("Blue", [blue]))
            XCTAssertFalse(matches("Red", [blue]))
            XCTAssertFalse(matches("Blue", [red, other]))
            XCTAssertFalse(matches("Blue", [blue, red]))
            XCTAssertFalse(matches("Blue", [blue, other]))
            XCTAssertFalse(matches("Blue", [blue], clipped: true))
            XCTAssertFalse(matches("blue", [blue]))
            XCTAssertFalse(matches("Blu", [blue]))
            XCTAssertFalse(matches(nil, [blue]))
        }
    }

    func testCannotSelectUnreviewableRows() {
        let outside = Rect(x: 0, y: 80, width: 60, height: 12)
        for row in [
            Element(id: "chosen", role: "AXButton", text: "Blue", bounds: visible),
            Element(id: "chosen", role: "AXRow", text: "Blue"),
            Element(id: "chosen", role: "AXCell", text: "Blue", bounds: outside),
            Element(id: "chosen", role: "AXRow", text: "Blue", bounds: visible, sensitive: true),
            Element(id: "chosen", role: "AXRow", text: " ", bounds: visible),
            Element(id: "chosen", role: "AXRow", text: "Blue\nRed", bounds: visible),
            Element(
                id: "chosen", role: "AXRow", text: String(repeating: "a", count: 161), bounds: visible),
        ] {
            XCTAssertFalse(matches(row.text, [row]))
        }
    }

    func testMissingTargetedScrollbarNeverFallsThroughToWindowOrPointer() throws {
        func otherBar() -> [String] {
            XCTFail("An explicit target must not consult other scrollbars.")
            return ["unrelated"]
        }
        for allow in [true, false] {
            XCTAssertThrowsError(
                try NativeControlRules.scrollbar(
                    targeted: true, linked: nil, inWindow: otherBar(), allowPointer: allow))
            XCTAssertEqual(
                try NativeControlRules.scrollbar(
                    targeted: true, linked: "linked", inWindow: otherBar(), allowPointer: allow),
                "linked")
        }
    }

    func testWindowScrollRequiresUniqueBarOrOptedInUntargetedPointer() throws {
        func choose(_ bars: [String], _ allow: Bool) throws -> String? {
            try NativeControlRules.scrollbar(
                targeted: false, linked: nil, inWindow: bars, allowPointer: allow)
        }
        XCTAssertEqual(try choose(["only"], false), "only")
        XCTAssertEqual(try choose(["only"], true), "only")
        XCTAssertThrowsError(try choose(["a", "b"], true))
        XCTAssertThrowsError(try choose([], false))
        XCTAssertNil(try choose([], true))
    }
}
