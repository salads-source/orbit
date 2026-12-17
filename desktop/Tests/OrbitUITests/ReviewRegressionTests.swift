import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class ReviewRegressionTests: XCTestCase {
    private func studio() -> Studio {
        let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
        app.connection = .online
        app.target = "automatic"
        app.mode = .background
        return app
    }

    private func result(observation: String? = "first", labels: [String] = ["PUBLIC"]) throws -> Agent {
        var data: [String: Any] = [
            "id": "source", "target": "web", "mode": "autonomous", "goal": "Read schedule",
            "provider": "mock", "state": "COMPLETED", "summary": "Practice starts at nine.",
            "created_at": 10, "updated_at": 20, "priority": 1, "metrics": [:],
            "history": ["read · VERIFIED · Schedule"], "labels": labels,
        ]
        if let observation {
            data["preview"] = ["observation_id": observation]
        } else {
            // Match Task.forget_context(), which keeps the terminal task row.
            data["goal"] = "Previous task"
            data["summary"] = "Content removed after a privacy change."
            data["history"] = [String]()
            data["updated_at"] = 21
        }
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: data))
    }

    private func standaloneDraft(_ app: Studio) throws -> LocalInquiry {
        let task = try result()
        app.apply(Snapshot(tasks: [task]))
        app.activeCommand = task.id
        app.offerDraftFromResult(task.id, request: "Write an unsent email about this event.")
        let review = try XCTUnwrap(app.inquiry)
        XCTAssertEqual(try app.selectedEvidence(review)?.excerpt, task.summary)
        return review
    }

    func testForgettingCompletedSourceClearsStandaloneReviewAndItsDerivedText() throws {
        let app = studio()
        defer { app.closeInquiry() }
        let review = try standaloneDraft(app)
        review.body = "Practice starts at nine."
        review.reviewedBody = review.body
        review.phase = .permission
        app.apply(Snapshot(tasks: [try result(observation: nil)]))
        XCTAssertNil(app.inquiry)
        XCTAssertFalse(review.current(app))
        XCTAssertNil(review.evidence)
        XCTAssertTrue(review.body.isEmpty)
        XCTAssertNil(review.reviewedBody)
    }

    func testStandaloneResultIdentityAndLabelsAreRevalidatedBeforeDisclosure() async throws {
        for changed in [try result(observation: "second"), try result(labels: ["FINANCIAL"])] {
            let app = studio()
            defer { app.closeInquiry() }
            let review = try standaloneDraft(app)
            try await app.validateEvidence(review)
            // Force the exact state between receiving a snapshot and UI teardown.
            // Matching visible words alone are insufficient to renew a data grant.
            app.snapshot = Snapshot(tasks: [changed])
            do {
                try await app.validateEvidence(review)
                XCTFail("Accepted stale text or labels from a different observation")
            } catch is UserIssue {}
        }
    }

    func testQueuedFinishDoesNotRunAfterStoppingTheCommand() async throws {
        for stop in [false, true] {
            let app = studio()
            let command = try OrderedCommand(destinations: [
                .website(url: "https://fixture.invalid", instruction: nil)
            ])
            let run = DestinationRun(command, studio: app)
            app.destinations = run
            run.entries[0].taskID = "child"
            run.phase = .closing
            var finishes = 0
            // checkDestinations enqueues finish_workspace here after Ready.
            // Stand in for that specific outbound call, without a real engine.
            app.runForDestination(run) { finishes += 1 }
            if stop { app.endDestinations("Command stopped.") }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(finishes, stop ? 0 : 1)
        }
    }
}
