#if DEBUG && ORBIT_ENGINE_TEST
    import AppKit
    import CoreText
    import OrbitCore
    import PDFKit
    import XCTest

    @testable import OrbitUI

    /// Deterministic typed commands and explicit file choices. The local engine,
    /// PDF reader and exported annotations are real. Only the opt-in variant
    /// sends the generated, reviewed export to an already running Preview.
    @MainActor final class VerifiedCopyWorkflowTests: XCTestCase {
        private func makePDF(_ pages: [[String]]) throws -> Data {
            let bytes = NSMutableData()
            let sink = try XCTUnwrap(CGDataConsumer(data: bytes))
            var box = CGRect(x: 0, y: 0, width: 490, height: 330)
            let context = try XCTUnwrap(CGContext(consumer: sink, mediaBox: &box, nil))
            for lines in pages {
                context.beginPDFPage(nil)
                for (index, line) in lines.enumerated() {
                    let string = NSAttributedString(
                        string: line, attributes: [.font: NSFont.systemFont(ofSize: 14)])
                    context.textPosition = CGPoint(x: 30, y: 280 - 28 * index)
                    CTLineDraw(CTLineCreateWithAttributedString(string), context)
                }
                context.endPDFPage()
            }
            context.closePDF()
            return bytes as Data
        }

        private func send(_ request: String, to app: Studio) async throws {
            app.draft = request
            app.submit()
            for _ in 0..<500 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
            if let issue = app.problem { throw UserIssue(issue) }
            XCTAssertFalse(app.launching)
            XCTAssertNil(app.pendingRemote)
            XCTAssertEqual(app.reader.spentCalls, 0)
        }

        private func open(_ file: URL, in app: Studio) async throws {
            try await send("Open \(file.lastPathComponent)", to: app)
            XCTAssertEqual(app.documents.application, .reader)
            try await app.documents.selectFolder(
                file.deletingLastPathComponent(), reuse: false, studio: app)
            XCTAssertNil(app.reader.grant)
            let match = try XCTUnwrap(
                app.documents.matches?.first { $0.relative == file.lastPathComponent })
            try await app.documents.openReviewed(match, studio: app)
            XCTAssertNil(app.documents.folder)
            XCTAssertTrue(app.reader.pinned)
            XCTAssertEqual(app.reader.pageCount, 4)
            XCTAssertEqual(app.reader.page, 1)
        }

        private func checkHighlight(_ document: PDFDocument, phrase: String) throws {
            XCTAssertEqual(document.pageCount, 4)
            XCTAssertEqual((0..<4).map { document.page(at: $0)?.annotations.count }, [0, 0, 1, 0])
            let page = try XCTUnwrap(document.page(at: 2))
            let note = try XCTUnwrap(page.annotations.first)
            XCTAssertEqual(note.type, "Highlight")
            XCTAssertEqual(note.quadrilateralPoints?.count, 8)
            XCTAssertNil(note.userName)
            XCTAssertNil(note.contents)
            let excerpt = try XCTUnwrap(page.selection(for: note.bounds)?.string)
            XCTAssertEqual(excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " "), phrase)
        }

        func testReviewMultilineCopyReopenAndRejectReplacedSource() async throws {
            try await reviewCopy(preview: nil)
        }

        func testExternalPreviewHandoff() async throws {
            guard ProcessInfo.processInfo.environment["ORBIT_PREVIEW_TEST"] == "handoff" else {
                throw XCTSkip("Opt in to one background handoff to an idle Preview.")
            }
            let target = try CommandEnvironment.app(at: DocumentOpeningPreview.url)
            guard let pid = target.pid, let process = NSRunningApplication(processIdentifier: pid),
                !process.isActive, !process.isTerminated
            else { throw XCTSkip("Preview must already be running in the background.") }
            try await reviewCopy(preview: target)
        }

        private func handoff(_ data: Data, to preview: CommandApp, in app: Studio) async throws {
            let folder = try DocumentFixtures.root()
            let pdf = folder.appending(path: "Orbit reviewed route.pdf")
            var attempted = false
            // Keep just the synthetic PDF once sent. Never close a user's viewer or
            // remove an open document, even if the handoff result is uncertain.
            defer { if !attempted { try? FileManager.default.removeItem(at: folder) } }
            try data.write(to: pdf, options: .withoutOverwriting)
            let pid = try XCTUnwrap(preview.pid)
            let process = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
            app.environment.installed = { name in
                guard name == "Preview" else { throw DocumentFolder.stale }
                return try CommandEnvironment.app(at: DocumentOpeningPreview.url)
            }
            app.documents.testDelivery = { file, target in
                guard !attempted, file.application == .preview, target == preview,
                    file.url.path == pdf.path, !process.isTerminated, !process.isActive
                else { throw DocumentFolder.stale }
                attempted = true
                let receiver = try await DocumentOpeningPreview.send(file, app: target)
                try file.validate()
                XCTAssertEqual(receiver, pid)
                print("ORBIT_HANDOFF delivered=Preview pid=\(receiver) synthetic=\(pdf.path)")
                // NSWorkspace acknowledgement alone cannot verify a window.
                // This variant never inspects other apps' Accessibility trees.
                return false
            }
            defer { app.documents.testDelivery = nil }
            try await send("Open \(pdf.lastPathComponent) in Preview", to: app)
            guard app.documents.application == .preview else { throw DocumentFolder.stale }
            try await app.documents.selectFolder(folder, reuse: false, studio: app)
            let matches = try XCTUnwrap(app.documents.matches)
            guard !attempted, matches.count == 1, let match = matches.first,
                match.relative == pdf.lastPathComponent
            else { throw DocumentFolder.stale }
            try await app.documents.openReviewed(match, studio: app)
            XCTAssertTrue(attempted)
            XCTAssertNil(app.documents.folder)
            XCTAssertTrue(app.documents.status?.contains("Document unverified") == true)
            try await Task.sleep(for: .seconds(1))
            XCTAssertFalse(process.isTerminated)
            XCTAssertFalse(process.isActive)
            XCTAssertEqual(try Data(contentsOf: pdf), data)
        }

        private func reviewCopy(preview: CommandApp?) async throws {
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let papers = root.appending(path: "Dispatch", directoryHint: .isDirectory)
            let state = root.appending(path: "Engine", directoryHint: .isDirectory)
            for dir in [papers, state] {
                try FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let original = papers.appending(path: "Dock plan.pdf")
            let copy = papers.appending(path: "Reviewed route.pdf")
            let blocked = papers.appending(path: "Another copy.pdf")
            let lot = String("ABCDEFGHJKLMNPQRSTUVWXYZ".shuffled().prefix(6))
            let instruction = "Take lot \(lot) to the west dock"
            let deadline = "by noon on Thursday."
            let phrase = "\(instruction) \(deadline)"
            let bytes = try makePDF([
                ["Old plan", instruction, "by noon on Tuesday."],
                ["Packing list", "Check the labels."],
                ["Revised plan", instruction, deadline, "Keep this note."],
                ["Return route", "Collect empty crates."],
            ])
            try bytes.write(to: original, options: .withoutOverwriting)
            let app = Studio(testDirectory: state)
            app.preferences.onboarded = true
            app.preferences.provider = .mock
            app.preferences.localOnly = true
            app.preferences.startMode = .background
            app.environment.installed = { _ in
                XCTFail("App lookup"); throw CancellationError()
            }
            app.environment.foreground = {
                XCTFail("Foreground access"); throw CancellationError()
            }
            await app.connect()
            do {
                guard app.connection == .online else { throw UserIssue("Engine offline") }
                app.newAgent()
                app.live.start(app, listen: false, window: false, lookup: false)
                let session = try XCTUnwrap(app.live.id)
                try await open(original, in: app)
                try await send("Next page", to: app)
                XCTAssertEqual(app.reader.page, 2)
                try await send("Across the whole PDF, highlight “\(phrase)”", to: app)
                XCTAssertEqual(app.reader.page, 3)
                XCTAssertEqual(app.reader.grant?.window.displays(page: 3), true)
                XCTAssertTrue(app.reader.unsaved)
                let draft = try XCTUnwrap(app.reader.grant?.window.view.document)
                try checkHighlight(draft, phrase: phrase)
                try await send("Save a highlighted copy", to: app)
                XCTAssertTrue(app.reader.canSave(app))
                XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
                try await app.reader.export(to: copy, studio: app)
                XCTAssertTrue(app.reader.saved)
                try await send("Close PDF", to: app)
                XCTAssertNil(app.reader.grant)
                try checkHighlight(XCTUnwrap(PDFDocument(url: copy)), phrase: phrase)
                XCTAssertEqual(try Data(contentsOf: original), bytes)

                // A new inode at the same path invalidates even a byte-identical copy.
                let exported = try Data(contentsOf: copy)
                try await open(copy, in: app)
                try await send("Go to page four", to: app)
                try await send("Highlight “Collect empty crates.”", to: app)
                XCTAssertTrue(app.reader.canSave(app))
                try exported.write(to: copy, options: .atomic)
                do {
                    try await app.reader.export(to: blocked, studio: app)
                    XCTFail("Published a draft after its source changed")
                } catch let issue as UserIssue {
                    XCTAssertEqual(issue.message, DocumentFolder.stale.message)
                }
                XCTAssertNil(app.reader.grant)
                XCTAssertNil(app.reader.marked)
                XCTAssertFalse(FileManager.default.fileExists(atPath: blocked.path))
                XCTAssertEqual(try Data(contentsOf: copy), exported)
                XCTAssertEqual(try Data(contentsOf: original), bytes)
                if let preview {
                    try await handoff(exported, to: preview, in: app)
                }
                XCTAssertEqual(app.live.id, session)
                XCTAssertTrue(app.snapshot.tasks.isEmpty)
            } catch {
                app.live.stop(app)
                await app.shutdown()
                throw error
            }
            app.live.stop(app)
            await app.shutdown()
        }
    }
#endif
