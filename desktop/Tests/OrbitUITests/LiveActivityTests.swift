#if DEBUG
    import AppKit
    import OrbitCore
    import SwiftUI
    import XCTest
    @testable import OrbitUI

    private actor ActivityPlayer: MusicPlayer {
        private let track = MusicTrack(id: "r", title: "Lake Jetty", artist: "The Cedar Choir")
        let confirm: Bool
        init(confirm: Bool) { self.confirm = confirm }
        func search(_ request: MusicRequest, check: MusicCheck) async throws -> [MusicTrack] {
            try await check()
            return [track]
        }
        func play(_ track: MusicTrack, check: MusicCheck) async throws { try await check() }
        func playing() throws -> MusicTrack? {
            guard confirm else { throw UserIssue("Synthetic player disconnected") }
            return track
        }
    }

    @MainActor final class LiveActivityTests: XCTestCase {
        private func start(lookup: Bool = false) -> Studio {
            let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
            app.connection = .online
            app.preferences.localOnly = !lookup
            app.live.start(app, listen: false, window: false, lookup: lookup)
            return app
        }

        private func settle(_ done: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while !done() {
                guard ContinuousClock.now < end else { throw UserIssue("No tool result in time.") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func testReceiptsAreBoundedUniqueAndRetiredWithTheLiveSession() throws {
            let app = start()
            defer { app.live.stop(app) }
            let live = app.live
            let first = try XCTUnwrap(live.id)
            let receipt = UUID()
            live.record(.pdfOpened, session: first, receipt: receipt)
            live.record(.pdfPage, session: first, receipt: receipt)
            XCTAssertEqual(live.activity.map(\.outcome), [.pdfOpened])
            for _ in 0..<LiveSession.activityLimit {
                live.record(.pdfPage, session: first)
            }
            XCTAssertEqual(live.activity.count, LiveSession.activityLimit)
            XCTAssertFalse(live.activity.contains { $0.id == receipt })
            live.stop(app)
            XCTAssertTrue(live.activity.isEmpty)
            live.record(.pdfPage, session: nil)
            XCTAssertTrue(live.activity.isEmpty)
            live.start(app, listen: false, window: false, lookup: false)
            XCTAssertNotEqual(first, live.id)
            live.record(.pdfOpened, session: first)
            XCTAssertTrue(live.activity.isEmpty)
        }

        func testPanelAttributesPlannerAndLocalWorkSeparately() {
            let app = start()
            defer { app.live.stop(app) }
            for filled in [false, true] {
                if filled {
                    // Presentation samples only. This test never invokes a planner.
                    let rows: [LiveActivity.Outcome] = [
                        .pdfExact, .pdfModel(.answer, .compatible, confirmed: true),
                        .pdfModel(.passage, .openai, confirmed: true),
                        .pdfModel(.passage, .openai, confirmed: false),
                        .file(.edit, confirmed: false), .document(.preview, confirmed: false),
                    ]
                    for row in rows { app.live.record(row, session: app.live.id) }
                    XCTAssertFalse(rows[0].label.title.contains("Model"))
                    XCTAssertTrue(rows[1].label.detail.contains("accuracy"))
                    XCTAssertTrue(rows[2].label.title.contains("Model"))
                    XCTAssertTrue(rows[2].label.detail.contains("verified locally"))
                    XCTAssertEqual(rows.filter(\.uncertain).count, 3)
                }
                for scheme in [ColorScheme.light, .dark] {
                    let host = NSHostingView(
                        rootView: LiveActivityPanel(studio: app).preferredColorScheme(scheme))
                    XCTAssertLessThan(host.fittingSize.width, 390)
                    XCTAssertGreaterThan(host.fittingSize.height, 90)
                    XCTAssertLessThan(host.fittingSize.height, 430)
                }
            }
        }

        func testHistoricalActionsDoNotInheritAControllerFromTheConfiguredProvider() async throws {
            _ = NSApplication.shared
            // An isolated legacy payload is passed to the view directly. No
            // entry is inserted into an app snapshot or persisted history.
            let record = """
                {"id":"old","goal":"Read the selection","state":"COMPLETED","mode":"background",
                 "target":"native:org.orbit.fixture","provider":"openai","summary":"Visible text",
                 "created_at":1,"updated_at":2,"priority":5,"history":["read · VERIFIED"],"metrics":{}}
                """
            let original = try Wire.decode(Agent.self, Data(record.utf8))
            XCTAssertNil(original.decisions)
            for dark in [false, true] {
                let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
                var task = original
                if dark { task.decisions = [] }
                let host = NSHostingView(rootView: AgentInspector(studio: studio, task: task))
                host.sizingOptions = .minSize
                let frame = NSRect(x: 0, y: 0, width: 390, height: 460)
                let window = NSWindow(
                    contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                let label = try XCTUnwrap(studio.setupBounds["inspector.unattributed"])
                XCTAssertTrue(frame.contains(label))
                XCTAssertGreaterThan(label.height, 10)
                XCTAssertNil(studio.setupBounds["inspector.sources"])
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                XCTAssertFalse(window.isVisible)
            }
        }

        func testLocalChoiceProducesNoLookupOrPayloadUntilReviewed() async throws {
            let app = start(lookup: true)
            defer { app.live.stop(app) }
            app.live.testLookup = { _ in
                [LiveSite(title: "Nearby", url: "https://example.org/secret")]
            }
            app.draft = "Go to Kestrel Workshop"
            app.submit()
            try await settle { !app.launching }
            XCTAssertTrue(app.live.activity.isEmpty)
            let choice = try XCTUnwrap(app.live.choices.first)
            app.live.choose(choice, in: app)
            try await settle { !app.launching }
            XCTAssertEqual(app.live.activity.map(\.outcome), [.lookup])
            XCTAssertFalse(String(reflecting: app.live.activity).contains("Kestrel"))
            XCTAssertFalse(String(reflecting: app.live.activity).contains("secret"))
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }

        func testNoSearchClaimForAnEmptyOrBlockedResult() async throws {
            let app = start(lookup: true)
            defer { app.live.stop(app) }
            app.live.testLookup = { _ in [] }
            app.draft = "Visit the site called Kestrel Workshop"
            app.submit()
            try await settle { !app.launching }
            XCTAssertTrue(app.live.activity.isEmpty)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }

        func testOnlyAConfirmedPlayerReportsPlayback() async throws {
            let app = start()
            defer { app.live.stop(app) }
            app.environment.installed = { name in
                CommandApp(
                    name: name, bundle: MusicService.spotify.bundle,
                    url: URL(filePath: "/Synthetic/Player.app"), pid: nil)
            }
            for confirmed in [false, true] {
                let count = app.live.activity.count
                let player = ActivityPlayer(confirm: confirmed)
                let music = MusicPlayback(filter: { _, text in
                    ProtectedText(text: text, labels: ["PUBLIC"])
                }) { _, _, _ in player }
                _ = try await music.handle("Play Lake Jetty by The Cedar Choir on Spotify", studio: app)
                XCTAssertEqual(app.live.activity.count, count)
                music.approve(in: app)
                try await settle { music.outputReview != nil }
                XCTAssertEqual(app.live.activity.count, count)
                let review = try XCTUnwrap(music.outputReview)
                music.confirmOutput(review.id, in: app)
                try await settle { !music.needsReview }
                XCTAssertEqual(app.live.activity.count, count + 1)
                XCTAssertEqual(app.live.activity.first?.outcome, .player(.spotify, confirmed: confirmed))
                XCTAssertFalse(String(reflecting: app.live.activity).contains("Lake Jetty"))
            }
        }

        #if ORBIT_ENGINE_TEST
            private func fixture(_ body: (Studio, URL) async throws -> Void) async throws {
                let root = try DocumentFixtures.root()
                defer { try? FileManager.default.removeItem(at: root) }
                let state = root.appending(path: "State")
                let folder = root.appending(path: "Workspace")
                for url in [state, folder] {
                    try FileManager.default.createDirectory(
                        at: url, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
                let app = Studio(testDirectory: state)
                guard app.isTesting else { throw UserIssue("Test Studio required.") }
                app.preferences.onboarded = true
                app.preferences.provider = .mock
                app.preferences.localOnly = true
                app.environment.foreground = {
                    XCTFail("Unrelated window"); throw CancellationError()
                }
                app.environment.installed = { name in
                    let app = try XCTUnwrap(DocumentOpeningRequest.Application(rawValue: name))
                    return CommandApp(name: name, bundle: app.bundle, url: app.url, pid: nil)
                }
                app.documents.testDelivery = { _, _ in
                    XCTFail("External delivery"); return false
                }
                await app.connect()
                do {
                    guard app.connection == .online else { throw UserIssue("Engine unavailable.") }
                    app.newAgent()
                    app.live.start(app, listen: false, window: false, lookup: false)
                    try await body(app, folder)
                    XCTAssertTrue(app.snapshot.tasks.isEmpty)
                    XCTAssertNil(app.pendingRemote)
                    app.live.stop(app)
                    XCTAssertTrue(app.live.activity.isEmpty)
                } catch {
                    app.live.stop(app)
                    await app.shutdown()
                    throw error
                }
                await app.shutdown()
            }

            private func send(_ text: String, _ app: Studio) async throws {
                app.draft = text
                app.submit()
                try await settle { !app.launching }
                if let problem = app.problem { throw UserIssue(problem) }
            }

            func testFileReviewCannotMasqueradeAsCommittedOrReplayAnApproval() async throws {
                try await fixture { app, folder in
                    let file = folder.appending(path: "Schedule.txt")
                    try await send("Create Schedule.txt with text Garden committee", app)
                    try await app.liveFiles.selectFolder(folder, reuse: true, studio: app)
                    let review = try XCTUnwrap(app.liveFiles.offer)
                    XCTAssertTrue(app.live.activity.isEmpty)
                    try await app.liveFiles.confirm(review.id, studio: app)
                    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Garden committee")
                    do {
                        try await app.liveFiles.confirm(review.id, studio: app)
                        XCTFail("Replayed an approval")
                    } catch {}
                    try await app.liveFiles.reviewUndo(app)
                    XCTAssertEqual(app.live.activity.map(\.outcome), [.file(.create, confirmed: true)])
                    let undo = try XCTUnwrap(app.liveFiles.offer)
                    try await app.liveFiles.confirm(undo.id, studio: app)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                    XCTAssertEqual(
                        app.live.activity.map(\.outcome),
                        [
                            .file(nil, confirmed: true), .file(.create, confirmed: true),
                        ])
                    let history = String(reflecting: app.live.activity)
                    XCTAssertFalse(history.contains("Schedule"))
                    XCTAssertFalse(history.contains("Garden"))
                }
            }

            func testHandoffUnconfirmedVerifiedAndStaleAreDistinct() async throws {
                try await fixture { app, folder in
                    try DocumentFixtures.pdf(folder.appending(path: "Kestrel.pdf"))
                    let prompt = "Open Kestrel.pdf in Preview"
                    app.documents.testDelivery = { _, _ in false }
                    try await send(prompt, app)
                    XCTAssertTrue(app.live.activity.isEmpty)
                    try await app.documents.selectFolder(folder, reuse: true, studio: app)
                    XCTAssertEqual(
                        app.live.activity.first?.outcome, .document(.preview, confirmed: false))
                    app.documents.testDelivery = { _, _ in true }
                    try await send(prompt, app)
                    XCTAssertEqual(
                        app.live.activity.first?.outcome, .document(.preview, confirmed: true))
                    app.documents.testDelivery = { [weak app] _, _ in
                        app?.draft = "Different turn"
                        return true
                    }
                    try await send(prompt, app)
                    XCTAssertEqual(app.live.activity.count, 2)
                    XCTAssertFalse(String(reflecting: app.live.activity).contains("Kestrel"))
                }
            }

            func testRenderedPDFAndExactHighlightAreLocal() async throws {
                try await fixture { app, folder in
                    let original = app.config.projectRoot.appending(
                        path: "fixtures/desktop/reader/Seabird.pdf")
                    let copy = folder.appending(path: "Workshop.pdf")
                    try FileManager.default.copyItem(at: original, to: copy)
                    try await send("Open Workshop.pdf", app)
                    try await app.documents.selectFolder(folder, reuse: false, studio: app)
                    XCTAssertTrue(app.live.activity.isEmpty)
                    let match = try XCTUnwrap(app.documents.matches?.first)
                    try await app.documents.openReviewed(match, studio: app)
                    try await send("Next page", app)
                    try await send("Go to page 2", app)
                    try await send(
                        "Highlight “The shuttle to the station departs at six on Friday.”", app)
                    XCTAssertEqual(app.reader.markCount, 1)
                    XCTAssertEqual(app.reader.spentCalls, 0)
                    try await app.reader.export(to: folder.appending(path: "Copy.pdf"), studio: app)
                    try await send("Close PDF", app)
                    XCTAssertEqual(
                        app.live.activity.map(\.outcome),
                        [
                            .pdfClosed, .pdfSaved, .pdfExact, .pdfPage, .pdfOpened,
                        ])
                }
            }

            func testDeclinedPDFReviewNeverClaimsPlannerUse() async throws {
                try await fixture { app, folder in
                    app.live.stop(app)
                    var profile = Profile()
                    profile.model = "offline-test"
                    profile.approvedEndpoint = profile.destination(.ollama)
                    app.preferences.profiles = [.ollama: profile]
                    app.preferences.provider = .ollama
                    app.live.start(app, listen: false, window: false, lookup: false)
                    let original = app.config.projectRoot.appending(
                        path: "fixtures/desktop/reader/Seabird.pdf")
                    let copy = folder.appending(path: "Booklet.pdf")
                    try FileManager.default.copyItem(at: original, to: copy)
                    try await send("Open Booklet.pdf", app)
                    try await app.documents.selectFolder(folder, reuse: false, studio: app)
                    let match = try XCTUnwrap(app.documents.matches?.first)
                    try await app.documents.openReviewed(match, studio: app)
                    // Stop at the disclosure review. Only approve() could dispatch.
                    _ = try await app.reader.handle("Summarize the entire PDF", studio: app)
                    XCTAssertNotNil(app.reader.pending)
                    app.reader.dismissReview(app)
                    XCTAssertEqual(app.reader.spentCalls, 0)
                    XCTAssertEqual(app.live.activity.map(\.outcome), [.pdfOpened])
                }
            }

            func testPlaybackOnlyRecordsAdvancingClockOncePerStartOrResume() async throws {
                try await fixture { app, folder in
                    let audio = app.localAudio
                    let file = folder.appending(path: "Forest.wav")
                    try LocalAudioFixture.silence(seconds: 12).write(to: file)
                    try await send("Play Forest.wav", app)
                    try await audio.selectFile(file, studio: app)
                    XCTAssertTrue(audio.isMuted)
                    XCTAssertTrue(app.live.activity.isEmpty)
                    try await settle { audio.currentSeconds > 0.45 }
                    try await send("Pause audio", app)
                    let paused = audio.currentSeconds
                    try await send("Resume audio", app)
                    try await settle { audio.currentSeconds > paused + 0.45 }
                    try await send("Stop playback", app)
                    audio.cancel()
                    XCTAssertEqual(
                        app.live.activity.map(\.outcome),
                        [
                            .audioReleased, .audioResumed, .audioPaused, .audioStarted,
                        ])
                }
            }
        #endif
    }
#endif
