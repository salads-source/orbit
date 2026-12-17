import Foundation
import OrbitCore
import PDFKit
import XCTest

@testable import OrbitUI

final class PDFReaderTests: XCTestCase {
    func testNamedApplicationAndLocalReaderStayDistinct() throws {
        for name in [
            "Open Cobalt.pdf", "Open the PDF called Cobalt", "Open this PDF", "Review Cobalt dot PDF",
            "Open Cobalt in PDF Reader", "Read the PDF named Cobalt",
        ] {
            let item = try XCTUnwrap(DocumentOpeningRequest.parse(name), name)
            XCTAssertEqual(item.application, .reader, name)
            XCTAssertEqual(item.search.extensions, ["pdf"])
            if name != "Open this PDF" {
                XCTAssertTrue(item.matchesExactly("Cobalt.pdf"), name)
            } else {
                XCTAssertTrue(item.search.words.isEmpty)
            }
        }
        for name in ["Open Cobalt.pdf in Preview", "Find the PDF called Cobalt and open it in Preview"] {
            XCTAssertEqual(try DocumentOpeningRequest.parse(name)?.application, .preview)
        }
        XCTAssertNil(try DocumentOpeningRequest.parse("Open https://www.example.org/file.pdf"))
        XCTAssertThrowsError(try DocumentOpeningRequest.parse("Open Cobalt.pdf in TextEdit"))
        XCTAssertThrowsError(try DocumentOpeningRequest.parse("Read Cobalt.pdf in Preview"))
        XCTAssertThrowsError(try DocumentOpeningRequest.parse("Open this PDF and then share it"))
    }

    func testVoiceAndTypeControlsNeedAnExplicitTargetOrPin() throws {
        XCTAssertEqual(try PDFCommand.parse("In this PDF, go to page three", pinned: false), .jump(3))
        XCTAssertEqual(try PDFCommand.parse("Scroll the PDF down", pinned: false), .move(1))
        XCTAssertEqual(try PDFCommand.parse("scroll up", pinned: true), .move(-1))
        XCTAssertEqual(
            try PDFCommand.parse("Highlight “only this.”", pinned: true), .exact("only this."))
        XCTAssertEqual(
            try PDFCommand.parse("Highlight a delivery date", pinned: true), .passage("a delivery date"))
        XCTAssertEqual(
            try PDFCommand.parse("Summarize this page", pinned: true), .question("Summarize this page"))
        XCTAssertEqual(
            try PDFCommand.parse("On this page, which train is late?", pinned: true),
            .question("On this page, which train is late"))
        XCTAssertNil(try PDFCommand.parse("On this page, which train is late?", pinned: false))
        for command in ["scroll up", "next page", "Highlight a delivery date", "What is on this page?"] {
            XCTAssertNil(try PDFCommand.parse(command, pinned: false))
        }
        for command in ["Open a website", "Show Mail", "Open another PDF", "what is on my screen?"] {
            XCTAssertNil(try PDFCommand.parse(command, pinned: true))
        }
        XCTAssertThrowsError(try PDFCommand.parse("Go to page 3 and email it", pinned: true))
        XCTAssertEqual(
            try PDFCommand.parse("Explain the deadline", pinned: true), .question("Explain the deadline")
        )
        for command in [
            "Scroll down and send it", "Scroll down twice", "What is on page 2?", "Clear my highlights",
        ] {
            XCTAssertThrowsError(try PDFCommand.parse(command, pinned: true))
        }
        XCTAssertThrowsError(try PDFCommand.parse("highlight “no” or “yes”", pinned: true))
    }

    func testWholeDocumentCoverageIsAnExplicitChoice() throws {
        let whole = "Summarize the entire PDF"
        XCTAssertEqual(try PDFCommand.parse(whole, pinned: false), .question(whole, coverage: .document))
        for input in ["Summarize this page", "Summarize this PDF", "What does “the whole PDF” mean"] {
            XCTAssertEqual(try PDFCommand.parse(input, pinned: true), .question(input, coverage: .page))
        }
        XCTAssertEqual(try PDFCommand.parse("Highlight “all pages”", pinned: true), .exact("all pages"))
        XCTAssertEqual(
            try PDFCommand.parse("Across this PDF, highlight the final deadline", pinned: true),
            .passage("the final deadline", coverage: .document))
        XCTAssertEqual(
            try PDFCommand.parse("In the entire document, highlight “final deadline”", pinned: true),
            .exact("final deadline", coverage: .document))
        XCTAssertFalse(
            PDFCommand.recognizesSpeech(
                "What time is dinner?", pinned: true, spoken: "What time is dinner?"))
        XCTAssertTrue(
            PDFCommand.recognizesSpeech(
                "What time is dinner?", pinned: true, spoken: "Hey Orbit, what time is dinner?"))
    }

    func testArticleIsPartOfTheFilenameUnlessExplicitlyDescribingAType() throws {
        for (phrase, full, shorter) in [
            ("Open The Tempest.pdf", "The Tempest.pdf", "Tempest.pdf"),
            ("Open A Project dot PDF", "A Project.pdf", "Project.pdf"),
            ("open My Record.txt in TextEdit", "My Record.txt", "Record.txt"),
            ("Open The Tempest in Preview", "The Tempest.pdf", "Tempest.pdf"),
        ] {
            let request = try XCTUnwrap(DocumentOpeningRequest.parse(phrase))
            XCTAssertTrue(request.matchesExactly(full), phrase)
            XCTAssertFalse(request.matchesExactly(shorter), phrase)
        }
    }

    func testExportCannotReplaceNewFilesOrFollowAChangedDirectory() throws {
        let folder = try DocumentFixtures.root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "Output.pdf")
        let data = Data("%PDF-test".utf8)
        let staged = try PDFExport.stage(data, at: target)
        let human = Data("new work".utf8)
        try human.write(to: target, options: .withoutOverwriting)
        XCTAssertThrowsError(try staged.publish())
        XCTAssertEqual(try Data(contentsOf: target), human)
        XCTAssertThrowsError(try PDFExport.stage(data, at: folder.appending(path: "Wrong.txt")))
        let child = folder.appending(path: "Children", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let replaced = try PDFExport.stage(data, at: child.appending(path: "Paper.pdf"))
        try FileManager.default.moveItem(at: child, to: folder.appending(path: "Original"))
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertThrowsError(try replaced.publish())
        XCTAssertFalse(FileManager.default.fileExists(atPath: child.appending(path: "Paper.pdf").path))
    }
}

#if DEBUG && ORBIT_ENGINE_TEST
    @MainActor final class PDFReaderEngineTests: XCTestCase {
        private func session(patterns: String = "", _ work: (Studio, URL, Data) async throws -> Void)
            async throws
        {
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let dir = root.appending(path: "Papers", directoryHint: .isDirectory)
            let state = root.appending(path: "Engine", directoryHint: .isDirectory)
            for folder in [dir, state] {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }
            let app = Studio(testDirectory: state)
            let original = try Data(
                contentsOf: app.config.projectRoot.appending(path: "fixtures/desktop/reader/Seabird.pdf")
            )
            let file = dir.appending(path: "Workshop plan.pdf")
            try original.write(to: file, options: .withoutOverwriting)
            app.preferences.onboarded = true
            app.preferences.startMode = .background
            app.preferences.localOnly = false
            app.preferences.provider = .openai
            // No credentials or network. These tests stop before an approved send.
            var profile = Profile()
            profile.model = "fixture"
            profile.approvedEndpoint = profile.destination(.openai)
            app.preferences.profiles = [.openai: profile]
            app.customPatterns = patterns
            app.environment.installed = { _ in
                XCTFail("App launch"); throw CancellationError()
            }
            app.environment.foreground = {
                XCTFail("Foreground access"); throw CancellationError()
            }
            await app.connect()
            do {
                guard app.connection == .online else { throw UserIssue("Engine offline") }
                app.newAgent()
                app.live.start(app, listen: false, window: false, lookup: false)
                try await send("Please open Workshop plan.pdf", app)
                XCTAssertEqual(app.documents.application, .reader)
                XCTAssertNil(app.reader.grant)
                try await app.documents.selectFolder(dir, reuse: false, studio: app)
                XCTAssertNil(app.reader.grant)
                let match = try XCTUnwrap(app.documents.matches?.first)
                try await app.documents.openReviewed(match, studio: app)
                XCTAssertNil(app.documents.folder)
                XCTAssertTrue(app.reader.pinned)
                XCTAssertEqual(app.reader.pageCount, 3)
                XCTAssertEqual(app.reader.page, 1)
                try await work(app, file, original)
                app.live.stop(app)
                XCTAssertFalse(app.reader.visible)
                XCTAssertNil(app.reader.marked)
                XCTAssertNil(app.reader.pending)
                XCTAssertFalse(app.reader.pinned)
                XCTAssertTrue(app.snapshot.tasks.isEmpty)
            } catch {
                app.live.stop(app)
                await app.shutdown()
                throw error
            }
            await app.shutdown()
        }

        private func send(_ input: String, _ app: Studio) async throws {
            app.draft = input
            app.submit()
            for _ in 0..<500 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
            if let issue = app.problem { throw UserIssue(issue) }
            XCTAssertFalse(app.launching)
        }

        func testPageHighlightSaveAndSameSessionControls() async throws {
            try await session { app, url, original in
                try await send("Scroll down", app)
                XCTAssertEqual(app.reader.page, 2)
                XCTAssertEqual(app.reader.grant?.window.displays(page: 2), true)
                try await send("Highlight “The shuttle to the station departs at six on Friday.”", app)
                let data = try XCTUnwrap(app.reader.marked)
                XCTAssertTrue(app.reader.unsaved)
                let document = try XCTUnwrap(PDFDocument(data: data))
                XCTAssertEqual(document.page(at: 1)?.annotations.count, 1)
                XCTAssertEqual(document.page(at: 0)?.annotations.count, 0)
                XCTAssertEqual(document.page(at: 2)?.annotations.count, 0)
                try await send("Next page", app)
                XCTAssertEqual(app.reader.page, 3)
                try await send(#"Highlight "Stack the boxes beside the reception desk.""#, app)
                let copy = url.deletingLastPathComponent().appending(path: "Revised.pdf")
                try await app.reader.export(to: copy, studio: app)
                XCTAssertFalse(app.reader.unsaved)
                XCTAssertEqual(try Data(contentsOf: url), original)
                let second = try XCTUnwrap(PDFDocument(url: copy))
                XCTAssertEqual(second.page(at: 1)?.annotations.count, 1)
                XCTAssertEqual(second.page(at: 2)?.annotations.count, 1)
                var info = stat()
                XCTAssertEqual(stat(copy.path, &info), 0)
                XCTAssertEqual(info.st_mode & 0o077, 0)
                do {
                    try await app.reader.export(to: url, studio: app)
                    XCTFail("Original overwritten")
                } catch {}
                XCTAssertEqual(try Data(contentsOf: url), original)
                try await send("Close PDF", app)
                XCTAssertFalse(app.reader.visible)
                XCTAssertTrue(app.live.active)
            }
        }

        func testExactQuoteAcrossDocumentMovesToVerifiedPageAndRejectsRepeatedFooter() async throws {
            try await session { app, file, original in
                let initial = app.reader.turn
                let source = try await PDFSource.open(data: original)
                do {
                    _ = try await source.locate("Synthetic document for local testing", in: 1...3)
                    XCTFail("A repeated phrase must not choose the first page")
                } catch PDFSourceError.ambiguous {}
                try await send(
                    "Across the whole PDF, highlight “The shuttle to the station departs at six on Friday.”",
                    app)
                XCTAssertEqual(app.reader.page, 2)
                XCTAssertEqual(app.reader.grant?.window.displays(page: 2), true)
                XCTAssertNotEqual(initial, app.reader.turn)
                let data = try XCTUnwrap(app.reader.marked)
                let document = try XCTUnwrap(PDFDocument(data: data))
                XCTAssertEqual((0..<3).map { document.page(at: $0)?.annotations.count }, [0, 1, 0])
                XCTAssertNil(app.reader.pending)
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertEqual(try Data(contentsOf: file), original)
            }
        }

        func testWholeDocumentReviewIncludesEveryPageOnceAndNoFilename() async throws {
            try await session { app, file, _ in
                try await send("Summarize the entire PDF", app)
                let plan = try XCTUnwrap(app.reader.pending)
                XCTAssertEqual(plan.pages, 1...3)
                XCTAssertEqual(plan.contentLabel, "all 3 pages")
                for title in ["Before you arrive", "Revised handover", "Closing checklist"] {
                    XCTAssertEqual(plan.evidence.components(separatedBy: title).count, 2)
                }
                XCTAssertFalse(plan.evidence.contains(file.lastPathComponent))
                XCTAssertEqual(app.reader.page, 1)
                XCTAssertEqual(app.reader.spentCalls, 0)
            }
        }

        func testSensitiveTextOnAnotherPageStopsFullDocumentBeforeReview() async throws {
            try await session(patterns: "DELIVERY Bring") { app, _, _ in
                do {
                    try await send("Across this PDF, highlight the delivery deadline", app)
                    XCTFail("Protected second page must block the full document")
                } catch {}
                XCTAssertNil(app.reader.pending)
                XCTAssertNil(app.reader.marked)
                XCTAssertNil(app.reader.response)
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertEqual(app.reader.page, 1)
            }
        }

        func testPinDoesNotTurnAmbientQuestionsIntoDocumentInstructions() async throws {
            try await session { app, _, _ in
                let scope = CommandScope(app)
                app.receiveSpeech(
                    .final("What time is dinner?", confident: true, latencyMs: 8), mode: .continuous,
                    initial: scope)
                XCTAssertTrue(app.draft.isEmpty)
                XCTAssertFalse(app.launching)
                XCTAssertNil(app.reader.pending)
                app.receiveSpeech(
                    .final("Orbit, what time is dinner?", confident: true, latencyMs: 8),
                    mode: .continuous, initial: scope)
                XCTAssertEqual(app.draft.lowercased(), "what time is dinner?")
                XCTAssertEqual(app.reader.spentCalls, 0)
            }
        }

        func testPlannerMustUseOnlyReviewedPageAndRecheckBeforeKeychain() async throws {
            try await session { app, url, original in
                try await send("Go to page two", app)
                try await send("Highlight the day and time of the delivery.", app)
                let plan = try XCTUnwrap(app.reader.pending)
                XCTAssertEqual(plan.operation, .passage)
                XCTAssertEqual(plan.pages, 2...2)
                XCTAssertEqual(plan.contentLabel, "page 2")
                XCTAssertTrue(plan.evidence.contains("Revised handover"))
                XCTAssertFalse(plan.evidence.contains("Closing checklist"))
                XCTAssertFalse(plan.evidence.contains("Workshop plan"))
                XCTAssertFalse(plan.evidence.contains(url.path))
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertFalse(app.reader.unsaved)
                try original.write(to: url, options: .atomic)
                do {
                    try await app.reader.approve(plan.id, studio: app)
                    XCTFail("Stale receipt accepted")
                } catch {}
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertNil(app.reader.pending)
                XCTAssertFalse(app.reader.visible)
                XCTAssertNil(app.reader.marked)
            }
        }

        func testBlockedMarkerCannotReachPlannerOrPreview() async throws {
            try await session(patterns: "Amber Studio") { app, _, _ in
                try await send("Next page", app)
                do {
                    try await send("Summarize this page", app)
                    XCTFail("Custom privacy marker was overlooked.")
                } catch {}
                XCTAssertNil(app.reader.pending)
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertNil(app.reader.response)
                XCTAssertNil(app.pendingRemote)
            }
        }

        func testTypedChangeAndRevocationInvalidateApproval() async throws {
            try await session { app, _, _ in
                try await send("Highlight the relevant meeting location", app)
                let plan = try XCTUnwrap(app.reader.pending)
                app.preferences.readOnly = true
                do {
                    try await app.reader.approve(plan.id, studio: app)
                    XCTFail("Revoked permission accepted")
                } catch {}
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertNil(app.reader.marked)
                app.live.stop(app)
                XCTAssertNil(app.reader.grant)
            }
        }

        func testStaleSpeechAndDismissalCannotReadAnotherPageOrTarget() async throws {
            try await session { app, _, _ in
                let before = CommandScope(app)
                try await send("Next page", app)
                XCTAssertNotEqual(before.readerTurn, app.reader.turn)
                app.receiveSpeech(.partial("Scroll down"), mode: .continuous, initial: before)
                XCTAssertTrue(app.voiceTranscript.isEmpty)
                app.receiveSpeech(
                    .final("Scroll down", confident: true, latencyMs: 7), mode: .continuous,
                    initial: before)
                XCTAssertFalse(app.launching)
                XCTAssertEqual(app.reader.page, 2)
                XCTAssertTrue(app.draft.isEmpty)
                try await send("Explain the deadline", app)
                let plan = try XCTUnwrap(app.reader.pending)
                app.reader.grant?.window.onDismiss?()
                XCTAssertFalse(app.reader.visible)
                XCTAssertNil(app.reader.pending)
                XCTAssertTrue(app.draft.isEmpty)
                do {
                    try await app.reader.approve(plan.id, studio: app)
                    XCTFail("A closed document cannot be disclosed")
                } catch {}
                app.receiveSpeech(
                    .final("Scroll down", confident: true, latencyMs: 8), mode: .continuous,
                    initial: plan.scope)
                XCTAssertFalse(app.launching)
                XCTAssertTrue(app.draft.isEmpty)
            }
        }

        func testWindowCloseKeepsOnlyUnsavedDraftAndRevokesPendingRequest() async throws {
            try await session { app, url, original in
                try await send("Go to page 2", app)
                try await send("Highlight “The shuttle to the station departs at six on Friday.”", app)
                try await send("What is the handover time?", app)
                let offer = try XCTUnwrap(app.reader.pending)
                app.reader.dismissWindow(app)
                XCTAssertTrue(app.reader.unsaved)
                XCTAssertFalse(app.reader.pinned)
                XCTAssertFalse(app.reader.canSave(app))
                XCTAssertFalse(app.reader.needsReview)
                XCTAssertNil(app.reader.pending)
                try await send("Show PDF", app)
                XCTAssertTrue(app.reader.pinned)
                XCTAssertNotEqual(offer.scope.readerTurn, app.reader.turn)
                do {
                    try await app.reader.approve(offer.id, studio: app)
                    XCTFail("A cancelled approval cannot be reused after reopening the panel")
                } catch {}
                XCTAssertEqual(app.reader.markCount, 1)
                XCTAssertEqual(try Data(contentsOf: url), original)
                app.reader.close(app)
            }
        }

        func testCustomPatternAcrossAdjacentLinesPreventsReview() async throws {
            try await session(patterns: "DELIVERY Bring") { app, _, _ in
                try await send("Next page", app)
                do {
                    try await send("Summarize this page", app)
                    XCTFail("A cross-line restriction must block disclosure")
                } catch {}
                XCTAssertNil(app.reader.pending)
                XCTAssertEqual(app.reader.spentCalls, 0)
                XCTAssertNil(app.reader.response)
            }
        }
    }
#endif
