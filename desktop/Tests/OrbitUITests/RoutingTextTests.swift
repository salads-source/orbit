import OrbitCore
import XCTest

@testable import OrbitUI

final class RoutingTextTests: XCTestCase {
    func testQuotedSitesOnlyReplaceAddressesAndPreserveWhitespace() throws {
        let field = RoutingText(
            "  Read\t“https://Shop.example/Today”,\n\n[shop.example] and (shop.example); then draft.  "
        )
        try field.requireSafe()
        XCTAssertEqual(
            field.masked,
            "  Read\t“destination-1.invalid”,\n\n[destination-2.invalid] and (destination-2.invalid); then draft.  "
        )
        XCTAssertEqual(
            field.addresses,
            [
                "destination-1.invalid": "https://shop.example/Today",
                "destination-2.invalid": "https://shop.example",
            ])
    }

    func testDestinationAndEvidenceAliasesNeverOverlapOrReuseInput() throws {
        let command = RoutingText("Use shop.example, Destination-1.invalid and shop.example.")
        let excerpt = RoutingText("Source-1.invalid\n<https://shop.example>?", purpose: .evidence)
        try command.requireSafe()
        XCTAssertEqual(
            command.masked, "Use destination-2.invalid, destination-3.invalid and destination-2.invalid."
        )
        XCTAssertEqual(command.addresses["destination-3.invalid"], "https://destination-1.invalid")
        try excerpt.requireSafe()
        XCTAssertEqual(excerpt.masked, "source-2.invalid\n<source-3.invalid>?")
        XCTAssertTrue(Set(command.addresses.keys).isDisjoint(with: excerpt.addresses.keys))
    }

    func testReviewedQuotedSiteRebindsOnlyToTheOriginalDestination() throws {
        let text = "Open “https://shop.example/Today”."
        let field = RoutingText(text)
        try field.requireSafe()
        XCTAssertEqual(field.masked, "Open “destination-1.invalid”.")
        let target = try XCTUnwrap(field.addresses["destination-1.invalid"])
        _ = try TaskOutline(steps: [GoalStep(tool: .website, target: target)], userText: text)
        XCTAssertThrowsError(
            try TaskOutline(
                steps: [GoalStep(tool: .website, target: target)],
                userText: "Open “https://shop.example/Today?code=ALPINE”."))
    }

    func testFilesNumbersAndParagraphsRemainReadable() throws {
        let text =
            "\tLook for report.pdf, “notes.md”, data.tsv and costs.2025.xlsx.\n\nE.g. version 2.1, 10:30.\n"
        for field in [RoutingText(text), RoutingText(text, purpose: .evidence), RoutingText("")] {
            try field.requireSafe()
            XCTAssertTrue(field.addresses.isEmpty)
        }
        XCTAssertEqual(RoutingText(text).masked, text)
        XCTAssertEqual(RoutingText(text, purpose: .evidence).masked, text)
    }

    func testNoImplicitWebsiteForCommonFilenameExtensions() throws {
        for name in ["data.tsv", "notes.markdown"] {
            XCTAssertThrowsError(try CommandIntent.parse("Open \(name)"))
            let destination = GoalStep(tool: .website, target: "https://" + name)
            XCTAssertThrowsError(try TaskOutline(steps: [destination], userText: "Look for \(name)"))
            let explicit = "https://" + name
            XCTAssertEqual(try CommandIntent.parse(explicit), .website(url: explicit, instruction: nil))
            XCTAssertEqual(RoutingText(explicit).addresses["destination-1.invalid"], explicit)
        }
    }

    func testTrailingParenthesisBelongingToURLIsNeverStripped() throws {
        let address = "https://shop.example/Paris_(Texas)"
        for text in ["See \(address)", "See (\(address))", "See “\(address)”!"] {
            let field = RoutingText(text)
            try field.requireSafe()
            XCTAssertEqual(field.addresses["destination-1.invalid"], address)
            _ = try TaskOutline(steps: [GoalStep(tool: .website, target: address)], userText: text)
        }
    }

    func testUnsafeTokenWithholdsEntireFieldForBothPurposes() {
        for token in [
            "reports.example.org/private?project=ALPINE", "shop.example#ALPINE",
            "https://team.example/report?who=ALPINE", "http://shop.example/ALPINE",
            "reports.example/%41LPINE", "[https://person:ALPINE@site.test]",
            "“person@example.org”", "user@localhost", "user＠host.test",
            "https://shop.example/../ALPINE", "//example.test/hidden", "office.internal",
            "ALPINE。example", "ALPINE\u{200B}.example", "owner%40team%2Etest",
            "~/Private/ALPINE", "<../Secret>", "data/private.txt", "“/Users/ALPINE”",
            #"C:\ALPINE\notes.txt"#, "127.0.0.1:8123", "[::1]:8443", "mailto:ALPINE",
        ] {
            let text = "Use example.org then \(token) to compose a message"
            for field in [RoutingText(text), RoutingText(text, purpose: .evidence)] {
                XCTAssertThrowsError(try field.requireSafe(), token) { error in
                    XCTAssertFalse(error.localizedDescription.contains("ALPINE"))
                }
                XCTAssertTrue(field.masked.isEmpty, token)
                XCTAssertTrue(field.addresses.isEmpty, token)
            }
        }
    }
}
