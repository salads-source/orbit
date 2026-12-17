import OrbitCore
import XCTest

@testable import OrbitUI

final class LiveFilesIntentTests: XCTestCase {
    func testOneLocalChangePreservesNamesAndContent() throws {
        let cases = [
            (
                "Create a text file named Itinerary.md with text Pier 3!",
                "Create Itinerary.md with text Pier 3!"
            ),
            (
                "Please edit the file notes.txt with text New version.",
                "Replace notes.txt with text New version."
            ),
            (
                "Replace draft.txt with text This is a new line.",
                "Replace draft.txt with text This is a new line."
            ),
            (
                #"Rename "Go to bed.txt" TO "Time to sleep.txt""#,
                #"Move "Go to bed.txt" to "Time to sleep.txt""#
            ),
            ("Move a.csv to Journal/b.csv", "Move a.csv to Journal/b.csv"),
            ("Move a.csv into Journal", "Move a.csv to Journal/a.csv"),
            ("Rename list.txt to names.txt.", "Move list.txt to names.txt"),
            ("Trash Incoming/list.txt", "Trash Incoming/list.txt"),
            ("Move the file called Old letter.txt to Orbit Trash", "Trash Old letter.txt"),
        ]
        for (request, expected) in cases {
            XCTAssertEqual(
                try LiveFileIntent.parse(request), .change(try FileInstruction(expected)), request)
        }
        XCTAssertEqual(try LiveFileIntent.parse("Undo my last file change"), .undo)
        guard case .change(let blank) = try LiveFileIntent.parse("Create a file called Notes.txt") else {
            return XCTFail("An exact empty text file still requires review.")
        }
        XCTAssertEqual(blank.destination, "Notes.txt")
        XCTAssertEqual(blank.text, "")
    }

    func testOtherLocalAndBrowserCommandsAreLeftAlone() throws {
        for text in [
            "Move up", "Move left", "Move the cursor to the button", "Rename this tab to Reading",
            "Replace the search text", "Replace the search text with text Apples",
            "Read my recipes file", "Find the newest report.pdf", "Show the files in the folder",
            "Open notes.txt in TextEdit", "Which file contains a lot of errors?",
            "Create a new tab", "Click Delete", "Undo", "Press the trash button",
            "Draft an email based on report.txt", "Play a song by the band Filter",
        ] { XCTAssertNil(try LiveFileIntent.parse(text), text) }
    }

    func testUnclearOrUnsafeNamesCannotFallThroughToAnotherTool() {
        for text in [
            "Move notes.txt", "Rename the file", "Move a.txt to Archive", "Trash all files",
            "Trash this file", "Move ../notes.txt to Keeper/notes.txt", "Trash ~/one.txt",
            "Rename a.txt to ../b.txt", "Replace .config with text New",
            "Create /private/tmp/notes.txt with text Outside", "Create notes.txt with text ",
            "Move a.csv to A.csv and then delete b.csv", "Create Journal/*.txt with text Bad",
            "Trash Orbit Trash/b.txt", "Rename first.txt to second.txt and open third.txt",
            "Trash first.txt and second.txt", "Create Meeting.txt in Downloads with text Hello",
            "Replace file one.txt or two.txt with text None", "Move a.txt and b.txt into Archive",
            "Delete notes.txt", "Copy notes.txt to Extras/a.txt", "Edit notes.txt",
            "Trash \u{202e}misleading.txt", "Trash newest file in Documents",
        ] { XCTAssertThrowsError(try LiveFileIntent.parse(text), text) }
    }
}
