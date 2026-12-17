import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

/// No running user applications, windows, microphones or providers.
@MainActor final class ApplicationComparisonTests: XCTestCase {
    private let request = "Compare the dates in Field Atlas and in Lantern."

    private func item(_ name: String, pid: Int32? = 41) -> CommandApp {
        CommandApp(
            name: name, bundle: "test." + name.replacingOccurrences(of: " ", with: ""),
            url: URL(fileURLWithPath: "/Synthetic/\(name).app"), pid: pid)
    }

    private func setupStudio() -> Studio {
        let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
        studio.preferences.onboarded = true
        studio.preferences.startMode = .background
        studio.preferences.localOnly = false
        studio.preferences.provider = .openai
        studio.connection = .online
        studio.newAgent()
        studio.environment.foreground = {
            XCTFail("A comparison cannot inspect another window")
            throw UserIssue("Unexpected foreground")
        }
        studio.environment.focusedWindow = { _, _ in
            XCTFail("No AX access before user review and identity revalidation")
            throw UserIssue("Unexpected AX query")
        }
        let installed = [item("Field Atlas"), item("Lantern", pid: 22), item("Paper", pid: 19)]
        studio.environment.installed = { name in
            guard let app = installed.first(where: { $0.name == name }) else {
                throw CommandEnvironment.MissingApplication()
            }
            return app
        }
        return studio
    }

    private func settle(_ studio: Studio) async throws {
        for _ in 0..<200 where studio.launching { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(studio.launching)
    }

    func testTypingAndFinalSpeechOfferTheSameOrderedReadsBeforeAnyProviderOrWindow() async throws {
        for spoken in [false, true] {
            let studio = setupStudio()
            if spoken {
                studio.testTranscript(request, final: false)
                XCTAssertNil(studio.inquiry)
                XCTAssertFalse(studio.launching)
                studio.testTranscript(request, final: true)
            } else {
                studio.draft = request
                studio.submit()
            }
            try await settle(studio)
            let review = try XCTUnwrap(studio.inquiry, studio.problem ?? "")
            XCTAssertEqual(review.phase, .outline)
            XCTAssertEqual(review.request, request)
            XCTAssertTrue(review.answering)
            XCTAssertEqual(review.comparisonApps.count, 2)
            let steps = try XCTUnwrap(review.proposal?.command?.steps)
            XCTAssertEqual(steps.map(\.title), ["Field Atlas", "Lantern"])
            XCTAssertEqual(
                steps.compactMap(\.instruction), Array(repeating: "Read the visible text", count: 2))
            XCTAssertFalse(studio.confirmRemote)
            XCTAssertNil(studio.pendingRemote)
            XCTAssertNil(studio.activeCommand)
            studio.closeInquiry()
            XCTAssertTrue(review.comparisonApps.isEmpty)
        }
    }

    func testDryRunOffersNamedOrderOnlyAndNeverOpensAReview() async throws {
        let studio = setupStudio()
        studio.mode = .dryRun
        studio.draft = "Hey Orbit, compare the titles in Paper, Lantern and Field Atlas."
        studio.submit()
        try await settle(studio)
        XCTAssertTrue(studio.routePreview?.contains("Paper → Lantern → Field Atlas") == true)
        XCTAssertNil(studio.inquiry)
        XCTAssertNil(studio.activeCommand)
        XCTAssertFalse(studio.confirmRemote)
    }

    func testMissingExcludedStoppedOrRepeatedMemberNeverFallsThroughToCurrent() async throws {
        for scenario in ["missing", "excluded", "stopped", "repeated", "ambiguous"] {
            let studio = setupStudio()
            let lookup = studio.environment.installed
            if scenario == "excluded" { studio.preferences.excludedApps = ["test.Lantern"] }
            studio.environment.installed = { [self] name in
                if name == "Lantern" {
                    switch scenario {
                    case "missing": throw CommandEnvironment.MissingApplication()
                    case "stopped": return item(name, pid: nil)
                    case "repeated": return item("Field Atlas")
                    case "ambiguous": throw UserIssue("Multiple matches")
                    default: break
                    }
                }
                return try await lookup(name)
            }
            studio.draft = request
            studio.submit()
            try await settle(studio)
            XCTAssertNotNil(studio.problem, scenario)
            XCTAssertNil(studio.inquiry)
            XCTAssertNil(studio.activeCommand)
            XCTAssertFalse(studio.confirmRemote)
        }
    }

    func testChangedProcessStopsBeforeLookingUpAnyWindow() async throws {
        let studio = setupStudio()
        studio.draft = request
        studio.submit()
        try await settle(studio)
        let review = try XCTUnwrap(studio.inquiry)
        studio.environment.installed = { [self] name in item(name, pid: 87) }
        studio.runOutline(review)
        try await settle(studio)
        XCTAssertEqual(studio.destinations?.phase, .stopped)
        XCTAssertTrue(studio.problem?.contains("reviewed app changed") == true)
        XCTAssertNil(studio.activeCommand)
        XCTAssertFalse(studio.confirmRemote)
    }

    func testExplicitUnknownAppsCannotBecomeAWindowQuestion() async throws {
        let studio = setupStudio()
        studio.draft = "Compare dates in app Quartz One and app Quartz Two"
        studio.submit()
        try await settle(studio)
        XCTAssertTrue(studio.problem?.contains("identify each app") == true)
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertNil(studio.inquiry)
        XCTAssertNil(studio.activeCommand)
    }

    func testDismissDuringCatalogCheckCannotReopenAReview() async throws {
        let studio = setupStudio()
        var pending: CheckedContinuation<CommandApp, Never>?
        studio.environment.installed = { _ in await withCheckedContinuation { pending = $0 } }
        studio.draft = request
        studio.submit()
        for _ in 0..<200 where pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        let lookup = try XCTUnwrap(pending)
        studio.endCommandEntry()
        lookup.resume(returning: item("Field Atlas"))
        try await settle(studio)
        XCTAssertNil(studio.inquiry)
        XCTAssertNil(studio.activeCommand)
        XCTAssertFalse(studio.confirmRemote)
    }

    func testOrdinarySubjectsStillUseTheOriginalCurrentView() async throws {
        let studio = setupStudio()
        let ordinary = "Compare attendance in March and in April"
        var requested = false
        studio.environment.foreground = {
            requested = true
            throw UserIssue("Current fixture requested")
        }
        studio.draft = ordinary
        studio.submit()
        try await settle(studio)
        XCTAssertTrue(requested)
        XCTAssertNil(studio.inquiry)
        XCTAssertEqual(studio.problem, "Current fixture requested")
        for current in [
            "Compare the two dates in this window", "Compare these two rows",
            "Type “Compare the dates in Field Atlas and in Lantern”",
            "Compare the pages on one.test and two.test", "Compare my notes file and my plan file",
        ] {
            XCTAssertNil(CommandIntent.comparisonCandidates(current), current)
        }
    }

    func testFileAndWebsiteQuestionDoesNotDropTheWebsite() {
        let studio = setupStudio()
        studio.mode = .dryRun
        studio.draft = "Find my notes file and compare it with example.org"
        studio.submit()
        XCTAssertTrue(studio.routePreview?.contains("Review a plan") == true)
        XCTAssertFalse(studio.confirmRemote)
    }
}
