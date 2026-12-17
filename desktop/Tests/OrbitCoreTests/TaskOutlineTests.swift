import Foundation
import OrbitCore
import XCTest

final class TaskOutlineTests: XCTestCase {
    func testGeneralFilenamePredicatesDoNotGrantAPath() throws {
        let cases: [(String, String, [String], LocalFileQuery.Order)] = [
            ("Could you find my latest budget PDF in Downloads?", "budget", ["pdf"], .recent),
            ("Hey Orbit, locate the file called “Tea cake.txt”", "Tea cake.txt", [], .recent),
            ("List the oldest CSV files", "", ["csv"], .oldest),
            ("Where is my November Project.docx?", "November Project.docx", [], .recent),
            ("Look for a file named 提案 on my desktop", "提案", [], .recent),
            ("Show me files with the name train alphabetically", "train", [], .name),
            ("Find the most recent report in Downloads, then draft a reply", "report", [], .recent),
            ("Find the file called FlightPlan.md then open Calendar", "FlightPlan.md", [], .recent),
        ]
        for (request, words, extensions, order) in cases {
            let filter = try XCTUnwrap(LocalFileQuery.parse(request), request)
            XCTAssertEqual(filter.words, words, request)
            XCTAssertEqual(filter.extensions, extensions, request)
            XCTAssertEqual(filter.order, order, request)
        }
    }

    func testNoCaptureOrSearchByAccident() throws {
        for request in [
            "Find the newest file on this page", "type ‘Find my bank PDF’",
            "Show text", "Find the answer on example.org", "Where is the text on this screen?",
            "Read payments.xlsx", "Open report.pdf", "Find documents on https://example.org",
            "Open the folder", "Show me the first page", "Summarise notes.txt",
            "Find the PDF attachment in this inbox", "List the numbers from the table",
        ] {
            XCTAssertNil(try LocalFileQuery.parse(request), request)
        }
        for word in ["../Secrets", "~/Downloads", "\nwrong\tname", "a:b", "name*", "..", "[a]"] {
            XCTAssertThrowsError(try LocalFileQuery(words: word))
        }
    }

    func testOutlineSelectsToolsButCannotExtendItsOwnScope() throws {
        let request =
            "Look for meeting notes on my Mac and visit https://weather.test, then open Calendar."
        let steps = [
            GoalStep(tool: .files, target: "meeting notes"),
            GoalStep(tool: .website, target: "weather.test", instruction: "read the forecast"),
            GoalStep(tool: .application, target: "Calendar"),
        ]
        let plan = try TaskOutline(steps: steps, userText: request)
        XCTAssertEqual(plan.search?.words, "meeting notes")
        XCTAssertEqual(plan.command?.steps.map(\.title), ["weather.test", "Calendar"])
        XCTAssertFalse(plan.compose)
        XCTAssertFalse(plan.current)
        let invalid: [[GoalStep]] = [
            [], [.init(tool: .website, target: "another.test")],
            [.init(tool: .website, target: "weather.test/admin")],
            [.init(tool: .application, target: "/bin/sh")],
            [.init(tool: .application, target: "Mail", instruction: "stop")],
            [.init(tool: .draft), steps[1]], [steps[2], steps[0], steps[0]],
            [steps[1], .init(tool: .current)], Array(repeating: steps[1], count: 7),
        ]
        for fields in invalid {
            XCTAssertThrowsError(try TaskOutline(steps: fields, userText: request))
        }
        XCTAssertThrowsError(try TaskOutline(steps: steps, userText: "stop"))
    }

    func testOrdinaryRequestsUseExistingPathUnlessToolSelectionIsNeeded() {
        for text in [
            "Search for cats", "Type 'Open Notes and visit partner.test'", "Open Mail",
            "Summarize this page", "Select the file", "Scroll down", "Click and open the dialog",
        ] {
            XCTAssertFalse(TaskOutline.benefitsFromPlan(text), text)
        }
        for text in [
            "Check my inbox", "Read the cost and draft a reply", "Open Calendar and visit example.org",
            "Please draft an email", "Review my emails",
        ] {
            XCTAssertTrue(TaskOutline.benefitsFromPlan(text), text)
        }
    }
}
