#if DEBUG && ORBIT_ENGINE_TEST
    import AppKit
    import OrbitCore
    import SwiftUI
    import XCTest
    @testable import OrbitUI

    /// Real Live routing, IPC, directory walk and HMAC verification against
    /// an isolated engine. Only the last NSWorkspace handoff is replaced.
    @MainActor final class DocumentOpeningEngineTests: XCTestCase {
        private func fixture(
            patterns: String = "", _ body: (Studio, URL) async throws -> Void
        ) async throws {
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appending(path: "Papers")
            let engine = root.appending(path: "Engine")
            for url in [folder, engine] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let studio = Studio(testDirectory: engine)
            studio.preferences.onboarded = true
            studio.preferences.startMode = .background
            studio.customPatterns = patterns
            studio.environment.foreground = {
                XCTFail("Document commands must never inspect another application.")
                throw DocumentFolder.stale
            }
            studio.environment.installed = {
                let app = try XCTUnwrap(DocumentOpeningRequest.Application(rawValue: $0))
                return CommandApp(
                    name: app.rawValue, bundle: app.bundle, url: app.url, pid: nil)
            }
            studio.documents.testDelivery = { _, _ in
                XCTFail("Unapproved document dispatch")
                return false
            }
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Engine unavailable") }
                studio.newAgent()
                studio.live.start(studio, listen: false, window: false, lookup: false)
                XCTAssertTrue(studio.live.active)
                try await body(studio, folder)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                XCTAssertNil(studio.pendingRemote)
            } catch {
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }

        func testEndLiveClearsOnlyThePendingDocumentDraft() async throws {
            try await fixture { studio, _ in
                let name = "Open Plan.pdf in Preview"
                try await send(name, studio)
                XCTAssertEqual(studio.draft, name)
                studio.live.stop(studio)
                XCTAssertFalse(studio.documents.visible)
                XCTAssertTrue(studio.draft.isEmpty)
                studio.live.start(studio, listen: false, window: false, lookup: false)
                try await send(name, studio)
                studio.draft = "Unrelated new instruction"
                studio.live.stop(studio)
                XCTAssertEqual(studio.draft, "Unrelated new instruction")
            }
        }

        func testDictatedFileNamesReachOnlyTheirLocalReviews() async throws {
            try await fixture { studio, _ in
                studio.live.stop(studio)
                studio.preferences.sites = ["https://allowed.invalid"]
                studio.live.testLookup = { _ in
                    XCTFail("A local filename must never reach a public title lookup.")
                    return []
                }
                studio.live.start(studio, listen: false, window: false, lookup: false)
                for request in [
                    "Open Agenda dot text", "Play Rehearsal dot WAV",
                    "Replace Schedule dot txt with text Weather dot txt",
                ] {
                    let scope = CommandScope(studio)
                    studio.receiveSpeech(.partial(request), mode: .phrase, initial: scope)
                    XCTAssertFalse(studio.liveToolReview)
                    studio.receiveSpeech(
                        .final(request, confident: true, latencyMs: 10), mode: .phrase, initial: scope)
                    for _ in 0..<250 where studio.launching {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTAssertFalse(studio.launching)
                    XCTAssertNil(studio.problem)
                    XCTAssertEqual(studio.documents.needsReview, request.hasPrefix("Open"))
                    XCTAssertEqual(studio.localAudio.needsReview, request.hasPrefix("Play"))
                    XCTAssertEqual(studio.liveFiles.needsReview, request.hasPrefix("Replace"))
                    XCTAssertFalse(studio.localAudio.isPlaying)
                    XCTAssertTrue(studio.live.choices.isEmpty)
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                    studio.documents.cancel(clearingDraftIn: studio)
                    studio.localAudio.cancel()
                    studio.liveFiles.cancel(clearingDraftIn: studio)
                    XCTAssertTrue(studio.draft.isEmpty)
                }
            }
        }

        func testAlternatingPreviewAndTextEditRequiresDistinctGrants() async throws {
            try await fixture { studio, folder in
                try DocumentFixtures.pdf(folder.appending(path: "Plan.pdf"))
                let minutes = folder.appending(path: "Plan.txt")
                try Data("Plain text only.\nNext page".utf8).write(to: minutes)
                try Data("Only text".utf8).write(to: folder.appending(path: "Next.text"))
                var apps = [String]()
                var opened = [String]()
                studio.documents.testDelivery = { file, app in
                    try file.validate()
                    XCTAssertEqual(app.bundle, file.application.bundle)
                    XCTAssertEqual(app.url.path, file.application.url.path)
                    apps.append(app.bundle)
                    opened.append(file.url.lastPathComponent)
                    return true
                }
                try await send("Find the document Plan.pdf and open it in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertEqual(apps, ["com.apple.Preview"])
                try await send("Open my Plan.txt in TextEdit", studio)
                XCTAssertEqual(studio.documents.application, .textEdit)
                XCTAssertTrue(studio.documents.needsReview)
                XCTAssertNil(studio.documents.folder)
                XCTAssertFalse(studio.documents.reuse)
                XCTAssertEqual(opened, ["Plan.pdf"])
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertEqual(opened, ["Plan.pdf"], "A possessive might be part of the filename")
                let text = try XCTUnwrap(studio.documents.matches?.first)
                try await studio.documents.openReviewed(text, studio: studio)
                XCTAssertTrue(studio.documents.status?.contains("TextEdit") == true)
                XCTAssertFalse(studio.documents.status?.contains("Plan") == true)
                XCTAssertFalse(studio.documents.needsReview)
                try await send("Find the plain text file named Next and open it in Text Edit", studio)
                XCTAssertEqual(apps, ["com.apple.Preview", "com.apple.TextEdit", "com.apple.TextEdit"])
                XCTAssertEqual(opened, ["Plan.pdf", "Plan.txt", "Next.text"])
                try await send("Open the document Plan.pdf in Preview", studio)
                XCTAssertEqual(studio.documents.application, .preview)
                XCTAssertNil(studio.documents.folder)
                XCTAssertTrue(studio.documents.needsReview)
                XCTAssertEqual(opened.count, 3)
                try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                let match = try XCTUnwrap(studio.documents.matches?.first)
                try await studio.documents.openReviewed(match, studio: studio)
                XCTAssertEqual(apps.last, "com.apple.Preview")
                XCTAssertEqual(opened, ["Plan.pdf", "Plan.txt", "Next.text", "Plan.pdf"])
                XCTAssertNil(studio.documents.folder)
            }
        }

        func testTextEditRejectsProtectedContentIncludingBeyondExcerpt() async throws {
            try await fixture(patterns: "sensitive-marker") { studio, folder in
                let target = folder.appending(path: "Summary.txt")
                for content in [
                    "Personal alex@example.invalid",
                    String(repeating: "Ordinary notes.\n", count: 350) + "sensitive-marker",
                ] {
                    try Data(content.utf8).write(to: target)
                    try await send("Open Summary.txt in TextEdit", studio)
                    try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                    let match = try XCTUnwrap(studio.documents.matches?.first)
                    do {
                        try await studio.documents.openReviewed(match, studio: studio)
                        XCTFail("Protected contents must block a handoff")
                    } catch let error as UserIssue {
                        XCTAssertTrue(error.message.contains("protected information"))
                    }
                    XCTAssertNil(studio.documents.status)
                    studio.documents.dismiss(studio)
                }
            }
        }

        func testTextEditRejectsWrongAppAndChangedCommandDuringResolution() async throws {
            try await fixture { studio, folder in
                try Data("Local only".utf8).write(to: folder.appending(path: "Plan.txt"))
                let target = DocumentOpeningRequest.Application.textEdit
                for stage in 0..<4 {
                    try await send("Open Plan.txt in TextEdit", studio)
                    try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                    let match = try XCTUnwrap(studio.documents.matches?.first)
                    studio.environment.installed = { [weak studio] name in
                        XCTAssertEqual(name, target.rawValue)
                        if stage == 2 { studio?.draft = "Open another.txt in TextEdit" }
                        if stage == 3 { studio?.draft = "Open Plan.pdf in Preview" }
                        return CommandApp(
                            name: target.rawValue,
                            bundle: stage == 0 ? DocumentOpeningPreview.bundle : target.bundle,
                            url: stage == 1 ? DocumentOpeningPreview.url : target.url, pid: nil)
                    }
                    do {
                        try await studio.documents.openReviewed(match, studio: studio)
                        XCTFail("Changed or mismatched app must block the request")
                    } catch {}
                    XCTAssertNil(studio.documents.status)
                    studio.documents.dismiss(studio)
                }
            }
        }

        func testLateTextEditResultCannotVerifyANewDraft() async throws {
            try await fixture { studio, folder in
                try Data("Plain text".utf8).write(to: folder.appending(path: "Summary.txt"))
                try await send("Open Summary.txt in TextEdit", studio)
                studio.documents.testDelivery = { [weak studio] _, _ in
                    studio?.draft = "Open Notes.pdf in Preview"
                    return true
                }
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertEqual(studio.draft, "Open Notes.pdf in Preview")
                XCTAssertTrue(studio.documents.status?.contains("changed during handoff") == true)
                XCTAssertFalse(studio.documents.needsReview)
                XCTAssertNil(studio.documents.folder)
            }
        }

        private func send(_ text: String, _ studio: Studio) async throws {
            studio.draft = text
            studio.submit()
            for _ in 0..<500 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(studio.launching)
            if let problem = studio.problem { throw UserIssue(problem) }
        }

        func testSimilarTitlesNeedReviewEvenWhenExactOpeningIsEnabled() async throws {
            try await fixture { studio, folder in
                let name = try XCTUnwrap(["Harbour", "Foliage", "Carnival"].randomElement())
                let pdf = folder.appending(path: name + ".pdf")
                try DocumentFixtures.pdf(pdf)
                var opened = [URL]()
                studio.documents.testDelivery = { file, _ in
                    try file.validate()
                    opened.append(file.url)
                    return true
                }
                try await send("Open the PDF extra \(name) in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertTrue(studio.documents.needsReview)
                XCTAssertTrue(opened.isEmpty)
                XCTAssertEqual(studio.documents.matches, [])
                XCTAssertEqual(studio.documents.suggestions.map(\.relative), [name + ".pdf"])
                let selected = try XCTUnwrap(studio.documents.suggestions.first)
                let pane = NSHostingView(
                    rootView: DocumentOpeningPane().environment(studio).frame(width: 590))
                XCTAssertEqual(pane.fittingSize.width, 590, accuracy: 1)
                XCTAssertLessThan(pane.fittingSize.height, 230)
                try await studio.documents.openReviewed(selected, studio: studio)
                XCTAssertEqual(opened.map(\.path), [pdf.path])
                XCTAssertTrue(studio.documents.suggestions.isEmpty)
                try await send("Open the PDF \(name) again in Preview", studio)
                XCTAssertEqual(opened.count, 1)
                XCTAssertEqual(studio.documents.suggestions.count, 1)
                studio.live.stop(studio)
                XCTAssertTrue(studio.documents.suggestions.isEmpty)
                do {
                    try await studio.documents.openReviewed(selected, studio: studio)
                    XCTFail("A released suggestion must not be usable.")
                } catch {}
                XCTAssertEqual(opened.count, 1)
            }
        }

        func testLiteralAndProtectedNamesDoNotOfferSimilarFiles() async throws {
            try await fixture(patterns: #"^Seaside\.pdf$"#) { studio, folder in
                try DocumentFixtures.pdf(folder.appending(path: "Seaside.pdf"))
                try DocumentFixtures.pdf(folder.appending(path: "Orchard.pdf"))
                for text in [
                    "Open the PDF extra Seaside",
                    "Open the PDF called extra Orchard",
                    "Open the PDF “extra Orchard”",
                    "Open extra Orchard.pdf in Preview",
                    "Open the PDF extra Orchard 8",
                ] {
                    try await send(text, studio)
                    try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                    XCTAssertEqual(studio.documents.matches, [], text)
                    XCTAssertTrue(studio.documents.suggestions.isEmpty, text)
                    XCTAssertNil(studio.reader.grant)
                    studio.documents.dismiss(studio)
                }
            }
        }

        func testChangingASuggestedFileRejectsTheOldChoice() async throws {
            try await fixture { studio, folder in
                let file = folder.appending(path: "Almanac.pdf")
                try DocumentFixtures.pdf(file)
                try await send("Open the PDF extra Almanac", studio)
                try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                let selected = try XCTUnwrap(studio.documents.suggestions.first)
                try Data("Replacement".utf8).write(to: file, options: .atomic)
                do {
                    try await studio.documents.openReviewed(selected, studio: studio)
                    XCTFail("A replaced file must be reviewed again.")
                } catch {}
                XCTAssertNil(studio.reader.grant)
                studio.documents.dismiss(studio)
                XCTAssertTrue(studio.documents.suggestions.isEmpty)
            }
        }

        func testLiveExactNamesReuseReleaseAndVerificationStates() async throws {
            try await fixture { studio, folder in
                let name = "Brief \(Int.random(in: 100...900))"
                let pdf = folder.appending(path: name + ".pdf")
                let png = folder.appending(path: "Travel Map.png")
                try DocumentFixtures.pdf(pdf)
                try DocumentFixtures.image(png)
                var seen = [URL]()
                studio.documents.testDelivery = { file, app in
                    XCTAssertEqual(app.url.path, DocumentOpeningPreview.url.path)
                    try file.validate()
                    seen.append(file.url)
                    return seen.count == 1
                }
                try await send("Hey Orbit, open the PDF called \(name) in Preview", studio)
                XCTAssertTrue(studio.documents.needsReview)
                XCTAssertNil(studio.documents.folder)
                XCTAssertTrue(seen.isEmpty)
                // Choosing the folder can activate Orbit over the previous application.
                studio.foregroundChanged()
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertEqual(seen.map(\.path), [pdf.path])
                XCTAssertTrue(studio.documents.status?.contains("verified") == true)
                XCTAssertFalse(studio.documents.status?.contains(name) == true)
                XCTAssertFalse(studio.documents.needsReview)
                XCTAssertTrue(studio.draft.isEmpty)
                try await send("Open Preview and open Travel Map.png", studio)
                XCTAssertEqual(seen.map(\.path), [pdf.path, png.path])
                XCTAssertTrue(studio.documents.status?.contains("unverified") == true)
                XCTAssertFalse(studio.documents.needsReview)
                studio.live.stop(studio)
                XCTAssertNil(studio.documents.folder)
                XCTAssertFalse(studio.documents.visible)
                studio.live.start(studio, listen: false, window: false, lookup: false)
                try await send("Open Travel Map.png in Preview", studio)
                XCTAssertTrue(studio.documents.needsReview)
                XCTAssertNil(studio.documents.folder)
                XCTAssertEqual(seen.count, 2)
            }
        }

        func testOneTimeAndAmbiguousNamesRequireLocalChoice() async throws {
            try await fixture { studio, folder in
                let files = FileManager.default
                let other = folder.appending(path: "Other")
                try files.createDirectory(at: other, withIntermediateDirectories: false)
                try DocumentFixtures.pdf(folder.appending(path: "Budget.pdf"))
                var selected = [String]()
                studio.documents.testDelivery = { file, _ in
                    selected.append(file.url.path)
                    return true
                }
                try await send("Open Budget.pdf in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                XCTAssertTrue(selected.isEmpty)
                let current = try XCTUnwrap(studio.documents.matches?.first)
                try await studio.documents.openReviewed(current, studio: studio)
                XCTAssertNil(studio.documents.folder)
                XCTAssertEqual(selected.count, 1)
                let second = other.appending(path: "Budget.pdf")
                try DocumentFixtures.pdf(second)
                try await send("Open Budget.pdf in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertEqual(studio.documents.matches?.count, 2)
                XCTAssertEqual(selected.count, 1)
                let nested = try XCTUnwrap(
                    studio.documents.matches?.first { $0.relative.hasPrefix("Other/") })
                try await studio.documents.openReviewed(nested, studio: studio)
                XCTAssertEqual(selected.last, second.path)
                try await send("Open Missing.pdf with Preview", studio)
                XCTAssertEqual(studio.documents.matches, [])
                XCTAssertTrue(studio.documents.needsReview)
                XCTAssertEqual(selected.count, 2)
            }
        }

        func testFullSearchFiltersPrivateNamesAndCannotApproveAChangedFile() async throws {
            try await fixture(patterns: "hidden-marker\n^Masked\\.pdf$\nPapers/Protected") {
                studio, folder in
                let visible = folder.appending(path: "Summary.pdf")
                try DocumentFixtures.pdf(visible)
                try DocumentFixtures.pdf(folder.appending(path: "hidden-marker.pdf"))
                try DocumentFixtures.pdf(folder.appending(path: "test@example.invalid.pdf"))
                try DocumentFixtures.pdf(folder.appending(path: "Protected.pdf"))
                let nested = folder.appending(path: "More")
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
                try DocumentFixtures.pdf(nested.appending(path: "Masked.pdf"))
                try await send("Open a document in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                XCTAssertEqual(studio.documents.matches?.map(\.relative), ["Summary.pdf"])
                XCTAssertTrue(studio.documents.partial)
                let match = try XCTUnwrap(studio.documents.matches?.first)
                try FileManager.default.removeItem(at: visible)
                try DocumentFixtures.pdf(visible)
                do {
                    try await studio.documents.openReviewed(match, studio: studio)
                    XCTFail("A new file must not inherit an old stamp")
                } catch {}
                studio.documents.dismiss(studio)
                do {
                    _ = try await studio.documents.handle("Open hidden-marker.pdf", studio: studio)
                    XCTFail("A protected name must not authorize a search")
                } catch {}
                XCTAssertFalse(studio.documents.needsReview)
            }
        }

        func testCancelWhileResolvingPreviewDoesNotDispatch() async throws {
            try await fixture { studio, folder in
                try DocumentFixtures.pdf(folder.appending(path: "Draft.pdf"))
                try await send("Open Draft.pdf in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                let file = try XCTUnwrap(studio.documents.matches?.first)
                var started = false
                studio.environment.installed = { _ in
                    started = true
                    try await Task.sleep(for: .seconds(1))
                    return CommandApp(
                        name: "Preview", bundle: DocumentOpeningPreview.bundle,
                        url: DocumentOpeningPreview.url, pid: nil)
                }
                studio.documents.open(file, studio: studio)
                for _ in 0..<50 where !started { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(started)
                studio.live.stop(studio)
                try await Task.sleep(for: .milliseconds(25))
                XCTAssertFalse(studio.documents.visible)
                XCTAssertFalse(studio.documents.needsReview)
                XCTAssertNil(studio.documents.status)
                XCTAssertNil(studio.problem)
            }
        }

        func testLightAndDarkChooserResultsAndEmptyLayout() async throws {
            _ = NSApplication.shared
            try await fixture { studio, folder in
                @MainActor func checkPane() {
                    for scheme in [ColorScheme.light, .dark] {
                        let content = DocumentOpeningPane().environment(studio)
                            .environment(\.colorScheme, scheme).frame(width: 590)
                        let view = NSHostingView(rootView: content)
                        let size = view.fittingSize
                        XCTAssertEqual(size.width, 590, accuracy: 1)
                        XCTAssertGreaterThan(size.height, 42)
                        XCTAssertLessThan(size.height, 230)
                        view.setFrameSize(size)
                        view.layoutSubtreeIfNeeded()
                    }
                }
                for name in ["Outline", "Notes", "Final", "Revision", "Draft"] {
                    try DocumentFixtures.pdf(folder.appending(path: name + ".pdf"))
                }
                try await send("Open a PDF in Preview", studio)
                checkPane()
                try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                XCTAssertEqual(studio.documents.matches?.count, 5)
                checkPane()
                studio.documents.dismiss(studio)
                try await send("Open an image in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
                XCTAssertTrue(studio.documents.matches?.isEmpty == true)
                checkPane()
                studio.documents.dismiss(studio)
                try await send("Open a text file in TextEdit", studio)
                checkPane()
            }
        }

        func testDraftChangeFolderReplacementAndLiveStopInvalidateSelection() async throws {
            try await fixture { studio, folder in
                let file = folder.appending(path: "Current.pdf")
                try DocumentFixtures.pdf(file)
                try await send("Open a document in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                let selected = try XCTUnwrap(studio.documents.matches?.first)
                studio.draft = "Another command"
                do {
                    try await studio.documents.openReviewed(selected, studio: studio)
                    XCTFail("Stale review")
                } catch {}
                studio.documents.dismiss(studio)
                try await send("Open a document in Preview", studio)
                try await studio.documents.selectFolder(folder, reuse: true, studio: studio)
                try FileManager.default.moveItem(
                    at: folder, to: folder.deletingLastPathComponent().appending(path: "Moved"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try DocumentFixtures.pdf(file)
                do {
                    try await studio.documents.openReviewed(
                        try XCTUnwrap(studio.documents.matches?.first), studio: studio)
                    XCTFail("Replaced folder")
                } catch {}
                studio.live.stop(studio)
                XCTAssertFalse(studio.documents.visible)
                do {
                    try await studio.documents.openReviewed(selected, studio: studio)
                    XCTFail("Stopped session")
                } catch {}
            }
        }

        func testRestrictionsBlockBeforeFileAccess() async throws {
            try await fixture { studio, _ in
                for destination in [DocumentOpeningRequest.Application.preview, .textEdit] {
                    for configure in [
                        { (value: inout Preferences) in value.readOnly = true },
                        { (value: inout Preferences) in
                            _ = value.excludedApps.insert(destination.bundle)
                        },
                        { (value: inout Preferences) in
                            var masked = MaskSet()
                            masked.hidden = ["control"]
                            value.masks["native:" + destination.bundle] = masked
                        },
                    ] {
                        studio.live.stop(studio)
                        var options = Preferences()
                        options.onboarded = true
                        configure(&options)
                        studio.preferences = options
                        studio.live.start(studio, listen: false, window: false, lookup: false)
                        XCTAssertTrue(studio.live.active)
                        do {
                            _ = try await studio.documents.handle(
                                "Open a document in \(destination.rawValue)", studio: studio)
                            XCTFail("A blocked permission reached a document request")
                        } catch {}
                        XCTAssertFalse(studio.documents.visible)
                    }
                }
            }
        }

        func testPendingFileChangeBlocksOpening() async throws {
            try await fixture { studio, _ in
                studio.draft = "Rename Plan.txt to Ideas.txt"
                let reviewing = try await studio.liveFiles.handle(studio.draft, studio: studio)
                XCTAssertTrue(reviewing)
                XCTAssertTrue(studio.liveFiles.needsReview)
                do {
                    _ = try await studio.documents.handle("Open Plan.txt in TextEdit", studio: studio)
                    XCTFail("A pending file change must not double as a document request")
                } catch {}
                XCTAssertFalse(studio.documents.visible)
                XCTAssertTrue(studio.liveFiles.needsReview)
                studio.liveFiles.cancel()
            }
        }
    }
#endif
