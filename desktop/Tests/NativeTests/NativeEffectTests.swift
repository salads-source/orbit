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

    func testReviewedPressCannotFollowAReusedButtonOrAChangedLabel() {
        let save = item("action", text: "Save draft")
        let before = NativeEffect.Control(element: save, enabled: true)
        XCTAssertTrue(before.matchesPress(before, liveText: save.text))
        XCTAssertFalse(before.matchesPress(before, liveText: "Send"))
        for changed in [
            item("action", text: "Send"), item("action", y: 10, text: save.text),
            item("others", text: save.text), item("action", text: save.text, role: kAXRowRole),
            item("action", text: save.text, sensitive: true),
        ] {
            XCTAssertFalse(
                before.matchesPress(.init(element: changed, enabled: true), liveText: save.text))
        }
    }

    func testReviewedPressRequiresTheSameEnabledAndSelectionState() {
        let flag = item("flag", role: kAXCheckBoxRole)
        let checked = NativeEffect.Control(element: flag, selected: true, enabled: true)
        let disabled = NativeEffect.Control(element: flag, selected: true, enabled: false)
        XCTAssertFalse(disabled.matchesPress(disabled, liveText: flag.text))
        for changed: NativeEffect.Control in [
            disabled, .init(element: flag, selected: true),
            .init(element: flag, selected: false, enabled: true),
            .init(element: flag, selected: true, expanded: true, enabled: true),
        ] {
            XCTAssertFalse(checked.matchesPress(changed, liveText: flag.text))
        }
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

    func testRecycledHandleMayChangeItsLabelButCannotChangeItsStableIdentity() {
        let old = NativeEffect.Control(element: item("ax_original"))
        let renamed = NativeEffect.Control(element: item("ax_original", text: "Updated"))
        let volatile = NativeEffect.Control(element: item("volatile_first"))
        XCTAssertTrue(old.changed(to: renamed))
        XCTAssertFalse(old.changed(to: .init(element: item("ax_other", text: "Updated"))))
        XCTAssertFalse(renamed.changed(to: volatile))
        XCTAssertFalse(volatile.changed(to: renamed))
        XCTAssertTrue(volatile.changed(to: .init(element: item("volatile_second", text: "Updated"))))
        XCTAssertFalse(
            NativeEffect.landed(old.element, at: item("ax_other", y: 100), destination: "50,105"))
    }

    func testLinkedOutputRequiresCurrentMembershipAndTheOriginalSource() {
        let source = item("ax_sender")
        let old = NativeEffect.Control(element: item("ax_output", role: kAXStaticTextRole))
        let new = NativeEffect.Control(
            element: item("ax_output", y: 65, text: "Posted", role: kAXStaticTextRole))
        XCTAssertTrue(
            old.linkedChange(to: new, source: source, currentSource: source, stillLinked: true))
        XCTAssertFalse(
            old.linkedChange(to: new, source: source, currentSource: source, stillLinked: false))
        XCTAssertFalse(
            old.linkedChange(to: old, source: source, currentSource: source, stillLinked: true))
        for other in [
            item("ax_other"), item("ax_sender", role: kAXCellRole),
            item("ax_sender", sensitive: true),
        ] {
            XCTAssertFalse(
                old.linkedChange(to: new, source: source, currentSource: other, stillLinked: true))
        }
    }

    func testLinkedOutputRejectsRecycledLabelsAndHiddenOrAmbiguousControls() {
        let source = item("ax_sender")
        let old = NativeEffect.Control(element: item("ax_output", role: kAXStaticTextRole))
        for replacement in [
            item("ax_other", text: "Posted", role: kAXStaticTextRole),
            item("ax_output", text: "Posted", role: kAXRowRole),
            item("ax_output", text: "Posted", role: kAXStaticTextRole, sensitive: true),
            Element(id: "ax_output", role: kAXStaticTextRole, text: "Posted"),
        ] {
            XCTAssertFalse(
                old.linkedChange(
                    to: .init(element: replacement), source: source, currentSource: source,
                    stillLinked: true))
        }
        let ambiguous = NativeEffect.Control(element: item("volatile_duplicate"))
        XCTAssertFalse(
            ambiguous.linkedChange(
                to: .init(element: item("volatile_duplicate", text: "Posted")),
                source: source, currentSource: source, stillLinked: true))
    }

    func testAnonymousOutputNeedsTheOriginalHandleAndBounds() {
        let source = item("ax_sender")
        let old = NativeEffect.Control(element: item("volatile_index", role: kAXStaticTextRole))
        let response = NativeEffect.Control(
            element: item("volatile_index", text: "Ready", role: kAXStaticTextRole))
        XCTAssertTrue(
            old.linkedChange(
                to: response, source: source, currentSource: source, stillLinked: true,
                sameAnonymousHandle: true))
        XCTAssertFalse(
            old.linkedChange(
                to: response, source: source, currentSource: source, stillLinked: true,
                sameAnonymousHandle: false))
        for new in [
            item("volatile_index", y: 25, text: "Ready", role: kAXStaticTextRole),
            item("volatile_reused", text: "Ready", role: kAXStaticTextRole),
        ] {
            XCTAssertFalse(
                old.linkedChange(
                    to: .init(element: new), source: source, currentSource: source,
                    stillLinked: true, sameAnonymousHandle: true))
        }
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
