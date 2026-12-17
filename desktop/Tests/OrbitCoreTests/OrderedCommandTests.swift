import OrbitCore
import XCTest

final class OrderedCommandTests: XCTestCase {
    func testTypedDestinationsAreValidatedWithoutReinterpretingInstructions() throws {
        let phrase = "Describe the sentence “next, then open a different site”"
        let planned = try OrderedCommand(destinations: [
            .website(url: "https://first.test", instruction: phrase),
            .application(name: "Calculator", instruction: "read the display"),
        ])
        XCTAssertEqual(planned.steps.map(\.title), ["first.test", "Calculator"])
        XCTAssertEqual(planned.steps.first?.instruction, phrase)
        XCTAssertTrue(planned.steps[0].explicitURL)
        let mail = CommandIntent.application(name: "Mail", instruction: nil)
        XCTAssertNoThrow(try OrderedCommand(destinations: [mail]))
        XCTAssertThrowsError(try OrderedCommand(destinations: []))
        XCTAssertThrowsError(try OrderedCommand(destinations: Array(repeating: mail, count: 9)))
        for invalid: CommandIntent in [
            .current, .followup("read"), .demo,
            .application(name: "/Applications/Mail.app", instruction: nil),
            .application(name: "Mail", instruction: "cancel"),
            .application(name: "my app", instruction: nil),
            .website(url: "javascript:alert(1)", instruction: "read"),
            .website(url: "https://name:secret@example.org", instruction: "read"),
            .website(url: "https://example.org/?query=private", instruction: "read"),
            .website(url: "example.org", instruction: nil),
            .application(name: "Finder", instruction: "Read\u{00}the view"),
        ] {
            XCTAssertThrowsError(try OrderedCommand(destinations: [invalid]))
        }
    }

    func testMailAliasesHaveAnUnambiguousOrderedTitle() throws {
        for name in ["email", "my inbox", "My mail", "the inbox", "my e-mail", "Apple Mail"] {
            let parsed = try XCTUnwrap(OrderedCommand.parse("Open \(name), then open Calculator"))
            XCTAssertEqual(parsed.steps.map(\.title), ["Mail", "Calculator"])
        }
        for text in ["mailto:user@example.org", "Inbox Pro", "Mail settings", "Outlook", "webmail"] {
            XCTAssertFalse(CommandIntent.isMailAlias(text))
        }
    }
    func testExplicitSiteCannotSilentlyBecomeAnAppAtAnyStep() throws {
        for noun in ["website", "the website", "web site", "the site"] {
            for phrase in [
                "Open \(noun) River, then open Notes",
                "Open Notes, then open \(noun) River",
            ] {
                XCTAssertThrowsError(try OrderedCommand.parse(phrase), phrase)
            }
            let command = "Open Notes, then open \(noun) river.example"
            let steps = try XCTUnwrap(OrderedCommand.parse(command)).steps
            XCTAssertEqual(
                steps.last?.destination, .website(url: "https://river.example", instruction: nil))
        }
    }

    func testExplicitAppAndWebsite() throws {
        let plan = try XCTUnwrap(
            OrderedCommand.parse(
                "In Calculator, read the display, then open example.org and summarise the page"))
        XCTAssertEqual(
            plan.steps.map(\.destination),
            [
                .application(name: "Calculator", instruction: "read the display"),
                .website(url: "https://example.org", instruction: "summarise the page"),
            ])
        XCTAssertEqual(plan.steps.map(\.title), ["Calculator", "example.org"])
    }

    func testReverseDirectionAndTranscribedPunctuation() throws {
        let command =
            "Hey Orbit, open example dot org and ask about the title. Then in TextEdit, read the document and then visit two.test and show the first heading."
        let steps = try XCTUnwrap(OrderedCommand.parse(command)).steps
        XCTAssertEqual(
            steps.map(\.instruction),
            ["ask about the title", "read the document", "show the first heading."])
        XCTAssertEqual(steps.map(\.title), ["example.org", "TextEdit", "two.test"])
        XCTAssertFalse(steps[0].explicitURL)
    }

    func testSingleDestinationAndQuotedInstructionsAreNotSplit() throws {
        for text in [
            "Open example.org and fill the field, then click Search",
            "Type “read this, then open Calculator” in Notes",
            "Type 'first, then open example.org' here",
            "In TextEdit, type \"then launch Mail\"",
            "Click Send, then read the results",
        ] {
            XCTAssertNil(try OrderedCommand.parse(text), text)
        }
        let command = "In TextEdit, type “address, then open Mail”, then open Calculator"
        let steps = try XCTUnwrap(OrderedCommand.parse(command)).steps
        XCTAssertEqual(steps.map(\.title), ["TextEdit", "Calculator"])
        XCTAssertEqual(steps.first?.instruction, "type “address, then open Mail”")
    }

    func testRejectUnnamedTargetsAndAmbiguousTextBeforeExecution() throws {
        for text in [
            "Read the front window, then open example.org",
            "Open Calculator, then in that window, read the title",
            "In Calculator, read it, then open the first tab",
            "In TextEdit, type hello, then open Mail",
            "In TextEdit, type “ambiguous, then open Calendar",
            "Open example.org, then open https://name:test@site.test/",
            "Open Calculator, then visit private.test?secret=value",
            "Open example.org, then open Calendar and stop",
            "Open example.org, then open it",
            "Open example.org" + String(repeating: ", then open other.test", count: 8),
        ] {
            XCTAssertThrowsError(try OrderedCommand.parse(text), text)
        }
    }

    func testLongURLsAndUnicodeNames() throws {
        let plan = try XCTUnwrap(
            OrderedCommand.parse(
                "In 笔记, read the title, then open https://example.net/guide and describe this page"))
        XCTAssertEqual(plan.steps[0].title, "笔记")
        XCTAssertEqual(plan.steps[1].title, "example.net")
        XCTAssertTrue(plan.steps[1].explicitURL)
        XCTAssertEqual(
            plan.steps[1].destination,
            .website(url: "https://example.net/guide", instruction: "describe this page"))
    }
}
