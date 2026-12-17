import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

/// Pure routing fixtures. No files, network requests, player or microphone.
final class LiveIntentBoundaryTests: XCTestCase {
    func testSiteShorthandYieldsToExplicitDestinations() throws {
        for opening in [
            "Open", "Open the website", "Visit the site", "Navigate to the website",
        ] {
            let first = opening + " https://river.example and read the heading"
            let command = first + ", then open Calculator and read the display"
            XCTAssertNil(try LiveRequest.site(command), command)
            let steps = try XCTUnwrap(OrderedCommand.parse(command)).steps
            XCTAssertEqual(steps.map(\.title), ["river.example", "Calculator"])
            XCTAssertEqual(steps.map(\.instruction), ["read the heading", "read the display"])
        }
        let literal = "Open site https://river.example and type “then open Notes” in Search"
        XCTAssertEqual(
            try LiveRequest.site(literal)?.instruction, "type “then open Notes” in Search")
        XCTAssertNil(try OrderedCommand.parse(literal))
    }

    func testNoLiveSiteRequestWhenADestinationIsInvalidOrNeedsLookup() {
        for command in [
            "Visit the site Rain and Snow, then open Calculator",
            "Go to River View then visit example.org",
            "Open the website Blue City and read the heading, then open Notes",
            "Open website https://river.example and type Ready, then open Mail",
            "Open website https://river.example and read it, then open that window",
            "Open website https://river.example, then visit acc.example?token=blocked",
            "Visit the website Blue Forest and find my travel document on my Mac",
            "Open the website Blue Forest and draft an email",
        ] {
            XCTAssertThrowsError(try LiveRequest.site(command), command)
        }
    }

    func testLiveSiteWithAnAdditionalToolKeepsFolderAndDraftReview() throws {
        for body in [
            "and find my notes file on this Mac",
            "and read the headings, then find my draft document",
            "and read the terms, then draft a reply",
            "and visit https://hills.example",
            "and open Calculator",
        ] {
            let command = "Open the website https://river.example " + body
            XCTAssertNil(try LiveRequest.site(command), command)
        }
        for literal in [
            "type “river and find my notes file on this Mac” in Search",
            "search for \"Read and open Calculator\"",
            "type “read the terms, then draft a reply” in the notes field",
        ] {
            let command = "Open site https://river.example and " + literal
            XCTAssertEqual(try LiveRequest.site(command)?.instruction, literal)
        }
    }

    func testDictatedAudioSuffixStaysLocal() throws {
        for ext in LocalAudioRequest.formats {
            let name = "Rehearsal." + ext
            for phrase in ["Play Rehearsal dot \(ext).", "Play Rehearsal. \(ext)", "Play \(name)"] {
                XCTAssertEqual(try LocalAudioRequest.parse(phrase), .play(name), phrase)
                XCTAssertNil(try? LiveRequest.site(phrase), phrase)
            }
        }
        XCTAssertEqual(
            try LocalAudioRequest.parse("Orbit, listen to “The Session dot WAV.”"),
            .play("The Session.WAV"))
    }

    func testBareLocalNamesNeverResolveAsWebsiteAddresses() throws {
        for ext in ["wav", "aif", "aiff", "flac", "ogg", "opus", "tif", "tiff", "text", "heic", "yaml"] {
            for filename in ["Lecture." + ext, "Lecture dot " + ext] {
                XCTAssertThrowsError(try CommandIntent.parse("Open " + filename), filename)
                XCTAssertNil(try? LiveRequest.site("Play " + filename), filename)
            }
        }
        for ext in ["opus", "flac", "ogg"] {
            XCTAssertThrowsError(try LocalAudioRequest.parse("Play Lecture dot " + ext))
        }
        XCTAssertEqual(
            try DocumentOpeningRequest.parse("Open Letter dot text")?.search.words, "Letter.text")
        XCTAssertEqual(
            try DocumentOpeningRequest.parse("Open Island dot tif")?.search.words, "Island.tif")
    }

    func testExactGrantCannotShortenAmbiguousLiteralTitles() throws {
        for (prompt, shorter) in [
            ("Open My File Brief.pdf", "Brief.pdf"),
            ("Open The Document Map.pdf", "Map.pdf"),
            ("Open My Text File List.txt", "List.txt"),
            (#"Open "Chapter  One.pdf""#, "Chapter One.pdf"),
        ] {
            let request = try XCTUnwrap(DocumentOpeningRequest.parse(prompt))
            XCTAssertFalse(request.matchesExactly(shorter), prompt)
        }
        let explicit = try XCTUnwrap(DocumentOpeningRequest.parse("Open the PDF called Field Notes"))
        XCTAssertTrue(explicit.matchesExactly("Field Notes.pdf"))
        let literal = try XCTUnwrap(DocumentOpeningRequest.parse(#"Open "My File Brief.pdf""#))
        XCTAssertTrue(literal.matchesExactly("My File Brief.pdf"))
        for phrase in [
            "Find the document Plan.pdf and open it in Preview",
            "Find the file Plan dot pdf and open it in Preview",
            "Open document named Plan.pdf in Preview",
            "Open the document named Plan.pdf in Preview",
        ] {
            let plan = try XCTUnwrap(DocumentOpeningRequest.parse(phrase), phrase)
            XCTAssertTrue(plan.matchesExactly("Plan.pdf"), phrase)
            XCTAssertFalse(plan.matchesExactly("My Plan.pdf"), phrase)
        }
    }

    func testPrivateFilenamesAndOtherCommandsAreNotPlayerSearchTerms() {
        for phrase in [
            "Open Spotify and play Take.mp3 by Sample",
            "Open Music and play Take dot wav by Sample",
            "Open Spotify and play ~/Music/Take by Sample",
            "Open Music and play Rain by Sample and read my inbox",
            "Play Rain by Sample, email my notes on Spotify",
            "Open Music and play Rain by Sample and rename my file",
        ] {
            XCTAssertThrowsError(try MusicPrompt.parse(phrase), phrase)
        }
        XCTAssertThrowsError(try MusicPrompt.artistName("Sample and read my messages"))
    }

    func testDictatedFileChangesStayInReviewAndPreserveTheText() throws {
        for (request, exact) in [
            (
                "Replace Schedule dot txt with text Say weather dot txt, please.",
                "Replace Schedule.txt with text Say weather dot txt, please."
            ),
            (
                "Create a file called Notes dot md with text Read notes. PDF",
                "Create Notes.md with text Read notes. PDF"
            ),
            ("Rename notes dot txt to Final dot txt.", "Move notes.txt to Final.txt"),
            ("Move List. csv into Archive", "Move List.csv to Archive/List.csv"),
            ("Trash Old dot wav.", "Trash Old.wav"),
            (#"Rename "File dot txt" to "New.txt""#, #"Move "File dot txt" to "New.txt""#),
        ] {
            XCTAssertEqual(
                try LiveFileIntent.parse(request), .change(try FileInstruction(exact)), request)
        }
        for malformed in [
            "Replace schedule dot txt", "Delete notes dot txt", "Move ../notes dot txt to Reports",
            "Replace notes dot txt and email everyone with text no",
            "Rename notes dot txt to List dot txt and open Calendar",
            #"Rename "Notes.txt" to List dot txt"#,
        ] {
            XCTAssertThrowsError(try LiveFileIntent.parse(malformed), malformed)
        }
        XCTAssertNil(try LiveFileIntent.parse("Replace the search text with text copy dot txt"))
    }

    func testExplicitWebAndMusicTargetsStillWork() throws {
        let url = "https://studio.example.org/scores/track.wav"
        XCTAssertEqual(try CommandIntent.parse("Open " + url), .website(url: url, instruction: nil))
        XCTAssertNil(try DocumentOpeningRequest.parse("Open " + url))
        let web = "Open the website https://studio.example.org/manual.pdf"
        XCTAssertNil(try DocumentOpeningRequest.parse(web))
        XCTAssertEqual(try LiveRequest.site(web)?.address, "https://studio.example.org/manual.pdf")
        XCTAssertEqual(try LiveRequest.site("Play arcade.example")?.address, "https://arcade.example")
        XCTAssertEqual(try LiveRequest.site("Play the game Sky Trail")?.name, "Sky Trail")
        XCTAssertEqual(
            try MusicRequest.parse("Play Rain and Snow by AC/DC on Apple Music"),
            MusicRequest(service: .music, title: "Rain and Snow", artist: "AC/DC"))
        XCTAssertEqual(
            try MusicRequest.parse("Play “Come and Read” by Friends on Spotify")?.title, "Come and Read")
    }
}
