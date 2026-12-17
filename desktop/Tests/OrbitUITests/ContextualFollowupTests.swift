import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

/// All destinations are synthetic. Successful remote paths end
/// at the consent sheet, before any request or credential lookup.
@MainActor final class ContextualFollowupTests: XCTestCase {
    private let origin = "https://library.test"
    private let question = "What about Sunday?"

    private func makeStudio() -> Studio {
        let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
        app.connection = .online
        app.preferences.onboarded = true
        app.preferences.startMode = .background
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.newAgent()
        app.environment.foreground = {
            XCTFail("A dependent question must never inspect the front app")
            throw UserIssue("Unexpected foreground lookup.")
        }
        app.environment.focusedWindow = { _, _ in
            XCTFail("A dependent question must never inspect a window")
            throw UserIssue("Unexpected window lookup.")
        }
        return app
    }

    private func task(
        _ state: Agent.State = .waitingForUser, id: String = "first", target: String = "web",
        ready: Bool = true, at: Double = 1001, restart: Bool = false, confirmation: Bool = false
    ) throws -> Agent {
        var values: [String: Any] = [
            "id": id, "target": target, "mode": target == "web" ? "autonomous" : "background",
            "goal": "When does it open on Monday?", "provider": "openai", "state": state.rawValue,
            "summary": "Synthetic", "created_at": 1000, "updated_at": at, "priority": 5,
            "history": [], "metrics": [:], "awaiting_instruction": ready,
            "requires_restart": restart, "preview": ["origin": origin],
        ]
        if confirmation {
            values["confirmation"] = [
                "nonce": "synthetic", "description": "Review", "verb": "click",
                "expires_at": 4_000_000_000,
            ]
        }
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: values))
    }

    private func tab(_ id: Int = 17) throws -> TabBinding {
        let values: [String: Any] = [
            "id": "bound", "origin": origin, "tab_id": id, "window_id": 2,
        ]
        return try Wire.decode(TabBinding.self, JSONSerialization.data(withJSONObject: values))
    }

    private func bind(_ app: Studio, _ task: Agent, bindings: [TabBinding] = []) {
        app.apply(Snapshot(tasks: [task], bindings: bindings, browserConnected: !bindings.isEmpty))
        app.activeCommand = task.id
        app.activeScopes[task.id] = origin
        app.automaticTasks[task.id] = ContinuationAuthority(CommandScope(app))
        app.remoteEndpoints[task.id] = ["https://planner.invalid"]
    }

    private func assertBlocked(_ app: Studio, text: String? = nil) {
        let request = text ?? question
        app.draft = request
        app.submit()
        XCTAssertFalse(app.launching, request)
        XCTAssertNil(app.pendingRemote, request)
        XCTAssertNil(app.inquiry, request)
        XCTAssertNotNil(app.problem, request)
        XCTAssertEqual(app.draft, request)
    }

    func testQuestionCuesDoNotMatchLiteralInputOrFreshViewCommands() {
        for question in [
            "How about next week?", "Hey Orbit, when does it open?", "And next month?",
            "Who wrote it?", "What else?", "Where is their office?", "Same question for Friday",
            "Could you elaborate on that?", "What was that again?", "Please tell me more.",
        ] {
            XCTAssertTrue(CommandIntent.needsPriorWorkspace(question), question)
        }
        for command in [
            "Type “what about next month?” into the box", "Select their address",
            "What does this page say about it?", "Read the visible text", "Scroll down",
            "Describe this screen", "What are the opening hours?", "Click Save",
        ] {
            XCTAssertFalse(CommandIntent.needsPriorWorkspace(command), command)
        }
    }

    func testReadyQuestionKeepsTheVisibleTaskAcrossForegroundAndDashboardChanges() throws {
        let app = makeStudio()
        let held = try task()
        bind(app, held)
        let other = try task(id: "second")
        app.apply(Snapshot(tasks: [other, held]))
        app.selected = other.id
        app.foregroundChanged()
        app.draft = question
        app.submit()
        let review = try XCTUnwrap(app.pendingRemote)
        XCTAssertEqual(review.followup, held.id)
        XCTAssertEqual(review.route?.goal, question)
        XCTAssertEqual(review.route?.readyAt, held.updatedAt)
        XCTAssertEqual(review.route?.readyOrigin, origin)
        XCTAssertEqual(review.endpoints, ["https://planner.invalid"])
        XCTAssertTrue(app.readyTurnStillCurrent(review.route))
        XCTAssertFalse(app.launching)
        XCTAssertTrue(app.confirmRemote)
    }

    func testNoWorkspaceCannotTriggerAPlanOrInspectTheForeground() {
        let app = makeStudio()
        app.preferences.planOpenRequests = true
        assertBlocked(app)
        assertBlocked(app, text: "Then what about tonight?")
        assertBlocked(app, text: "Orbit, how much is it?")
        assertBlocked(app, text: "Hey Orbit? When does it open?")
        for live in [true, false] {
            app.draft = question
            app.submit(localPreview: !live, livePreview: live)
            XCTAssertFalse(app.launching)
            XCTAssertNotNil(app.problem)
            XCTAssertNil(app.routePreview)
            XCTAssertNil(app.inquiry)
        }
    }

    func testQuestionsStripInvocationForPlannerOnlyAndKeepTheDraftForReview() throws {
        let app = makeStudio()
        bind(app, try task())
        for (prefix, request) in [
            ("Hey Orbit, ", "What is its status?"), ("Orbit: ", "Who is the author?"),
            ("Hey Orbit? ", "What about tomorrow?"),
        ] {
            let original = prefix + request
            app.draft = original
            app.submit()
            let review = try XCTUnwrap(app.pendingRemote)
            XCTAssertEqual(review.draft, original)
            XCTAssertEqual(review.route?.readyAt, 1001)
            XCTAssertEqual(review.route?.goal, request)
            XCTAssertEqual(app.draft, original)
            app.declineRemote()
        }
        let literal = "Type “Orbit, what is its status?”"
        XCTAssertEqual(CommandIntent.followupBody(literal), literal)
    }

    func testPreviewCannotCaptureAnUnrelatedFrontWindowAcrossReadyOrIdleExpiry() throws {
        let app = makeStudio()
        bind(app, try task())
        for expired in [false, true] {
            if expired { app.apply(Snapshot()) }
            for live in [true, false] {
                app.draft = ""
                app.submit(localPreview: !live, livePreview: live)
                XCTAssertFalse(app.launching)
                XCTAssertTrue(app.problem?.contains("What Orbit sees") == true)
                XCTAssertNil(app.pendingRemote)
            }
        }
    }

    func testPendingPausedRevokedUnrelatedOrExpiredWorkspaceFailsClosed() throws {
        for previous in try [
            task(.planning, ready: false), task(.executing, ready: false), task(.paused),
            task(.waitingForUser, ready: false), task(confirmation: true), task(restart: true),
            task(.completed), task(.cancelled), task(target: "native:synthetic"),
        ] {
            let app = makeStudio()
            bind(app, previous)
            assertBlocked(app)
        }
        let app = makeStudio()
        bind(app, try task())
        app.apply(Snapshot())
        assertBlocked(app)
        app.newAgent()
        assertBlocked(app)
    }

    func testReadySnapshotAloneCannotReplaceMissingAuthorityOrOrigin() throws {
        let app = makeStudio()
        let held = try task()
        bind(app, held)
        app.automaticTasks[held.id] = nil
        assertBlocked(app)
        bind(app, held)
        app.activeScopes[held.id] = nil
        assertBlocked(app)
        app.activeScopes[held.id] = "https://different.test"
        assertBlocked(app)
        app.activeScopes[held.id] = origin
        app.pendingLandings[held.id] = [origin]
        assertBlocked(app)
        app.pendingLandings[held.id] = nil
        app.preferences.readOnly.toggle()
        assertBlocked(app)
    }

    func testChromeNeedsMatchingLiveAssignmentAndNeverReopensCompletedTab() throws {
        let app = makeStudio()
        let original = try tab()
        let held = try task(target: original.target)
        bind(app, held, bindings: [original])
        app.draft = question
        app.submit()
        XCTAssertEqual(app.pendingRemote?.followup, held.id)
        XCTAssertEqual(app.pendingRemote?.route?.binding, original)
        app.apply(Snapshot(tasks: [held], bindings: [try tab(28)], browserConnected: true))
        XCTAssertNil(app.pendingRemote)
        assertBlocked(app)
        app.apply(Snapshot(tasks: [held]))
        assertBlocked(app)
        bind(app, try task(.completed, target: original.target, ready: false), bindings: [original])
        assertBlocked(app, text: "Now, how about tomorrow?")
    }

    func testConsentExpiresOnPauseOrAnotherReadyTurn() throws {
        for replacement in try [task(.paused), task(confirmation: true), task(at: 1010)] {
            let app = makeStudio()
            bind(app, try task())
            app.draft = question
            app.submit()
            let approval = try XCTUnwrap(app.pendingRemote)
            app.apply(Snapshot(tasks: [replacement]))
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.confirmRemote)
            XCTAssertTrue(app.problem?.contains("workspace changed") == true)
            XCTAssertFalse(app.readyTurnStillCurrent(approval.route))
            app.submit(allowRemote: true)
            XCTAssertFalse(app.launching)
            XCTAssertEqual(app.draft, question)
        }
    }

    func testExplicitNewDestinationStillRoutesAfterExpiry() async throws {
        XCTAssertFalse(TaskOutline.needsDestinations("Hey Orbit, then open elsewhere.test"))
        XCTAssertTrue(TaskOutline.needsDestinations("Then open one.test and then open two.test"))
        XCTAssertTrue(TaskOutline.needsDestinations("Check the text, then open Mail"))
        let app = makeStudio()
        bind(app, try task())
        app.apply(Snapshot())
        app.draft = "Then open elsewhere.test and tell me more"
        app.submit()
        for _ in 0..<90 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(
            app.pendingRemote?.route?.url, "https://elsewhere.test", app.problem ?? "No error")
        XCTAssertNil(app.pendingRemote?.route?.readyAt)
        XCTAssertNil(app.pendingRemote?.followup)
    }

    #if ORBIT_ENGINE_TEST && ORBIT_APPLE_MODEL_TEST
        func testManualThenImplicitQuestionsOnTheSamePrivatePage() async throws {
            try await AutomaticAppleFixture.practice.run { app, url, origin, root in
                @MainActor func awaitReady(after previous: Double? = nil) async throws -> Agent {
                    for _ in 0..<600 {
                        if let issue = app.problem { throw UserIssue(issue) }
                        if app.review != nil || app.confirmRemote {
                            throw UserIssue("A local question requested an action or external access.")
                        }
                        if let task = app.pinnedAutomaticWebsite, task.updatedAt != previous {
                            return task
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    throw UserIssue("The local page did not become Ready.")
                }
                app.newAgent()
                app.draft = "Open \(url)"
                app.submit()
                let held = try await awaitReady()
                let firstQuestion = "What is the heading of this page?"
                app.beginFollowup(held)
                app.draft = "Orbit: " + firstQuestion
                app.submit()
                let first = try await awaitReady(after: held.updatedAt)
                XCTAssertEqual(first.goal, firstQuestion)
                XCTAssertTrue(
                    first.summary.localizedCaseInsensitiveContains("Practice round"), first.summary)

                app.foregroundChanged()
                let nextQuestion = "What about its status?"
                app.draft = "Hey Orbit? " + nextQuestion
                app.submit()
                let second = try await awaitReady(after: first.updatedAt)
                XCTAssertEqual(second.goal, nextQuestion)
                XCTAssertEqual(second.previousQuestion, firstQuestion)
                XCTAssertTrue(
                    second.summary.localizedCaseInsensitiveContains("Not started"), second.summary)
                for response in [first, second] {
                    XCTAssertEqual(response.id, held.id)
                    XCTAssertEqual(response.preview?["origin"]?.string, origin)
                    XCTAssertEqual(response.provider, "apple")
                    XCTAssertTrue(response.history.contains { $0.hasPrefix("read · VERIFIED") })
                }
                XCTAssertTrue(try Data(contentsOf: root.appending(path: "events")).isEmpty)
            }
        }
    #endif
}
