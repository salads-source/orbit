import ApplicationServices
import OrbitCore
import XCTest

@testable import OrbitAccessibility

final class NativeEffectTests: XCTestCase {
    private func item(
        _ id: String, y: Double = 0, text: String = "Item", role: String = kAXButtonRole,
        sensitive: Bool = false
    ) -> Element {
        Element(
            id: id, role: role, text: text, bounds: Rect(x: 15, y: y, width: 65, height: 15),
            sensitive: sensitive)
    }

    func testTargetEffectsExcludeWindowTitleAndGeometry() {
        let before = NativeEffect.Control(element: item("button"))
        let after = NativeEffect.Control(element: item("button", y: 60))
        XCTAssertFalse(before.changed(to: after))
        let window = NativeEffect.Control(element: item("window", role: kAXWindowRole))
        XCTAssertFalse(
            window.changed(to: .init(element: item("window", text: "Timer 12", role: kAXWindowRole))))
        XCTAssertFalse(
            before.changed(to: .init(element: item("button", text: "Changed", sensitive: true))))
        XCTAssertFalse(
            before.changed(to: .init(element: item("button", text: "Changed", role: kAXRowRole))))
        XCTAssertFalse(before.changed(to: .init(element: item("button"), enabled: false)))
        XCTAssertTrue(before.changed(to: .init(element: item("button", text: "Marked"))))
        let enabled = NativeEffect.Control(element: item("save"), enabled: true)
        XCTAssertTrue(enabled.changed(to: .init(element: item("save"), enabled: false)))
    }

    func testValueAndSelectionTransitionsAreExplicit() {
        let entry = item("level", role: kAXCheckBoxRole)
        let old = NativeEffect.Control(element: entry, selected: false, expanded: false)
        XCTAssertTrue(old.changed(to: .init(element: entry, selected: true)))
        XCTAssertTrue(old.changed(to: .init(element: entry, expanded: true)))
        XCTAssertFalse(old.changed(to: .init(element: entry)))
        let field = item("name", role: kAXTextFieldRole)
        let start = NativeEffect.Control(element: field, selection: CFRange(location: 1, length: 0))
        XCTAssertFalse(
            start.changed(to: .init(element: field, selection: CFRange(location: 1, length: 0))))
        XCTAssertTrue(
            start.changed(to: .init(element: field, selection: CFRange(location: 1, length: 2))))
    }

    func testButtonAndTickerAloneCannotVerifyScroll() {
        let old = [item("control", y: 40), item("ticker", y: 80, text: "12")]
        let ticker = item("ticker", y: 60, text: "13")
        XCTAssertFalse(NativeEffect.scrolled(old, to: [old[0], ticker], direction: "down"))
        XCTAssertFalse(
            NativeEffect.scrolled(old, to: [item("control", y: 20), ticker], direction: "down"))
        XCTAssertFalse(
            NativeEffect.scrolled(
                old, to: [item("control", y: 20), item("control", y: 20)], direction: "down"))
        let moved = [item("control", y: 20), item("ticker", y: 60, text: "12")]
        XCTAssertTrue(NativeEffect.scrolled(old, to: moved, direction: "down"))
        XCTAssertFalse(NativeEffect.scrolled(old, to: moved, direction: "up"))
        XCTAssertTrue(NativeEffect.scrolled(moved, to: old, direction: "up"))
    }

    func testScrollbarAndDragRequireCorrectDirectionOrDestination() {
        XCTAssertFalse(NativeEffect.progressed(from: .nan, to: 1, direction: "down"))
        XCTAssertFalse(NativeEffect.progressed(from: 10, to: 9, direction: "down"))
        XCTAssertFalse(NativeEffect.progressed(from: 0, to: 0, direction: "up"))
        XCTAssertTrue(NativeEffect.progressed(from: 3, to: 1, direction: "up"))
        let origin = item("folder", y: 15)
        XCTAssertTrue(NativeEffect.landed(origin, at: item("folder", y: 100), destination: "50,105"))
        XCTAssertFalse(NativeEffect.landed(origin, at: item("folder", y: 60), destination: "50,105"))
        XCTAssertFalse(NativeEffect.landed(origin, at: origin, destination: "30,19"))
        XCTAssertFalse(NativeEffect.landed(origin, at: item("folder", y: 100), destination: "nan,105"))
    }
}
