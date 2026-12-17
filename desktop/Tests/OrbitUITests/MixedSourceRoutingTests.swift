import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

/// No engine or provider connection. Preparing a review must have no side effects.
@MainActor final class MixedSourceRoutingTests: XCTestCase {
    private func studio(_ provider: ProviderKind) -> Studio {
        let workspace = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Studio(testDirectory: workspace)
        app.preferences.onboarded = true
        app.preferences.provider = provider
        app.preferences.startMode = .background
        app.preferences.localOnly = true
        app.connection = .online
        app.newAgent()
        app.environment.foreground = {
            XCTFail("A mixed-source review must not examine the current application.")
            throw UserIssue("Unexpected foreground access.")
        }
        return app
    }

    func testEveryProviderStartsWithAnUnprivilegedReview() throws {
        for provider in ProviderKind.allCases {
            let app = studio(provider)
            app.draft =
                "Compare the guide at manuals.test with my oldest assembly notes file on this computer."
            app.submit()
            let review = try XCTUnwrap(app.inquiry, provider.rawValue)
            XCTAssertTrue(review.answering)
            XCTAssertEqual(review.phase, .outline)
            XCTAssertEqual(
                review.proposal?.beforeSearch?.steps.first?.destination,
                .website(url: "https://manuals.test", instruction: "Read the visible text"))
            XCTAssertEqual(review.proposal?.search?.words, "assembly notes")
            XCTAssertEqual(review.proposal?.search?.order, .oldest)
            XCTAssertNil(review.folder)
            XCTAssertNil(review.selection)
            XCTAssertNil(review.evidence)
            XCTAssertNil(review.pending)
            XCTAssertFalse(review.busy)
            XCTAssertEqual(review.spentCalls, 0)
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.launching)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
            app.closeInquiry()
        }
    }

    func testFilterPrecedesWebApprovalAndIsInvalidatedWhenPolicyChanges() throws {
        let app = studio(.openai)
        app.draft =
            "Read my local seed inventory CSV file and gardening.test, then tell me which supplier is cheaper."
        app.submit()
        let review = try XCTUnwrap(app.inquiry)
        XCTAssertEqual(review.phase, .filters)
        XCTAssertEqual(review.words, "seed inventory")
        XCTAssertEqual(review.extensions, "csv")
        XCTAssertTrue(review.answering)
        XCTAssertNil(review.folder)
        XCTAssertNil(review.pending)
        XCTAssertEqual(review.spentCalls, 0)
        XCTAssertEqual(review.proposal?.command?.steps.first?.instruction, "Read the visible text")
        app.preferences.sites = ["https://another.test"]
        XCTAssertNil(app.inquiry)
        XCTAssertNil(review.selection)
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
    }

    func testDryRunAndAmbiguousCompoundGoalsCannotOpenSources() {
        let app = studio(.mock)
        app.mode = .dryRun
        app.draft = "Compare my register file with registry.test"
        app.submit()
        XCTAssertNotNil(app.routePreview)
        XCTAssertNil(app.inquiry)
        app.mode = .background
        for text in [
            "Compare my register file with registry.test and my inbox",
            "Compare my register file with registry.test if it is newer",
            "Compare my register file with registry.test and submit the results",
            "Find my register file and compare it with registry.test?session=private",
        ] {
            app.draft = text
            app.submit()
            XCTAssertNotNil(app.problem, text)
            XCTAssertNil(app.inquiry)
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.launching)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
    }
}
