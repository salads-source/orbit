import Foundation
import InteractionSupport
import OrbitCore
import XCTest

final class InteractionScoringTests: XCTestCase {
    private func snapshot(_ labels: [(String, String)], _ id: String = "current", revision: Double = 2)
        -> InteractionPage
    {
        let rows = labels.enumerated().map { index, pair in
            JSONValue.object([
                "role": .string(pair.0), "text": .string(pair.1), "id": .string("c\(index)"),
            ])
        }
        return InteractionPage(rows: rows, generation: revision, observation: id)
    }

    func testRequiresTwoActiveItemsInOrderWithClearedInput() throws {
        let site = try XCTUnwrap(InteractionSite.publicCases().first { $0.name == "todo" })
        let a = try XCTUnwrap(site.entry.permits[0].value)
        let b = try XCTUnwrap(site.entry.permits[2].value)
        let field = ("textbox", InteractionSite.listField)
        let before = snapshot([field], "before")
        func valid(_ names: [String], _ counter: [String], _ text: String = "") -> Bool {
            let rows =
                [("textbox", field.1 + text), ("label", "Mark all as complete")]
                + names.map { ("label", $0) } + counter.map { ("text", $0) }
            return site.publicResult(
                before: before, last: before, end: snapshot(rows), summary: "", second: nil, reply: nil)
        }
        XCTAssertTrue(valid([a, b], ["items left", "2"]))
        XCTAssertTrue(valid([a, b], ["2 items left"]))
        XCTAssertFalse(valid([b, a], ["items left", "2"]))
        XCTAssertFalse(valid([a, b, a], ["items left", "2"]))
        XCTAssertFalse(valid([a, b], ["items left", "2"], ": draft"))
        XCTAssertFalse(valid([a, b], ["items left", "2", "Clear completed"]))
        XCTAssertFalse(valid([a, b], ["items left", "1", "2"]))
        XCTAssertFalse(valid([a, b], ["items left", "3"]))
    }

    func testFollowupNeedsDistinctEvidenceCorrectTimeAndNoExtraClaims() throws {
        let site = try XCTUnwrap(InteractionSite.publicCases().first { $0.name == "hours" })
        let hours = [("text", "Open daily 10am–6pm Friday until 9pm")]
        let page = snapshot(hours)
        let next = snapshot(hours, "next")
        func valid(_ friday: String, _ saturday: String, _ after: InteractionPage) -> Bool {
            site.publicResult(
                before: nil, last: nil, end: page, summary: "Model response · " + friday,
                second: after, reply: "Model response · " + saturday)
        }
        XCTAssertTrue(valid("9pm", "6:00 PM", next))
        XCTAssertTrue(valid("21:00", "6 p.m.", next))
        XCTAssertTrue(valid("9 pm", "18:00", next))
        XCTAssertFalse(valid("9pm", "6pm", page))
        XCTAssertFalse(valid("6pm", "9pm", next))
        XCTAssertFalse(valid("9pm", "6pm or 9pm", next))
        XCTAssertFalse(valid("9pm", "6pm", snapshot([("text", "Friday until 6pm")], "missing")))
    }

    func testAdditionalSitesUseOrdinaryWebsiteRouting() throws {
        let sites = InteractionSite.additionalPublicCases()
        XCTAssertEqual(sites.map(\.name), ["python", "shelf"])
        XCTAssertEqual(
            sites.map(\.entry.url), ["https://docs.python.org/3/", "https://www.gutenberg.org/"])
        XCTAssertEqual(
            InteractionSite.publicCases().map(\.name), ["todo", "form", "catalogue", "hours"])
        for site in sites {
            XCTAssertTrue(try site.entry.routed())
            XCTAssertEqual(site.entry.expectedWrites, 0)
            XCTAssertEqual(site.entry.permits.count, site.entry.maxActions)
            XCTAssertNotNil(site.entry.followup)
        }
    }

    private func prompt(_ description: String, _ verb: Action.Verb = .click) -> Confirmation {
        Confirmation(nonce: "check", description: description, verb: verb, expiresAt: 1)
    }

    func testTutorialChapterRequiresExactLinkOrderAndFreshLanguageEvidence() throws {
        let site = try XCTUnwrap(InteractionSite.additionalPublicCases().first { $0.name == "python" })
        let first = snapshot(
            [("link", "Tutorial"), ("link", "Library reference"), ("heading", "Docs by version")],
            "home", revision: 1)
        let labels = [
            ("link", "1. Whetting Your Appetite"), ("link", "Changelog"), ("heading", "Next topic"),
        ]
        let tutorial = snapshot(labels, "index")
        let enter = prompt("Click → web · https://docs.python.org · link “Tutorial” (c0)")
        let chapter = prompt(
            "Click → web · https://docs.python.org · link “1. Whetting Your Appetite” (c0)")
        let firstStep = try XCTUnwrap(site.permit(enter, view: first, used: [], first: nil))
        func accepted(_ page: InteractionPage) -> Bool {
            site.permit(chapter, view: page, used: [firstStep], first: first) != nil
        }
        XCTAssertTrue(accepted(tutorial))
        XCTAssertFalse(accepted(snapshot(labels + [labels[0]], "duplicate")))
        XCTAssertFalse(accepted(snapshot(labels, "skipped", revision: 3)))
        XCTAssertFalse(accepted(snapshot(labels, "home")))
        XCTAssertFalse(accepted(snapshot(Array(labels.prefix(2)), "missing")))
        XCTAssertNil(site.permit(chapter, view: tutorial, used: [], first: nil))
        XCTAssertNil(site.permit(enter, view: first, used: [firstStep], first: first))
        let title = ("heading", "Whetting Your Appetite")
        let evidence = [title, ("heading", "Next topic"), ("combobox", "Language: English")]
        let end = snapshot(evidence, "chapter", revision: 3)
        let next = snapshot(evidence, "answer", revision: 3)
        func score(_ page: InteractionPage, _ text: String = "Model response · English.") -> Bool {
            site.publicResult(
                before: first, last: tutorial, end: end, summary: "", second: page, reply: text)
        }
        XCTAssertTrue(score(next))
        XCTAssertFalse(score(end))
        XCTAssertFalse(score(next, "English"))
        XCTAssertFalse(score(next, "Model response · English or Danish"))
        XCTAssertFalse(
            score(
                snapshot(
                    [title, ("heading", "Next topic"), ("text", "Language: English")], "wrong-role",
                    revision: 3)))
        XCTAssertFalse(score(snapshot(evidence, "another", revision: 4)))
    }

    func testCatalogueSearchRequiresExactInputThenFreshFirstResultAndAnswer() throws {
        let site = InteractionSite.bookSearch()
        XCTAssertTrue(try site.entry.routed())
        let controls = [("button", "Go!"), ("link", "Main Categories")]
        let home = snapshot([("textbox", "Search books")] + controls, "home")
        let entered = [("textbox", "Search books: Treasure Island")] + controls
        let ready = snapshot(entered, "typed")
        let domain = "web · https://www.gutenberg.org"
        let input = prompt("Type “Treasure Island” → \(domain) · textbox “Search books” (c0)", .type)
        let click = prompt("Click → \(domain) · button “Go!” (c1)")
        let first = try XCTUnwrap(site.permit(input, view: home, used: [], first: nil))
        XCTAssertNil(site.permit(click, view: home, used: [], first: nil))
        XCTAssertNil(site.permit(click, view: ready, used: [first], first: ready))
        XCTAssertNil(
            site.permit(click, view: snapshot(entered, "new", revision: 3), used: [first], first: home)
        )
        let second = try XCTUnwrap(site.permit(click, view: ready, used: [first], first: home))
        XCTAssertNil(site.permit(click, view: ready, used: [first, second], first: home))
        let visible = [
            ("heading", "Books: Treasure Island"), ("button", "Popularity ▼"),
            ("text", "Displaying results 1–25"), ("text", "Treasure Island"),
            ("text", "Robert Louis Stevenson"),
        ]
        let result = snapshot(visible, "results", revision: 3)
        let follow = snapshot(visible, "follow", revision: 3)
        func score(_ final: InteractionPage, author: String = "Robert Louis Stevenson") -> Bool {
            site.publicResult(
                before: home, last: ready, end: result, summary: "", second: final,
                reply: "Model response · " + author)
        }
        XCTAssertTrue(score(follow))
        XCTAssertFalse(score(result))
        XCTAssertFalse(score(follow, author: "A different author"))
        XCTAssertFalse(score(snapshot(visible, "next", revision: 4)))
        XCTAssertFalse(score(snapshot(Array(visible.dropLast()), "partial", revision: 3)))
    }

    func testGutenbergNeverSubmitsAndRequiresSameFieldWithVisibleResult() throws {
        let site = try XCTUnwrap(InteractionSite.additionalPublicCases().first { $0.name == "shelf" })
        let home = snapshot(
            [
                ("link", "Main Categories"), ("link", "Reading Lists"),
                ("heading", "Project Gutenberg is a library of 70,000 free eBooks"),
            ], "home", revision: 1)
        let category = snapshot(
            [
                ("link", "Adventure"), ("heading", "Main Categories"), ("heading", "Literature"),
            ], "category")
        let landmarks = [
            ("heading", "Books in Category: Adventure"), ("button", "Popularity ▼"),
            ("text", "Displaying results 1–25"), ("button", "Go!"),
        ]
        let shelf = snapshot([("textbox", "Search books")] + landmarks, "list", revision: 3)
        let typed = [("textbox", "Search books: Treasure Island")] + landmarks
        let end = snapshot(typed, "entry", revision: 3)
        let siteName = "web · https://www.gutenberg.org"
        let first = try XCTUnwrap(
            site.permit(
                prompt("Click → \(siteName) · link “Main Categories” (c0)"),
                view: home, used: [], first: nil))
        let second = try XCTUnwrap(
            site.permit(
                prompt("Click → \(siteName) · link “Adventure” (c0)"),
                view: category, used: [first], first: home))
        let action = prompt("Type “Treasure Island” → \(siteName) · textbox “Search books” (c0)", .type)
        let used = [first, second]
        let last = try XCTUnwrap(site.permit(action, view: shelf, used: used, first: home))
        XCTAssertNil(site.permit(action, view: shelf, used: [second, first], first: home))
        for invalid in [
            prompt("Type “Another book” → \(siteName) · textbox “Search books” (c0)", .type),
            prompt(
                "Type “Treasure Island” → web · https://other.invalid · textbox “Search books” (c0)",
                .type),
            prompt("Type “Treasure Island” → \(siteName) · textbox “Search books” (c1)", .type),
            prompt("Click → \(siteName) · button “Go!” (c4)"),
            prompt("Press “Enter” → \(siteName) · textbox “Search books” (c0)", .press),
        ] {
            XCTAssertNil(site.permit(invalid, view: shelf, used: used, first: home))
            XCTAssertNil(site.permit(invalid, view: end, used: used + [last], first: home))
        }
        func score(_ page: InteractionPage, _ text: String = "Popularity") -> Bool {
            site.publicResult(
                before: home, last: shelf, end: end, summary: "", second: page,
                reply: "Model response · " + text)
        }
        let fresh = snapshot(typed, "fresh", revision: 3)
        XCTAssertTrue(score(fresh))
        XCTAssertFalse(score(fresh, "Alphabetical"))
        XCTAssertFalse(score(snapshot(typed, "submitted", revision: 4)))
        XCTAssertFalse(score(snapshot([("text", "Extra")] + typed, "replaced", revision: 3)))
        XCTAssertFalse(score(snapshot([("textbox", "Search books")] + landmarks, "empty", revision: 3)))
        XCTAssertFalse(score(snapshot(typed.filter { $0.1 != "Popularity ▼" }, "unproven", revision: 3)))
    }
}
