import Foundation
import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor final class RestartTests: XCTestCase {
    private func binding() throws -> TabBinding {
        try Wire.decode(
            TabBinding.self,
            Data(
                """
                {"id":"private-binding","origin":"https://fixture.test","tab_id":1,"window_id":2}
                """.utf8))
    }

    private func task(
        _ state: Agent.State, restart: Bool? = nil, target: String = "chrome:private-binding",
        id: String = "sample"
    ) throws -> Agent {
        var values: [String: Any] = [
            "id": id, "target": target, "mode": "background", "goal": "Click search",
            "provider": "mock", "state": state.rawValue, "summary": "Check the target",
            "created_at": 100, "updated_at": 112, "priority": 5, "history": [], "metrics": [:],
            "rechecking": true, "needs_instruction": true,
        ]
        values["requires_restart"] = restart
        if restart == true && state == .paused {
            values["goal"] = "Find the link in this example and open its documentation."
            values["history"] = ["click · FAILED"]
            values["summary"] = "Chrome assignment ended. Check the tab before starting a new task."
        }
        if state == .waitingForUser {
            values["confirmation"] = [
                "nonce": "proposal", "description": "Click search", "verb": "click",
                "expires_at": 4_000_000_000,
            ]
        }
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: values))
    }

    func testRestartOverridesRecheckAndNewInstructionHints() throws {
        for state in [Agent.State.paused, .waitingForUser] {
            let blocked = try task(state, restart: true)
            XCTAssertTrue(blocked.requiresRestart == true)
            XCTAssertFalse(blocked.canContinue)
            XCTAssertFalse(blocked.canFollowUp)
            XCTAssertFalse(blocked.active)
            XCTAssertFalse(blocked.state.isTerminal)
        }
        for flag in [nil, false] {
            let paused = try task(.paused, restart: flag)
            XCTAssertTrue(paused.canContinue)
            XCTAssertTrue(paused.canFollowUp)
            XCTAssertFalse(paused.active)
        }
    }

    func testChromeGuidanceDistinguishesLostAndCurrentAssignments() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let blocked = try task(.paused, restart: true)
        let history = try task(.completed, id: "archived")
        studio.apply(Snapshot(tasks: [blocked, history]))
        XCTAssertEqual(studio.targetName(history.target, task: history), "Chrome tab")
        XCTAssertEqual(studio.targetName("chrome", task: history), "Chrome tab")
        XCTAssertEqual(studio.targetName(blocked.target, task: blocked), "Chrome · Assignment ended")
        let detached = studio.restartGuidance(for: blocked)
        XCTAssertTrue(detached.contains("Assign it again"))
        XCTAssertFalse(detached.contains("private-binding"))
        let binding = try binding()
        studio.apply(Snapshot(tasks: [blocked], bindings: [binding], browserConnected: true))
        XCTAssertEqual(studio.targetName(blocked.target, task: blocked), "https://fixture.test · Tab 1")
        let attached = studio.restartGuidance(for: blocked)
        XCTAssertFalse(attached.contains("Assign it again"))
        XCTAssertTrue(attached.contains("new task"))
        XCTAssertFalse(studio.launching)
    }

    func testUseTabStartsCleanInCompatiblePreferredMode() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let tab = try binding()
        studio.apply(Snapshot(bindings: [tab], browserConnected: true))
        for preferred in Mode.allCases {
            studio.preferences.startMode = preferred
            studio.mode = .background
            studio.draft = "Click search"
            studio.followup = "previous"
            studio.activeCommand = "previous"
            studio.verifyText = "Results"
            studio.showVerification = true
            studio.finishOnMatch = true
            studio.pendingRemote = CommandScope(studio)
            studio.confirmRemote = true
            studio.newAgent(for: tab)
            XCTAssertEqual(studio.target, tab.target)
            let expected: Mode =
                [.dryRun, .guide, .background].contains(preferred) ? preferred : .dryRun
            XCTAssertEqual(studio.mode, expected)
            XCTAssertEqual(studio.preferences.startMode, preferred)
            XCTAssertTrue(studio.draft.isEmpty)
            XCTAssertNil(studio.activeCommand)
            XCTAssertNil(studio.followup)
            XCTAssertTrue(studio.verifyText.isEmpty)
            XCTAssertFalse(studio.showVerification)
            XCTAssertFalse(studio.finishOnMatch)
            XCTAssertNil(studio.pendingRemote)
            XCTAssertFalse(studio.confirmRemote)
            XCTAssertFalse(studio.launching)
        }
        studio.preferences.startMode = .background
        studio.newAgent()
        XCTAssertEqual(studio.target, "demo")
        XCTAssertEqual(studio.mode, .dryRun)
    }

    func testUseTabAfterAssignmentEndsLeavesDraftAlone() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.draft = "Review the page"
        studio.newAgent(for: try binding())
        XCTAssertNotNil(studio.problem)
        XCTAssertEqual(studio.target, "demo")
        XCTAssertEqual(studio.draft, "Review the page")
        XCTAssertFalse(studio.launching)
    }

    func testExpiredGrantClosesPreviousApproval() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let pending = try task(.waitingForUser)
        studio.apply(Snapshot(tasks: [pending]))
        XCTAssertEqual(studio.review?.confirmation?.nonce, "proposal")
        let lost = try task(.waitingForUser, restart: true)
        studio.apply(Snapshot(tasks: [lost]))
        XCTAssertNil(studio.review)
        XCTAssertTrue(studio.active.isEmpty)
    }

    func testStaleFollowupCannotBecomeAnImplicitRetry() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.connection = .online
        let paused = try task(.paused, restart: false)
        studio.apply(Snapshot(tasks: [paused]))
        studio.beginFollowup(paused)
        studio.draft = "Click search"
        studio.pendingRemote = CommandScope(studio)
        studio.confirmRemote = true
        let lost = try task(.paused, restart: true)
        studio.apply(Snapshot(tasks: [lost]))
        XCTAssertNil(studio.pendingRemote)
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertTrue(studio.followupUnavailable)
        studio.submit()
        XCTAssertFalse(studio.launching)
        XCTAssertEqual(studio.followup, paused.id)
        XCTAssertEqual(studio.draft, "Click search")
        studio.control(.resume, lost.id)
        XCTAssertEqual(studio.problem, studio.restartGuidance(for: lost))
        studio.newAgent()
        studio.beginFollowup(paused)
        XCTAssertNil(studio.followup)
        XCTAssertNil(studio.activeCommand)
        XCTAssertTrue(studio.draft.isEmpty)
        XCTAssertFalse(studio.launching)
    }

    #if ORBIT_VENDOR_UI_TEST
        func testRestartGuidanceFitsInLightAndDarkMode() async throws {
            _ = NSApplication.shared
            let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
            studio.connection = .online
            let paused = try task(.paused, restart: true)
            studio.apply(Snapshot(tasks: [paused, try task(.completed, id: "first")]))
            studio.activeCommand = paused.id
            studio.selected = paused.id
            studio.target = paused.target
            studio.mode = .background
            let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(
                    path: "build/ui-check")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for dark in [false, true] {
                for (name, pane, width) in [
                    ("restart", AnyView(Workspace(studio)), 946.0),
                    ("restart-command", AnyView(CommandBar(studio)), 646.0),
                ] {
                    let view = NSHostingView(
                        rootView: pane.environment(\.colorScheme, dark ? .dark : .light))
                    // The workspace is resizable and uses its minimum size. Only
                    // the floating panel uses intrinsic width and height.
                    let panel = name == "restart-command"
                    view.sizingOptions = panel ? .intrinsicContentSize : .minSize
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: width, height: 590),
                        styleMask: .borderless,
                        backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    try await Task.sleep(for: .milliseconds(70))
                    if panel {
                        XCTAssertEqual(view.fittingSize.width, width, accuracy: 1)
                        XCTAssertLessThanOrEqual(view.fittingSize.height, 590)
                        window.setContentSize(view.fittingSize)
                    } else {
                        XCTAssertLessThanOrEqual(window.contentMinSize.width, width)
                        XCTAssertLessThanOrEqual(window.contentMinSize.height, 590)
                    }
                    view.layoutSubtreeIfNeeded()
                    XCTAssertEqual(view.bounds.width, width, accuracy: 1)
                    XCTAssertLessThanOrEqual(view.bounds.height, 590)
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    let filename = name + (dark ? "-dark.png" : "-light.png")
                    try data.write(to: root.appending(path: filename), options: .atomic)
                }
            }
        }
    #endif
}
