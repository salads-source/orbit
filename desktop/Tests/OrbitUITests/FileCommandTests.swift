import Foundation
import OrbitAudio
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class FileCommandTests: XCTestCase {
    func testOneLocalChangeAtATime() throws {
        let move = try FileInstruction(" Move notes.txt to Archive/notes.txt ")
        XCTAssertEqual(move.operation, .move)
        XCTAssertEqual(move.source, "notes.txt")
        XCTAssertEqual(move.destination, "Archive/notes.txt")
        let rename = try FileInstruction(#"rename "Go to bed.txt" TO "Time to sleep.txt""#)
        XCTAssertEqual(rename.source, "Go to bed.txt")
        XCTAssertEqual(rename.destination, "Time to sleep.txt")
        let create = try FileInstruction("Create notes.txt with text Hello, World!")
        XCTAssertEqual(create.operation, .create)
        XCTAssertEqual(create.destination, "notes.txt")
        XCTAssertEqual(create.text, "Hello, World!")
        let edit = try FileInstruction("REPLACE chapter one.txt with text A sentence with text here.")
        XCTAssertEqual(edit.operation, .edit)
        XCTAssertEqual(edit.source, "chapter one.txt")
        XCTAssertEqual(edit.text, "A sentence with text here.")
        let trash = try FileInstruction("Trash old letter.txt")
        XCTAssertEqual(trash.operation, .trash)
        XCTAssertEqual(trash.source, "old letter.txt")
    }

    func testRejectsAmbiguousCommandsAndPathsOutsideTheGrant() {
        for phrase in [
            "Copy notes.txt to here", "Rename file to other to another", "Move A to A",
            "Move A to Orbit Trash", "Move missing", "Move a and then b to c",
            "Move /absolute to relative", "Replace ../outside with text Example",
            "Trash ~/name", "Trash dir/..", "Trash .", "Trash .//file",
            "Trash folder/", "Trash https://example.invalid", "Trash \u{202e}secret",
            "Create notes.txt", "Create file with text   ", "Delete a", "Trash \"broken",
            "Move a\nto b", "Trash " + String(repeating: "A", count: 257),
        ] {
            XCTAssertThrowsError(try FileInstruction(phrase)) { error in
                XCTAssertFalse(error.localizedDescription.contains("secret"))
            }
        }
    }

    func testFileDictationOnlyFillsItsOwnLocalEditor() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.connection = .online
        studio.preferences.localOnly = false
        studio.appleSpeechNetwork = true
        studio.preferences.sendDictation = true
        studio.preferences.provider = .openai
        studio.draft = "A different draft"
        XCTAssertFalse(studio.fileSpeechConfiguration.appleNetwork)
        let current = FileCommandDraft()
        let old = FileCommandDraft()
        studio.fileVoice = current
        studio.receiveFileSpeech(.partial("Move a"), field: current)
        XCTAssertEqual(current.partial, "Move a")
        XCTAssertTrue(current.line.isEmpty)
        studio.receiveFileSpeech(.final("Trash old", confident: true, latencyMs: 2), field: old)
        XCTAssertTrue(old.line.isEmpty)
        XCTAssertTrue(studio.fileVoice === current)
        studio.receiveFileSpeech(.final("Move a to b", confident: true, latencyMs: 11), field: current)
        XCTAssertEqual(try FileInstruction(current.line).destination, "b")
        XCTAssertNil(studio.fileVoice)
        XCTAssertTrue(current.partial.isEmpty)
        XCTAssertEqual(studio.lastVoiceMS, 11)
        XCTAssertEqual(studio.draft, "A different draft")
        XCTAssertTrue(studio.voiceTranscript.isEmpty)
        XCTAssertNil(studio.activeCommand)
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertFalse(studio.launching)
    }

    func testCancellationAndReadOnlyDropLateResults() {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.connection = .online
        let current = FileCommandDraft()
        studio.fileVoice = current
        studio.receiveFileSpeech(.partial("Move a"), field: current)
        studio.cancelVoice()
        studio.receiveFileSpeech(.final("Move a to b", confident: true, latencyMs: 0), field: current)
        XCTAssertTrue(current.line.isEmpty && current.partial.isEmpty)
        studio.fileVoice = current
        studio.preferences.readOnly = true
        studio.receiveFileSpeech(.final("Trash old", confident: true, latencyMs: 0), field: current)
        XCTAssertTrue(current.line.isEmpty)
        XCTAssertNil(studio.fileVoice)
    }

    func testClosingTheWorkspaceRetiresFileInputEvenWhenTheWindowIsRetained() {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.connection = .online
        studio.page = .library
        studio.libraryTab = 2
        let session = studio.librarySession
        let draft = FileCommandDraft()
        studio.fileVoice = draft
        studio.receiveFileSpeech(.partial("Move local file"), field: draft)
        studio.closedWorkspace()
        XCTAssertNotEqual(session, studio.librarySession)
        XCTAssertEqual(studio.page, .agents)
        XCTAssertNil(studio.fileVoice)
        studio.receiveFileSpeech(.final("Move a to b", confident: true, latencyMs: 0), field: draft)
        XCTAssertTrue(draft.line.isEmpty && draft.partial.isEmpty)
    }
}
