import AppKit
import Foundation
import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor final class InquiryTests: XCTestCase {
    private func app() -> Studio {
        let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
        studio.preferences.onboarded = true
        studio.preferences.startMode = .background
        studio.connection = .online
        studio.newAgent()
        studio.environment.foreground = {
            XCTFail("Opening the review must not examine another application.")
            throw UserIssue("Unexpected foreground query")
        }
        studio.draft = "Find my latest PDF in Downloads"
        studio.submit()
        return studio
    }

    func testFileQuestionsStopAtFolderSelectionWithoutCallingTheConfiguredPlanner() throws {
        for question in [
            "Find the latest project notes file on this Mac and tell me the deadline.",
            "Read my rehearsal notes file and tell me when to arrive.",
        ] {
            let studio = app()
            studio.closeInquiry()
            studio.preferences.localOnly = false
            studio.preferences.provider = .openai
            studio.draft = question
            studio.submit()
            let review = try XCTUnwrap(studio.inquiry)
            XCTAssertEqual(review.phase, .filters)
            XCTAssertTrue(review.answering)
            XCTAssertFalse(review.busy)
            XCTAssertNil(review.folder)
            XCTAssertNil(review.evidence)
            XCTAssertNil(studio.pendingRemote)
            XCTAssertEqual(review.spentCalls, 0)
            XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            studio.closeInquiry()
        }
    }

    func testDraftHasNoRecipientsOrInjectedHeaders() async throws {
        let text = "Thoughts & updates\nTo: nowhere@example.invalid?bcc=someone&subject=x\n✓ 🥮"
        let url = try LocalInquiry.mailDraft(text)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "mailto")
        XCTAssertEqual(components.path, "")
        XCTAssertNil(components.host)
        XCTAssertEqual(components.queryItems, [.init(name: "body", value: text)])
        XCTAssertThrowsError(try LocalInquiry.mailDraft(""))
        XCTAssertThrowsError(try LocalInquiry.mailDraft("hello\u{0}there"))
        XCTAssertThrowsError(try LocalInquiry.mailDraft(String(repeating: "a", count: 4097)))
    }

    func testExpiredReviewRetiresPrivilegesAndCancelsInFlightWork() async throws {
        let studio = app()
        let baseline = ContinuousClock.now.advanced(by: .seconds(-60 * studio.preferences.ttlMinutes))
        let budget = SequenceBudget(studio.preferences, now: baseline.advanced(by: .milliseconds(120)))
        let review = try XCTUnwrap(studio.startInquiry("Find my file", budget: budget))
        review.body = "discard"
        review.folder = URL(filePath: "/private/tmp/synthetic")
        studio.performLocal(review) {
            try await Task.sleep(for: .seconds(5))
            XCTFail("An expired job completed")
        }
        for _ in 0..<100 where studio.inquiry != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(studio.inquiry)
        XCTAssertFalse(review.busy)
        XCTAssertFalse(review.current(studio))
        XCTAssertNil(review.folder)
        XCTAssertTrue(review.body.isEmpty)
        XCTAssertTrue(studio.problem?.contains("expired") == true)
        let fresh = try XCTUnwrap(studio.startInquiry("A different command"))
        XCTAssertTrue(fresh.current(studio))
        studio.endCommandEntry()
    }

    func testLocalPlannerChargesTokenAndStepLimitsAndLockRevokesNetworkSpeech() throws {
        let studio = app()
        let review = try XCTUnwrap(studio.inquiry)
        let initial = review.budget.limits
        try review.chargeLocalModel(tokens: 137)
        XCTAssertEqual(review.spentTokens, 137)
        XCTAssertEqual(review.spentCalls, 1)
        XCTAssertEqual(review.budget.limits.maxTokens, initial.maxTokens - 137)
        XCTAssertEqual(review.budget.limits.maxSteps, initial.maxSteps - 1)
        XCTAssertThrowsError(try review.chargeLocalModel(tokens: initial.maxTokens))
        XCTAssertEqual(review.spentCalls, 1)
        studio.appleSpeechNetwork = true
        studio.lockCredentials()
        XCTAssertFalse(studio.appleSpeechNetwork)
        XCTAssertNil(studio.inquiry)
    }

    func testMockDoesNotReadForegroundInsteadOfPlanningOtherDestinations() {
        let studio = app()
        studio.draft = "Check my inbox for new messages"
        studio.submit()
        XCTAssertFalse(studio.launching)
        XCTAssertNotNil(studio.problem)
        XCTAssertNil(studio.inquiry)
    }

    func testNoGrantUntilUserSelectionAndEveryScopeChangeDiscardsIt() async throws {
        for invalidate: (Studio) -> Void in [
            { $0.newAgent() }, { $0.mode = .guide }, { $0.target = "demo" },
            { $0.customPatterns = "protected" }, { $0.lockCredentials() },
            { $0.preferences.excludedApps.insert("com.apple.mail") },
            { $0.draft = "Different request" }, { $0.endCommandEntry() },
            { $0.externalLabels.append("PERSONAL") }, { $0.labels.append("FINANCIAL") },
            { $0.emergencyStop() },
        ] {
            let studio = app()
            let state = try XCTUnwrap(studio.inquiry)
            XCTAssertEqual(state.phase, .filters)
            XCTAssertEqual(state.extensions, "pdf")
            XCTAssertNil(state.folder)
            XCTAssertNil(state.results)
            XCTAssertNil(studio.pendingRemote)
            state.folder = URL(filePath: "/private/tmp/synthetic")
            state.body = "discard"
            invalidate(studio)
            XCTAssertNil(studio.inquiry)
            XCTAssertFalse(state.current(studio))
            XCTAssertNil(state.folder)
            XCTAssertTrue(state.body.isEmpty)
        }
    }

    func testDryRunAndUserControlsNeverSelectFolders() async throws {
        let studio = app()
        studio.mode = .dryRun
        studio.submit()
        XCTAssertNil(studio.inquiry)
        XCTAssertNotNil(studio.routePreview)
        studio.mode = .background
        studio.submit()
        let review = try XCTUnwrap(studio.inquiry)
        studio.testTranscript("yes", final: true)
        XCTAssertTrue(studio.inquiry === review)
        XCTAssertNil(review.folder)
        studio.testTranscript("cancel", final: true)
        XCTAssertNil(studio.inquiry)
        XCTAssertNil(studio.activeCommand)
        XCTAssertFalse(studio.launching)
    }

    func testDestinationTokenizationOnlyMapsWholeSitesSuppliedByUser() async throws {
        let masked = RoutingText("Use https://customer.test/accounts and shop.test, then open Mail")
        XCTAssertFalse(masked.masked.contains("customer.test"))
        XCTAssertEqual(
            Set(masked.addresses.values), ["https://customer.test/accounts", "https://shop.test"])
        XCTAssertEqual(RoutingText("Use name@example.org or report.pdf").addresses.count, 0)
    }

    func testLocalOnlyReadOnlyAndExclusionsPreventHandoffs() async throws {
        let studio = app()
        XCTAssertNotNil(studio.mailBlock)
        XCTAssertTrue(studio.canRevealMatch)
        studio.preferences.localOnly = false
        XCTAssertNil(studio.mailBlock)
        studio.preferences.excludedApps = ["com.apple.mail", "com.apple.finder"]
        XCTAssertNotNil(studio.mailBlock)
        XCTAssertFalse(studio.canRevealMatch)
        studio.preferences.excludedApps = []
        for mode in [Mode.guide, .autonomous, .dryRun] {
            studio.mode = mode
            XCTAssertNotNil(studio.mailBlock)
            XCTAssertFalse(studio.canRevealMatch)
        }
    }
}
