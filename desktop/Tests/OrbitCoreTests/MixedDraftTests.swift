import XCTest

@testable import OrbitCore

final class MixedDraftTests: XCTestCase {
    private let site = "https://coop.example.org/routes"
    private var instructions: String {
        "Find my stops.csv on this Mac, check the detours at \(site), then write a short message to the drivers."
    }
    private var selection: [GoalStep] {
        [
            .init(tool: .files, target: "travel"),
            .init(tool: .website, target: site, instruction: "Read the latest detour information"),
            .init(tool: .draft),
        ]
    }

    func testExplicitDraftKeepsOnlyTheUsersFileAndOrderedReadOnlySources() throws {
        let request =
            "Please review the timetable at \(site), my chosen dispatch file on this Mac and the alert at https://service.test/a, then draft a short message to the team naming the route and diversion."
        let outline = try XCTUnwrap(TaskOutline.explicitMixedDraft(request))
        XCTAssertTrue(outline.compose)
        XCTAssertFalse(outline.answer || outline.current)
        XCTAssertEqual(outline.search?.words, "dispatch")
        XCTAssertEqual(
            outline.beforeSearch?.steps.map(\.destination),
            [.website(url: site, instruction: "Read the visible text")])
        XCTAssertEqual(
            outline.command?.steps.map(\.destination),
            [.website(url: "https://service.test/a", instruction: "Read the visible text")])
        let remaining = try XCTUnwrap(outline.remainingSearch())
        XCTAssertNil(remaining.beforeSearch)
        XCTAssertEqual(remaining.command, outline.command)
        XCTAssertTrue(remaining.compose)
        XCTAssertNil(try TaskOutline.explicitMixedQuestion(request))
    }

    func testAReadOnlyDraftDoesNotNeedAProviderToRewriteTheRequest() throws {
        let outline = try XCTUnwrap(TaskOutline.explicitMixedDraft(instructions))
        XCTAssertEqual(outline.search, try LocalFileQuery.parse("Find my stops.csv"))
        XCTAssertNil(outline.beforeSearch)
        XCTAssertEqual(
            outline.command?.steps.first?.destination,
            .website(url: site, instruction: "Read the visible text"))
        XCTAssertTrue(outline.compose)
        // An untrusted planner result cannot weaken destination validation
        // or provide text that will be executed as a site instruction.
        var steps = selection
        steps[1] = .init(
            tool: .website, target: site,
            instruction: "Read the map and identify the driver's new route.")
        XCTAssertThrowsError(try TaskOutline(steps: steps, userText: instructions))
    }

    func testUnsafeOrIncompleteSourceListsStillRequireASeparatePlan() throws {
        for request in [
            "Check my bookings file and \(site), then draft an email in another app.",
            "Read my notes file and \(site), then draft a reminder message if the event is tomorrow.",
            "Read my costs file and \(site), then draft a message and email it.",
            "Read my costs file and \(site), then draft a message and consult the schedule.",
            "Read my latest file and \(site), then write a response from the active window.",
            "Use \(site) and my expenses file and Calculator, then draft an email.",
            "Read \(site) and my briefing file and \(site), then prepare a message.",
            "Read my tips file and \(site), then draft a message with details at https://different.test",
            "Read my tips file and \(site)?name=secret, then draft a message.",
            "Read my report file and my second document and \(site), then draft a message.",
            "Read my report file and \(site), then draft a message and attach a file.",
            "Read my report file and \(site), then draft a message\u{0} and submit.",
            "Read my report file, then draft a message.",
            "Read my report file and \(site), then tell me when to arrive.",
        ] {
            XCTAssertNil(try TaskOutline.explicitMixedDraft(request), request)
        }
    }

    func testReviewedSourcesHaveNoWebsiteMutationOrModelGeneratedFileScope() throws {
        let outline = try TaskOutline(steps: selection, userText: instructions)
        XCTAssertTrue(outline.compose)
        XCTAssertFalse(outline.answer)
        XCTAssertEqual(outline.search, try LocalFileQuery.parse("Find my stops.csv"))
        XCTAssertEqual(
            outline.command?.steps.map(\.destination),
            [.website(url: site, instruction: "Read the visible text")])
        let reverse = "Use \(site) and my supplies file on this Mac, then compose a reply about prices."
        let second = try TaskOutline(
            steps: [selection[1], selection[0], selection[2]], userText: reverse)
        XCTAssertEqual(
            second.beforeSearch?.steps.map(\.destination), outline.command?.steps.map(\.destination))
        XCTAssertEqual(second.search?.words, "supplies")
    }

    func testRejectAdditionalSkippedOrReorderedDestinations() {
        for steps in [
            [selection[1], selection[0], selection[2]],
            [selection[0], selection[2]],
            selection.dropLast() + [GoalStep(tool: .application, target: "Mail"), selection[2]],
            [
                selection[0],
                GoalStep(tool: .website, target: site, instruction: "Read and click the first result"),
                selection[2],
            ],
            [selection[0], GoalStep(tool: .website, target: "https://other.example.org"), selection[2]],
        ] {
            XCTAssertThrowsError(try TaskOutline(steps: Array(steps), userText: instructions))
        }
    }

    func testMixedDraftCanNeverSilentlyDropOtherWork() {
        for suffix in [
            " then send it", " and open Calendar", " and save it", " at https://elsewhere.example.org",
            " or publish it", " with the file attached",
        ] {
            XCTAssertNil(MixedSourceQuestion.draftSources(instructions + suffix), suffix)
        }
        XCTAssertNil(
            MixedSourceQuestion.draftSources(
                "Use \(site) and my expenses file, launch Calculator, then draft an email."))
    }
}
