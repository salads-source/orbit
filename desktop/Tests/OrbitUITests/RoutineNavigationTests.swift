import Foundation
import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitIPC
@testable import OrbitUI

@MainActor final class RoutineNavigationTests: XCTestCase {
    private func proposal(
        nonce: String = "first", id: String = "one", target: String = "web",
        mode: String = "autonomous", verb: String = "click", repeats: Int? = 12
    ) throws -> Agent {
        var review: [String: Any] = [
            "verb": verb, "nonce": nonce, "expires_at": 4_000_000_000,
            "description":
                verb == "type"
                ? "Type “Orchid” → native:example.editor · AXTextField “Search: Old query” (ax_abcdefghijklmnop)"
                : "Click → web · https://fixture.test · button “Next page” (e_0123456789abcdef0123456789abcdef)"
                ,
        ]
        review["routine_navigation"] = repeats
        let now = Date().timeIntervalSince1970
        let values: [String: Any] = [
            "id": id, "target": target, "mode": mode,
            "goal": verb == "type"
                ? "Replace the search text with Orchid" : "Find the last entry in the atlas",
            "provider": "mock", "state": "WAITING_FOR_USER", "summary": "Review this exact action.",
            "created_at": now - 10, "updated_at": now, "priority": 5, "history": [], "metrics": [:],
            "confirmation": review,
        ]
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: values))
    }

    func testRepeatChoiceStartsOffAndCannotFollowAReplacementReview() throws {
        var choice = RoutineNavigationChoice()
        let offer = try XCTUnwrap(RoutineNavigationChoice.Offer(proposal()))
        XCTAssertFalse(choice.enabled(for: offer))
        choice.choose(offer, enabled: true)
        XCTAssertTrue(choice.enabled(for: offer))
        XCTAssertFalse(choice.enabled(for: nil))
        for task in try [
            proposal(nonce: "second"), proposal(id: "two"), proposal(repeats: 1),
            proposal(target: "chrome:other", mode: "background"),
        ] {
            XCTAssertFalse(choice.enabled(for: RoutineNavigationChoice.Offer(task)))
        }
        choice.choose(offer, enabled: false)
        XCTAssertFalse(choice.enabled(for: offer))
    }

    func testOnlyTheAffirmativeOptInExtendsTheApprovalPayload() throws {
        for allow in [true, false] {
            for optIn in [true, false] {
                let request = Approval(
                    id: "one", nonce: "current", allow: allow, routineNavigation: optIn)
                let payload = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Wire.encode(request)) as? [String: Any])
                XCTAssertEqual(payload["allow"] as? Bool, allow)
                XCTAssertEqual(payload["nonce"] as? String, "current")
                if allow && optIn {
                    XCTAssertEqual(payload["routine_navigation"] as? Bool, true)
                } else {
                    XCTAssertNil(payload["routine_navigation"])
                }
            }
        }
    }

    func testNeverOfferForLegacyReviewOrOutsideSupportedBrowserClick() throws {
        for task in try [
            proposal(repeats: nil), proposal(repeats: 0), proposal(repeats: 13),
            proposal(verb: "type"), proposal(verb: "scroll"), proposal(verb: "double_click"),
            proposal(target: "native:org.orbit.Fixture", mode: "background"),
            proposal(mode: "guide"), proposal(mode: "dry_run"),
        ] {
            XCTAssertNil(RoutineNavigationChoice.Offer(task))
        }
        let chrome = try proposal(target: "chrome:assigned", mode: "background")
        XCTAssertEqual(RoutineNavigationChoice.Offer(chrome)?.repeats, 12)
    }

    #if ORBIT_VENDOR_UI_TEST
        func testNativeReviewLayout() async throws {
            try await checkLayout(proposal(), file: "navigation")
        }

        func testNativeReviewLayoutForATextReplacement() async throws {
            try await checkLayout(
                proposal(
                    target: "native:example.editor", mode: "background", verb: "type", repeats: nil),
                file: "field-replacement")
        }

        private func checkLayout(_ task: Agent, file: String) async throws {
            _ = NSApplication.shared
            let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
            studio.connection = .online
            studio.apply(Snapshot(tasks: [task]))
            studio.reviewId = task.id
            studio.selected = task.id
            for dark in [false, true] {
                for floating in [true, false] {
                    let panel = floating ? AnyView(ReviewPanel(studio)) : AnyView(Workspace(studio))
                    let view = NSHostingView(
                        rootView: panel.environment(\.colorScheme, dark ? .dark : .light))
                    view.sizingOptions = floating ? .intrinsicContentSize : .minSize
                    let width = floating ? 440.0 : 946.0
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: width, height: 590),
                        styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    try await Task.sleep(for: .milliseconds(65))
                    if floating {
                        XCTAssertEqual(view.fittingSize.width, width, accuracy: 1)
                        XCTAssertGreaterThan(view.fittingSize.height, 230)
                        window.setContentSize(view.fittingSize)
                    }
                    view.layoutSubtreeIfNeeded()
                    XCTAssertEqual(view.bounds.width, width, accuracy: 1)
                    XCTAssertLessThanOrEqual(view.bounds.height, 590)
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    if ProcessInfo.processInfo.environment["ORBIT_NAVIGATION_RENDERS"] == "1" {
                        let output = URL(filePath: #filePath).deletingLastPathComponent()
                            .deletingLastPathComponent().deletingLastPathComponent()
                            .appending(path: ".build/\(file)-\(dark)-\(floating).png")
                        try bitmap.representation(using: .png, properties: [:])?.write(
                            to: output, options: .atomic)
                    }
                }
            }
        }
    #endif
}
