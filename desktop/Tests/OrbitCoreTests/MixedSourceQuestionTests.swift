import OrbitCore
import XCTest

final class MixedSourceQuestionTests: XCTestCase {
    private func verify(_ text: String, filter: LocalFileQuery, before: [String], after: [String]) throws
    {
        let plan = try XCTUnwrap(TaskOutline.explicitMixedQuestion(text), text)
        XCTAssertTrue(TaskOutline.requestsAnswer(text), text)
        XCTAssertTrue(plan.answer)
        XCTAssertFalse(plan.compose || plan.current)
        XCTAssertEqual(plan.search, filter)
        let reads: ([String]) -> [CommandIntent] = { urls in
            urls.map { .website(url: $0, instruction: "Read the visible text") }
        }
        XCTAssertEqual(plan.beforeSearch?.steps.map(\.destination) ?? [], reads(before))
        XCTAssertEqual(plan.command?.steps.map(\.destination) ?? [], reads(after))
        let remaining = try XCTUnwrap(plan.remainingSearch())
        XCTAssertTrue(remaining.answer)
        XCTAssertEqual(remaining.search, filter)
        XCTAssertNil(remaining.beforeSearch)
        XCTAssertEqual(remaining.command, plan.command)
    }

    func testOrderFiltersAndIndependentReadInstructions() throws {
        try verify(
            "Check my oldest fuel CSV file in Downloads and the price list at https://rates.test/north, then tell me which month costs less.",
            filter: LocalFileQuery(words: "fuel", extensions: ["csv"], order: .oldest),
            before: [], after: ["https://rates.test/north"])
        try verify(
            "Compare the notes from example.org/alpha with my latest inspection document on this Mac.",
            filter: LocalFileQuery(words: "inspection"), before: ["https://example.org/alpha"], after: []
        )
        try verify(
            "Please summarise archive.test, my local workshop notes file, the guide at https://guide.test/intro and example.org.",
            filter: LocalFileQuery(words: "workshop notes"), before: ["https://archive.test"],
            after: ["https://guide.test/intro", "https://example.org"])
        try verify(
            "What is the difference according to catalog.test and pricing.tsv?",
            filter: LocalFileQuery(words: "pricing.tsv"), before: ["https://catalog.test"], after: [])
        try verify(
            "Read my menu file and local.test, then tell me when reservations start.",
            filter: LocalFileQuery(words: "menu"), before: [], after: ["https://local.test"])
        try verify(
            "Find my harvest_log.md and compare it with the chart at seeds.test.",
            filter: LocalFileQuery(words: "harvest_log.md"), before: [], after: ["https://seeds.test"])
        try verify(
            "Read my local roadmap file and milestones.test, then compare them.",
            filter: LocalFileQuery(words: "roadmap"), before: [], after: ["https://milestones.test"])
        try verify(
            "Compare a.test, b.test, c.test, d.test and my roster file.",
            filter: LocalFileQuery(words: "roster"),
            before: ["https://a.test", "https://b.test", "https://c.test", "https://d.test"],
            after: [])
    }

    func testNoDroppedDestinationsConditionsOrNestedInstructions() throws {
        for text in [
            "Compare my rates file with my second document and a.test",
            "Compare my fare file and a.test and Preview",
            "Compare Calendar, a.test and my local costs file",
            "Read my route file and a.test, then tell me the rate and send it to Mail",
            "Read my rates file and a.test, then tell me which is cheaper and consult Field Atlas",
            "Read my rates file and a.test and tell me which is cheaper using a third source",
            "Read my rates file and a.test, then tell me both amounts, also consult the ledger",
            "Read my fare file and a.test, then tell me the result if the price is lower",
            "Compare my quote file with a.test unless it costs more",
            "Compare my rates file and a.test or b.test",
            "Read my notes file and a.test, then tell me if b.test differs",
            "Compare my notes file and a.test, then open b.test",
            "Compare my notes file and a.test and my inbox",
            "Compare my topic file and a.test and the spreadsheet in Numbers",
            "Compare my notes file and a.test and upload to b.test",
            "Use my notes file and a.test to draft an email",
            "Search for my file contents on a.test and tell me what happens",
            "Compare my notes file and a.test and a.test",
            "Compare my notes file and a.test and https://A.test/",
            "Compare a.test, b.test, c.test, d.test, e.test and my roster file",
            "Type 'Compare my rates file and a.test'",
            "Compare this document with a.test",
            "Summarise my active report file and a.test",
            "Compare the linked file on a.test and b.test",
            "Compare my unnamed file and a.test using example.org",
            "Read my /tmp/private.txt file and a.test and tell me the answer",
            "Compare .hidden.txt and a.test",
            "Compare my report file and https://user@a.test",
            "Compare my report file and https://a.test/search?q=private",
            "Compare my report file and http://a.test",
            "Compare my report file and example.org\u{0}",
            "Compare my report file and example.org and http://127.0.0.1:9090/#fragment",
            "Compare my old PDF file and a.test",
            "Summarise my local report file", "Summarise example.org and a.test",
            "Read my notes file and a.test", "Summarise the current page",
        ] {
            XCTAssertNil(try TaskOutline.explicitMixedQuestion(text), text)
        }
    }
}
