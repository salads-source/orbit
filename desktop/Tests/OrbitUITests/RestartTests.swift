import Foundation
import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor final class RestartTests: XCTestCase {
    private func binding(_ id: String = "private-binding", tab: Int = 1) throws -> TabBinding {
        try Wire.decode(
            TabBinding.self,
            Data(
                """
                {"id":"\(id)","origin":"https://fixture.test","tab_id":\(tab),"window_id":2}
                """.utf8))
    }

    private func task(
        _ state: Agent.State, restart: Bool? = nil, target: String = "chrome:private-binding",
        id: String = "sample"
    ) throws -> Agent {
        let now = Date().timeIntervalSince1970
        var values: [String: Any] = [
            "id": id, "target": target, "mode": "background", "goal": "Click search",
            "provider": "mock", "state": state.rawValue, "summary": "Check the target",
            "created_at": now - 12, "updated_at": now, "priority": 5, "history": [], "metrics": [:],
            "rechecking": restart == true, "needs_instruction": restart == true,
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
        XCTAssertTrue(detached.contains("Use Automatic"))
        XCTAssertFalse(detached.contains("private-binding"))
        let binding = try binding()
        studio.apply(Snapshot(tasks: [blocked], bindings: [binding], browserConnected: true))
        XCTAssertEqual(studio.targetName(blocked.target, task: blocked), "https://fixture.test · Tab 1")
        let attached = studio.restartGuidance(for: blocked)
        XCTAssertFalse(attached.contains("Assign it again"))
        XCTAssertTrue(attached.contains("new task"))
        XCTAssertTrue(attached.contains("don’t need to assign"))
        XCTAssertFalse(studio.launching)
    }

    func testBusyTabsRouteToTheirOwnerAndNeverStartAnotherTask() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.connection = .online
        let tab = try binding()
        let history = try task(.completed, id: "history")
        for (state, restart, label) in [
            (Agent.State.queued, false, "In use"), (.executing, false, "In use"),
            (.paused, false, "Paused"), (.waitingForUser, false, "Needs approval"),
            (.waitingForUser, true, "Paused"),
        ] {
            let owner = try task(state, restart: restart)
            studio.apply(Snapshot(tasks: [history, owner], bindings: [tab], browserConnected: true))
            XCTAssertEqual(studio.tabUsage(tab).label, label)
            XCTAssertNil(studio.reusableTab(for: history))
            XCTAssertThrowsError(try studio.scope(tab.target))
            studio.page = .browser
            studio.selected = history.id
            studio.draft = "Keep this draft"
            studio.newAgent(for: tab)
            XCTAssertEqual(studio.draft, "Keep this draft")
            XCTAssertEqual(studio.target, "demo")
            studio.inspectOwner(tab)
            XCTAssertEqual(studio.page, .agents)
            XCTAssertEqual(studio.selected, owner.id)
            studio.target = tab.target
            studio.problem = nil
            studio.submit()
            XCTAssertEqual(studio.problem, studio.tabUsage(tab).issue)
            XCTAssertFalse(studio.launching)
            XCTAssertFalse(studio.confirmRemote)
            studio.target = "demo"
        }
    }

    func testUnpublishedStartReservesItsBindingUntilTheOwnerFinishes() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let tab = try binding()
        let other = try binding("other", tab: 2)
        let history = try task(.completed, id: "history")
        let initial = Snapshot(tasks: [history], bindings: [tab, other], browserConnected: true)
        studio.apply(initial)
        XCTAssertEqual(studio.reusableTab(for: history), tab)
        studio.registerWorkspace(
            "next", scope: tab.origin, request: Start(goal: "New", target: tab.target))
        studio.apply(initial)
        XCTAssertEqual(studio.tabUsage(tab).label, "Starting")
        XCTAssertEqual(studio.tabUsage(other).label, "Ready")
        XCTAssertNil(studio.reusableTab(for: history))
        studio.apply(
            Snapshot(
                tasks: [try task(.paused, id: "next"), history], bindings: [tab], browserConnected: true)
        )
        XCTAssertEqual(studio.tabUsage(tab).label, "Paused")
        let cancelled = try task(.cancelled, id: "next")
        studio.apply(Snapshot(tasks: [cancelled, history], bindings: [tab], browserConnected: true))
        XCTAssertEqual(studio.tabUsage(tab).label, "Ready")
        let available = try XCTUnwrap(studio.reusableTab(for: cancelled))
        studio.draft = "Never replay this instruction"
        studio.newAgent(for: available)
        XCTAssertTrue(studio.draft.isEmpty)
        XCTAssertEqual(studio.target, tab.target)
        XCTAssertNil(studio.activeCommand)
        XCTAssertFalse(studio.launching)
    }

    func testTakingTabWithdrawsPendingNewTaskConsent() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let tab = try binding()
        studio.connection = .online
        studio.apply(Snapshot(bindings: [tab], browserConnected: true))
        studio.preferences.localOnly = false
        studio.preferences.provider = .openai
        studio.newAgent(for: tab)
        studio.draft = "Read a synthetic page"
        studio.submit()
        XCTAssertTrue(studio.confirmRemote)
        studio.apply(
            Snapshot(tasks: [try task(.planning)], bindings: [tab], browserConnected: true))
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertNil(studio.pendingRemote)
        XCTAssertEqual(studio.draft, "Read a synthetic page")
        XCTAssertFalse(studio.launching)
    }

    func testTerminalTabReuseRequiresTheOriginalIdleAssignment() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let original = try binding()
        let history = try task(.failed)
        let initial = Snapshot(tasks: [history], bindings: [original], browserConnected: true)
        studio.apply(initial)
        let offered = try XCTUnwrap(studio.reusableTab(for: history))
        studio.draft = "Keep this draft"
        for changed in [try binding("replacement"), try binding(tab: 9)] {
            studio.apply(Snapshot(tasks: [history], bindings: [changed], browserConnected: true))
            XCTAssertNil(studio.reusableTab(for: history))
            studio.newAgent(for: offered)
            XCTAssertEqual(studio.draft, "Keep this draft")
        }
        studio.apply(Snapshot(tasks: [history], bindings: [original], browserConnected: false))
        XCTAssertNil(studio.reusableTab(for: history))
        studio.apply(initial)
        studio.preferences.excludedApps = ["com.google.Chrome"]
        XCTAssertEqual(studio.tabUsage(original).label, "Restricted")
        XCTAssertNil(studio.reusableTab(for: history))
        studio.newAgent(for: original)
        XCTAssertEqual(studio.draft, "Keep this draft")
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
            let tabs = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
            tabs.connection = .online
            let assignments = try [
                binding(), binding("second", tab: 2), binding("third", tab: 3),
                binding("fourth", tab: 4),
            ]
            let finished = try task(.completed, id: "done")
            let leased = try [
                task(.executing, target: assignments[1].target, id: "busy"),
                task(.waitingForUser, target: assignments[2].target, id: "approval"),
                task(.paused, target: assignments[3].target, id: "paused"),
            ]
            tabs.apply(
                Snapshot(tasks: [finished] + leased, bindings: assignments, browserConnected: true))
            tabs.selected = finished.id
            let uncertain = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
            uncertain.connection = .online
            uncertain.apply(
                Snapshot(
                    tasks: [try task(.waitingForUser, restart: true)], bindings: [assignments[0]],
                    browserConnected: true))
            let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(
                    path: "build/ui-check")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for dark in [false, true] {
                for (name, pane, width) in [
                    ("restart", AnyView(Workspace(studio)), 946.0),
                    ("restart-command", AnyView(CommandBar(studio)), 646.0),
                    ("tab-reuse", AnyView(Workspace(tabs)), 946.0),
                    ("tab-uncertain", AnyView(Workspace(uncertain)), 946.0),
                    (
                        "tab-assignments", AnyView(BrowserSetup(studio: tabs).background(Ink.surface)),
                        526.0
                    ),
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
