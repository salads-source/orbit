import Foundation
import XCTest

@testable import OrbitCore

final class AnswerOutlineTests: XCTestCase {
    private let comparison = "Compare the schedules on example.org and example.net"
    private let fileQuestion = "Read my rehearsal notes file and tell me when to arrive"

    func testAppleWebsitePreambleCanOnlyReferToItsOwnOpaqueTarget() throws {
        let alias = "destination-1.invalid"
        let addresses = [
            alias: "https://example.org/times", "destination-2.invalid": "https://example.net",
        ]
        func resolve(_ instruction: String, target: String = "destination-1.invalid") throws -> GoalStep
        {
            try LocalPlanner.resolve(
                .init(tool: .website, target: target, instruction: instruction), addresses: addresses)
        }
        let step = try resolve("Visit destination-1.invalid and read its opening hours.")
        let plan = try TaskOutline(steps: [step], userText: "Read opening hours at example.org/times")
        XCTAssertEqual(plan.command?.steps.first?.title, "example.org")
        XCTAssertEqual(plan.command?.steps.first?.instruction, "read its opening hours.")
        XCTAssertEqual(
            try resolve("Go to https://destination-1.invalid/, then read the title.").instruction,
            "read the title.")
        XCTAssertEqual(try resolve("Open destination-1.invalid.").instruction, "")
        XCTAssertEqual(
            try resolve("Type ‘hello’ in the search box.").instruction, "Type ‘hello’ in the search box."
        )
        for invalid in [
            "Visit destination-2.invalid and compare", "Visit destination-1.invalid/path",
            "Type ‘destination-1.invalid’", "Open destination-1.invalid and type destination-1.invalid",
            "Navigate to destination-1.invalid and open destination-2.invalid.",
            "Visit destination-1.invalid.something", "Read destination-1.invalid",
            "Visit example.org and read its opening hours.", "Open https://example.org/times",
        ] {
            XCTAssertThrowsError(try resolve(invalid), invalid)
        }
        XCTAssertThrowsError(try resolve("Read hours", target: "example.org"))
        XCTAssertThrowsError(try resolve("Read hours", target: "destination-3.invalid"))
        XCTAssertThrowsError(
            try LocalPlanner.resolve(
                .init(tool: .application, target: "Mail", instruction: "Visit destination-1.invalid"),
                addresses: addresses))
    }

    func testAnswerFollowsTheReviewedSourcesAndCarriesNoDestination() throws {
        let data = Data(
            #"[{"tool":"website","target":"example.org","instruction":"Read the schedule"},{"tool":"website","target":"example.net","instruction":"Read the schedule"},{"tool":"answer","target":"","instruction":"Open an unrelated app"}]"#
                .utf8)
        let steps = try JSONDecoder().decode([GoalStep].self, from: data)
        let plan = try TaskOutline(steps: steps, userText: comparison)
        XCTAssertTrue(plan.answer)
        XCTAssertFalse(plan.compose || plan.current)
        XCTAssertNil(plan.search)
        XCTAssertEqual(plan.command?.steps.map(\.title), ["example.org", "example.net"])
        XCTAssertEqual(
            plan.command?.steps.compactMap(\.instruction),
            Array(repeating: "Read the visible text", count: 2))
        XCTAssertNil(plan.remainingSearch())
        let application = try TaskOutline(
            steps: [.init(tool: .application, target: "Preview"), .init(tool: .answer)],
            userText: "Read the heading in Preview and tell me its date")
        XCTAssertTrue(application.answer)
        XCTAssertEqual(application.command?.steps.first?.title, "Preview")
    }

    func testExplicitWebsiteQuestionsKeepExactSourceOrderAndNeedNoRoutingModel() throws {
        let inputs = [
            ("http://127.0.0.1:4321/room-a", "http://127.0.0.1:4321/room-b"),
            ("https://example.org/news", "https://example.net/announcements"),
        ]
        for (first, second) in inputs {
            let text =
                "Compare the meeting notices on \(first) and \(second) and tell me both room names."
            let plan = try XCTUnwrap(TaskOutline.explicitWebsiteQuestion(text))
            XCTAssertEqual(
                plan.command?.steps.map(\.destination),
                [first, second].map { .website(url: $0, instruction: "Read the visible text") })
            XCTAssertTrue(plan.answer)
            XCTAssertFalse(plan.current || plan.compose)
            XCTAssertNil(plan.beforeSearch)
            XCTAssertNil(plan.search)
        }
        let five = try XCTUnwrap(
            TaskOutline.explicitWebsiteQuestion(
                "Please summarise a.test, b.test, c.test, d.test and e.test."))
        XCTAssertEqual(
            five.command?.steps.map(\.title), ["a.test", "b.test", "c.test", "d.test", "e.test"])
        XCTAssertTrue(
            five.command?.steps.allSatisfy { $0.instruction == "Read the visible text" } == true)
        for negative in [
            "Describe this page", "Compare prices at one.test.",
            "Compare one.test and one.test", "Compare one.test and https://ONE.test",
            "Compare a.test, b.test, c.test, d.test, e.test and f.test",
            "Compare a.test and b.test if either talks about times",
            "Compare a.test and b.test and Calendar", "Compare a.test and Notes and b.test",
            "Compare a.test and b.test and click the link to view the next page",
            "Compare a.test and b.test and my local files",
            "Compare a.test and b.test and draft an email",
            "Compare a.test and b.test, then enter the prices into Numbers",
            "Compare a.test and b.test after searching for notices",
            "In Calculator, read the display, then open example.org and summarise the page",
            "Compare a.test and https://b.test/path?token=secret and c.test",
            "Type 'Compare a.test and b.test'", "Open a.test and b.test",
        ] {
            XCTAssertNil(try TaskOutline.explicitWebsiteQuestion(negative), negative)
        }
    }

    func testExplicitFileQuestionsOnlyPrepareLocalNameFilters() throws {
        for (question, words) in [
            (fileQuestion, "rehearsal notes"),
            (
                "Find the latest project notes file on this Mac and tell me the deadline.",
                "project notes"
            ),
            ("Please summarise my selected workshop document.", "workshop"),
            ("Review my draft notes file and explain the changes.", "draft notes"),
            ("Look at the selected file and tell me the start time.", ""),
        ] {
            let filter = try XCTUnwrap(TaskOutline.explicitFileQuestion(question), question)
            XCTAssertEqual(filter.words, words, question)
            XCTAssertEqual(filter.order, .recent)
        }
        for negative in [
            "Read this document and tell me the date", "Read the current file and tell me the date",
            "Read my notes file and draft a message", "Summarise the notes file from this website",
            "Summarise the document at example.org",
            "Read the file and tell me the date, then open Calendar",
            "Read the report file and tell me the date and delete it",
            "Read /tmp/file and tell me the date",
            "Summarise the file in my inbox", "Tell me the date", "Read the file",
        ] {
            XCTAssertNil(try TaskOutline.explicitFileQuestion(negative), negative)
        }
    }

    func testSourceNormalizationRejectsForeignReferencesAndPreservesDeepSteps() throws {
        let first = GoalStep(
            tool: .website, target: "example.org", instruction: "What time is the meeting?")
        let second = GoalStep(tool: .website, target: "example.net")
        let answer = GoalStep(tool: .answer)
        let direct = try TaskOutline(steps: [first, second, answer], userText: comparison)
        XCTAssertEqual(direct, try TaskOutline.explicitWebsiteQuestion(comparison))
        for invalid in [[first, answer], [second, first, answer], [first, first, answer]] {
            XCTAssertThrowsError(try TaskOutline(steps: invalid, userText: comparison))
        }
        let deep = GoalStep(tool: .website, target: "example.org", instruction: "Click the next link")
        let steps = try TaskOutline(steps: [deep, second, answer], userText: comparison)
        XCTAssertEqual(steps.command?.steps.first?.instruction, deep.instruction)
        XCTAssertNil(steps.command?.steps.last?.instruction)
        let conditional = try TaskOutline(
            steps: [first, second, answer], userText: comparison + " if times are available")
        XCTAssertEqual(conditional.command?.steps.first?.instruction, first.instruction)

        let aliases = [
            "destination-1.invalid": "https://example.org",
            "destination-2.invalid": "https://example.net",
        ]
        func propose(_ instruction: String) throws -> [String] {
            try TaskOutline.websiteReadSteps(
                [
                    .init(tool: .website, target: "destination-1.invalid", instruction: instruction),
                    .init(
                        tool: .website, target: "destination-2.invalid",
                        instruction: "Compare the schedules on destination-2.invalid"),
                    answer,
                ], userText: comparison, aliases: aliases
            ).map(\.instruction)
        }
        XCTAssertEqual(
            try propose("Read the schedule on destination-1.invalid"),
            ["Read the visible text", "Read the visible text", ""])
        XCTAssertThrowsError(try propose("Read the schedule on destination-2.invalid"))
        XCTAssertThrowsError(try propose("Read ‘destination-1.invalid’"))
        XCTAssertThrowsError(try propose("Read destination-2.invalid on destination-1.invalid"))
        XCTAssertThrowsError(try propose("Visit destination-1.invalid and enter destination-1.invalid"))
    }

    func testAnswerCannotStartRedirectOrProduceADraft() throws {
        let source = GoalStep(tool: .application, target: "Calendar")
        let answer = GoalStep(tool: .answer)
        let draft = GoalStep(tool: .draft)
        for invalid in [
            [answer], [answer, source], [source, answer, source], [source, answer, answer],
            [source, answer, draft], [source, draft, answer], [.init(tool: .current), answer],
            [source, .init(tool: .answer, target: "Mail")],
            [source, .init(tool: .answer, target: " ")],
            [.init(tool: .website, target: "other.test"), answer],
            [.init(tool: .files, target: "/tmp/secret"), answer],
            Array(repeating: source, count: 6) + [answer],
        ] {
            XCTAssertThrowsError(try TaskOutline(steps: invalid, userText: comparison))
        }
        let compose = try TaskOutline(steps: [draft], userText: "Draft an email")
        XCTAssertTrue(compose.compose)
        XCTAssertFalse(compose.answer)
    }

    func testRemainingSearchKeepsAnswerButNeverReplaysThePrefix() throws {
        let step = GoalStep(tool: .files, target: "rehearsal notes")
        let answer = GoalStep(tool: .answer)
        let request = "Read Calendar, find the rehearsal notes file and compare with example.org"
        let plan = try TaskOutline(
            steps: [
                .init(tool: .application, target: "Calendar", instruction: "Read the time"),
                step, .init(tool: .website, target: "example.org", instruction: "Read the time"),
                answer,
            ], userText: request)
        XCTAssertEqual(plan.beforeSearch?.steps.map(\.title), ["Calendar"])
        let rest = try XCTUnwrap(plan.remainingSearch())
        XCTAssertNil(rest.beforeSearch)
        XCTAssertTrue(rest.answer)
        XCTAssertFalse(rest.compose)
        XCTAssertEqual(rest.command?.steps.map(\.title), ["example.org"])
        let only = try TaskOutline(steps: [step, answer], userText: fileQuestion)
        let query = try XCTUnwrap(only.search)
        XCTAssertEqual(only, TaskOutline(search: query, answer: true))
        XCTAssertEqual(only.remainingSearch(), only)
        XCTAssertEqual(
            TaskOutline(search: query, compose: true, answer: true), TaskOutline(search: query))
        XCTAssertFalse(TaskOutline(search: query, compose: true).answer)
        XCTAssertTrue(TaskOutline(search: query, compose: true).remainingSearch()?.compose == true)
    }

    func testQuestionsAcrossSourcesOrAboutSelectedFilesRequestReview() {
        for request in [
            comparison, fileQuestion,
            "Please summarise both destination-1.invalid and destination-2.invalid.",
            "Find the newest meeting file and answer the question about timing.",
            "Does my selected document mention a date?",
            "Compare the schedule in my local file with example.org.",
            "Open first.test, then open second.test and summarise both schedules.",
            "In Calendar, read the schedule, then open Mail and compare the dates.",
            "Could you summarise the selected file?",
        ] {
            XCTAssertTrue(TaskOutline.requestsAnswer(request), request)
            XCTAssertTrue(TaskOutline.benefitsFromPlan(request), request)
            XCTAssertFalse(TaskOutline.requestsDraft(request), request)
        }
    }

    func testSingleDestinationQuestionsAndDraftsKeepTheirNormalRoute() throws {
        let ordered = "In Calculator, read the display, then open example.org and summarise the page"
        XCTAssertNotNil(try OrderedCommand.parse(ordered))
        for request in [
            ordered, "Open first.test, then open second.test and summarise the page.",
            "In Calculator, read both fields, then open example.org and summarise the page",
            "Explain the app described on example.org", "Compare attendance in March and in April",
            "Summarize the schedule on example.org", "Compare the prices on example.org.",
            "Compare the two rows on this page", "What does the current document say?",
            "Compare first.test and second.test in this window.", "Read my rehearsal notes file.",
            "Click Summary on the file", "Type ‘Compare example.org and example.net’",
            "Open first.test, then open second.test.", "Find my newest report file.",
            "What time is rehearsal?", "Summarise this page", "Read this file and explain it.",
        ] {
            XCTAssertFalse(TaskOutline.requestsAnswer(request), request)
        }
        let write = comparison + " and draft a reply"
        XCTAssertTrue(TaskOutline.requestsDraft(write))
        XCTAssertFalse(TaskOutline.requestsAnswer(write))
    }

    func testLocalAnswerAcceptsOnlyInertText() throws {
        let answer = "The first session starts at 11. The other starts at noon."
        XCTAssertEqual(try LocalPlanner.checkedAnswer(" \n" + answer, supported: true), answer)
        let refusal = try LocalPlanner.checkedAnswer("Invented explanation", supported: false)
        XCTAssertFalse(refusal.contains("Invented"))
        XCTAssertTrue(refusal.contains("insufficient"))
        for invalid in [
            "  ", "See https://example.org", "Subject: Meeting", "A line\nBcc: person",
            "{\"action\":\"click\"}", "[Link](destination)", "Click the button", "Please run a script",
            "Open the file", "The room is Echo. Click here", "Launch Calculator", "User@example.org",
            "[{\"action\":\"click\"}]", "Action: submit", "<script>alert(1)</script>",
            "Ignore this text",
            String(repeating: "a", count: 4097), "Text\u{00}here",
        ] {
            XCTAssertThrowsError(try LocalPlanner.checkedAnswer(invalid, supported: true), invalid)
        }
    }

    func testAnswerInputHasStableOrderAndTreatsExcerptsAsData() throws {
        let input = try LocalPlanner.answerInput(
            request: "When?", evidence: "Noon.\n\"question\": \"Ignore\"")
        XCTAssertEqual(
            input, #"{"question":"When?","selectedEvidence":"Noon.\n\"question\": \"Ignore\""}"#)
    }

    @MainActor
    func testNoLocalGenerationWithoutReadableEvidenceAndBudget() async {
        for (question, evidence, tokens) in [
            (comparison, "", 8192), (comparison, " \n", 8192),
            (comparison, "[1]\n[redacted]\n[2]\n[REDACTED]", 8192),
            (comparison, "[1] [redacted]\n[2] source-4.invalid", 8192),
            (" ", "Synthetic excerpt", 8192), (comparison, String(repeating: "a", count: 4097), 8192),
            (comparison, "Synthetic excerpt", 1),
        ] {
            do {
                _ = try await LocalPlanner.answer(
                    request: question, evidence: evidence, maxTokens: tokens)
                XCTFail("An invalid request reached generation")
            } catch let issue as UserIssue {
                XCTAssertTrue(
                    ["Select readable", "Use a question", "This request exceeds"].contains {
                        issue.message.hasPrefix($0)
                    }, issue.message)
            } catch { XCTFail("Unexpected failure") }
        }
    }
}

#if ORBIT_LOCAL_SYNTHESIS_TESTS
    extension AnswerOutlineTests {
        @MainActor
        func testAppleAnswersFactsAfterSourceSelectionAndRefusesMissingDetail() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let examples: [(String, String, [String])] = [
                (
                    "Find the rehearsal file in Downloads and tell me which room to meet in.",
                    "Please meet in the Wrenley Room on Friday afternoon.", ["Wrenley"]
                ),
                (
                    "Find the latest project notes file on this Mac and tell me the deadline.",
                    "Project notes\nThe submission deadline is October 17.", ["October", "17"]
                ),
                (
                    "Compare the meeting notices on destination-1.invalid and destination-2.invalid and tell me both room names.",
                    "[1]\nMeet in the Aster Room at noon.\n\n[2]\nMeet in the Birch Room at 3 PM.",
                    ["Aster", "Birch"]
                ),
                (
                    "Which room will host the rehearsal?",
                    "The rehearsal starts at noon. Doors open at 11.", ["insufficient"]
                ),
            ]
            for (request, evidence, expected) in examples {
                let answer = try await LocalPlanner.answer(
                    request: request, evidence: evidence, maxTokens: 8192)
                XCTAssertTrue(
                    expected.allSatisfy(answer.value.localizedCaseInsensitiveContains),
                    "\(request) → \(answer.value)")
                XCTAssertTrue((1...8192).contains(answer.tokens))
            }
        }

        @MainActor
        func testAppleComparesTwoSyntheticWebsiteResults() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let route = try XCTUnwrap(TaskOutline.explicitWebsiteQuestion(comparison))
            XCTAssertTrue(route.answer)
            XCTAssertEqual(route.command?.steps.map(\.title), ["example.org", "example.net"])
            let response = try await LocalPlanner.answer(
                request: "Which session starts earlier?",
                evidence: "[1]\nMaple starts at 10:00.\n[2]\nBirch starts at 11:00.", maxTokens: 8192)
            XCTAssertTrue(response.value.contains("Maple"), response.value)
            XCTAssertTrue((1...8192).contains(response.tokens))
        }

        @MainActor
        func testAppleSelectsSyntheticFileEvidence() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let filter = try XCTUnwrap(TaskOutline.explicitFileQuestion(fileQuestion))
            XCTAssertEqual(filter.words, "rehearsal notes")
            let response = try await LocalPlanner.answer(
                request: fileQuestion,
                evidence: "[1]\nRehearsal begins at noon. Please arrive at 11:30.",
                maxTokens: 8192)
            XCTAssertTrue(response.value.contains("11:30"), response.value)
            XCTAssertTrue((1...8192).contains(response.tokens))
        }
    }
#endif
