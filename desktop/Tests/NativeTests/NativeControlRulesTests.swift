import Foundation
import OrbitCore
import XCTest

@testable import OrbitAccessibility

final class NativeControlRulesTests: XCTestCase {
    private let visible = Rect(x: 2, y: 10, width: 72, height: 18)

    func testDisabledOrLostEnabledStateCannotPermitWrites() {
        for value: Bool? in [nil, false, true] {
            XCTAssertFalse(NativeControlRules.permitsWrite(observed: false, live: value))
            XCTAssertFalse(NativeControlRules.permitsWrite(observed: value, live: false))
        }
        XCTAssertFalse(NativeControlRules.permitsWrite(observed: true, live: nil))
        XCTAssertTrue(NativeControlRules.permitsWrite(observed: true, live: true))
        XCTAssertTrue(NativeControlRules.permitsWrite(observed: nil, live: nil))
    }

    func testWindowStateWireOmitsUnknownAndProtectedAttributes() throws {
        let hidden = Element(
            id: "hidden", role: "AXTextField", text: "", sensitive: true,
            enabled: true, selected: false, expanded: true, focused: true)
        let visible = Element(
            id: "edit", role: "AXTextField", text: "Query", enabled: false, focused: false)
        let data = try Wire.encode([hidden, visible])
        let rows = try Wire.decode([[String: JSONValue]].self, data)
        XCTAssertEqual(Set(rows[0].keys), ["id", "role", "text", "sensitive"])
        XCTAssertEqual(Set(rows[1].keys), ["id", "role", "text", "sensitive", "enabled", "focused"])
        XCTAssertEqual(try Wire.decode([Element].self, data), [hidden, visible])
        let unknown = Element(id: "edit", role: "AXTextField", text: "Query")
        XCTAssertNotEqual(
            try NativeIdentity.fingerprint([unknown]), try NativeIdentity.fingerprint([visible]))
    }

    private func field(
        _ value: String?, _ role: String = "AXTextField", sensitive: Bool = false,
        clipped: Bool = false
    ) -> NativeEdit? {
        NativeEdit(role: role, sensitive: sensitive, value: value, clipped: clipped)
    }

    func testEditRequiresTheRequestedChangeToTheExistingValue() throws {
        for role in ["AXTextField", "AXTextArea"] {
            let before = try XCTUnwrap(field("", role))
            // Both of these states can be presented to a planner as “Search”.
            let after = try XCTUnwrap(field("Search", role))
            XCTAssertNotEqual(before.revision, after.revision)
            XCTAssertTrue(before.canReplace(with: "Search"))
            XCTAssertTrue(before.verifies("Search", after: after))
            XCTAssertFalse(after.canReplace(with: "Search"))
            XCTAssertFalse(after.verifies("Search", after: after))
            XCTAssertFalse(before.verifies("Search", after: nil))
            XCTAssertFalse(before.verifies("Search", after: field("Searches", role)))
            XCTAssertFalse(before.verifies("Search", after: field("search", role)))
            XCTAssertFalse(before.verifies("Search", after: field("Search", role, sensitive: true)))
        }
    }

    func testEditRequiresAReadableUnclippedOriginal() throws {
        XCTAssertNil(field(nil))
        XCTAssertNil(field("value", sensitive: true))
        XCTAssertNil(field("value", "AXButton"))
        XCTAssertNil(field(String(repeating: "x", count: 16385)))
        let prior = try XCTUnwrap(field("sample", clipped: true))
        XCTAssertFalse(prior.canReplace(with: "another"))
        XCTAssertFalse(prior.verifies("another", after: field("another")))
        let full = String(repeating: "x", count: NativeEdit.valueLimit)
        let first = try XCTUnwrap(field(full))
        let longer = try XCTUnwrap(field(full + "y"))
        XCTAssertTrue(first.canReplace(with: "shorter"))
        XCTAssertFalse(longer.canReplace(with: "shorter"))
        XCTAssertNotEqual(first.revision, longer.revision)
        XCTAssertTrue(first.verifies(full + "y", after: longer))
        XCTAssertFalse(first.verifies(full + "z", after: longer))
        XCTAssertFalse(first.canReplace(with: String(repeating: "y", count: 16385)))
    }

    func testManualChangeDuringOrAfterFieldTraversalInvalidatesTheReceipt() throws {
        let original = try XCTUnwrap(field("original"))
        let applied = try XCTUnwrap(field("requested"))
        let newer = try XCTUnwrap(field("typed by someone else"))
        XCTAssertTrue(original.verifies("requested", after: applied))
        XCTAssertTrue(applied.stillMatches(snapshot: applied, live: applied))
        XCTAssertFalse(applied.stillMatches(snapshot: applied, live: newer))
        XCTAssertFalse(applied.stillMatches(snapshot: newer, live: applied))
        XCTAssertFalse(applied.stillMatches(snapshot: newer, live: newer))
        XCTAssertFalse(applied.stillMatches(snapshot: nil, live: applied))
        XCTAssertFalse(applied.stillMatches(snapshot: applied, live: nil))
    }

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
