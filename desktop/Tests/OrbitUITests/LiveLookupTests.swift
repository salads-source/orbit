#if DEBUG
    import AppKit
    import OrbitAudio
    import OrbitCore
    import SwiftUI
    import XCTest
    @testable import OrbitUI

    @MainActor private final class LookupSpeech: SpeechRecognizer {
        var receive: (@MainActor @Sendable (VoiceEvent) -> Void)?
        func start(
            _ mode: VoiceMode, configuration: VoiceConfiguration,
            receive: @escaping @MainActor @Sendable (VoiceEvent) -> Void
        ) {
            self.receive = receive
        }
        func finish() {}
        func cancel() { receive = nil }
    }

    @MainActor final class LiveLookupTests: XCTestCase {
        private let candidate = LiveSite(
            title: "Several related results", url: "https://catalogue.example.org/entries/")
        private var names = [String]()

        private func studio(
            lookup: Bool = true, localOnly: Bool = false, speech: LookupSpeech? = nil
        ) -> Studio {
            let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
            studio.connection = .online
            studio.preferences.localOnly = localOnly
            studio.environment.foreground = {
                XCTFail("An unresolved name must never fall through to the front window")
                throw CancellationError()
            }
            studio.live.testLookup = { [self] name in
                names.append(name)
                return [candidate]
            }
            studio.live.start(
                studio, listen: speech != nil, window: false, lookup: lookup, using: speech)
            return studio
        }

        private func settle(_ studio: Studio) async throws {
            for _ in 0..<200 where studio.launching {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(studio.launching)
            XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            XCTAssertNil(studio.pendingRemote)
        }

        private func send(_ text: String, _ studio: Studio) async throws {
            studio.draft = text
            studio.submit()
            try await settle(studio)
        }

        func testDirectAddressesNeverNeedNameResolution() throws {
            for phrase in [
                "Open arcade.example and play it", "Play arcade.example",
                "Go to the website https://library.example.org/books",
            ] {
                let site = try XCTUnwrap(LiveRequest.site(phrase))
                XCTAssertNotNil(site.address)
                XCTAssertFalse(site.needsLookupReview)
            }
            XCTAssertNil(try LiveRequest.site("Go to https://example.org"))
        }

        func testExplicitSitesAndGamesKeepTheApprovedFastPath() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            for phrase in [
                "Go to the website Project Kestrel and read its title",
                "Open Project Kestrel and help me play it", "Play the game Project Kestrel",
                "Visit the site called Project Kestrel",
            ] {
                names.removeAll()
                try await send(phrase, app)
                XCTAssertEqual(names, ["Project Kestrel"], phrase)
                XCTAssertEqual(app.live.choices.first?.action, .open(candidate))
                app.live.cancelLookup(app)
            }
        }

        func testOnlyTheReviewedNameLeavesOnceAndTheConsentEndsOnCancel() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            let phrase = "Go to Project Kestrel then read the highlighted row"
            try await send(phrase, app)
            XCTAssertTrue(names.isEmpty)
            XCTAssertNil(app.live.search)
            let first = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(first.action, .lookUp("Project Kestrel", play: false))
            let view = NSHostingView(rootView: LiveControls(studio: app).frame(width: 490))
            XCTAssertEqual(view.fittingSize.width, 490, accuracy: 1)
            XCTAssertGreaterThan(view.fittingSize.height, 85)
            XCTAssertLessThan(view.fittingSize.height, 230)
            app.submit()
            XCTAssertFalse(app.launching)
            app.live.choose(first, in: app)
            app.live.choose(first, in: app)
            try await settle(app)
            XCTAssertEqual(names, ["Project Kestrel"])
            XCTAssertEqual(app.live.choices.first?.action, .open(candidate))
            app.live.cancelLookup(app)
            XCTAssertTrue(app.draft.isEmpty)
            try await send(phrase, app)
            let second = try XCTUnwrap(app.live.choices.first)
            XCTAssertNotEqual(first.id, second.id)
            app.live.choose(first, in: app)
            XCTAssertEqual(app.live.choices, [second])
            app.live.cancelLookup(app, clearDraft: false)
            XCTAssertEqual(app.draft, phrase)
            app.live.choose(second, in: app)
            XCTAssertEqual(names, ["Project Kestrel"])
        }

        func testContinuousVoiceCannotApproveAnAmbiguousTitle() async throws {
            let speech = LookupSpeech()
            let app = studio(speech: speech)
            defer { app.live.stop(app) }
            let callback = try XCTUnwrap(speech.receive)
            callback(.partial("Play Winter Light"))
            XCTAssertTrue(app.live.choices.isEmpty)
            callback(.final("Play Winter Light", confident: true, latencyMs: 8))
            try await settle(app)
            let choice = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(choice.action, .lookUp("Winter Light", play: true))
            XCTAssertFalse(app.listening.capturing)
            callback(.final("Yes", confident: true, latencyMs: 8))
            XCTAssertTrue(names.isEmpty)
            XCTAssertEqual(app.live.choices, [choice])
            app.live.cancelLookup(app)
            XCTAssertTrue(app.live.choices.isEmpty)
            XCTAssertTrue(app.draft.isEmpty)
        }

        func testNoLookupWithoutSessionConsentEvenForExplicitTitles() async throws {
            for phrase in ["Play Night Sky", "Play the game Night Sky"] {
                for localOnly in [true, false] {
                    let app = studio(lookup: localOnly, localOnly: localOnly)
                    try await send(phrase, app)
                    XCTAssertFalse(app.live.lookupAllowed)
                    XCTAssertTrue(app.problem?.contains("lookup is off") == true)
                    XCTAssertTrue(names.isEmpty)
                    XCTAssertTrue(app.live.choices.isEmpty)
                    app.live.stop(app)
                }
            }
        }

        func testChangedDraftSessionAndPermissionsInvalidateLocalChoice() async throws {
            for change in 0..<5 {
                let app = studio()
                try await send("Go to Project Kestrel", app)
                let option = try XCTUnwrap(app.live.choices.first)
                switch change {
                case 0: app.draft = "A new request"
                case 1: app.foregroundChanged()
                case 2: app.preferences.localOnly = true
                case 3: app.live.stop(app)
                default: app.customPatterns = "Kestrel"
                }
                app.live.choose(option, in: app)
                try await settle(app)
                XCTAssertTrue(names.isEmpty)
                XCTAssertTrue(app.live.choices.isEmpty)
                XCTAssertNil(app.live.search)
                XCTAssertEqual(app.draft, change == 0 ? "A new request" : "")
                app.live.stop(app)
            }
        }

        func testExpiredReviewDropsItsPrivateNameAndOldButton() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            app.live.testReviewDuration = .milliseconds(120)
            try await send("Play Winter Light", app)
            let option = try XCTUnwrap(app.live.choices.first)
            for _ in 0..<200 where !app.live.choices.isEmpty {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(app.live.choices.isEmpty)
            XCTAssertTrue(app.draft.isEmpty)
            app.live.choose(option, in: app)
            try await settle(app)
            XCTAssertTrue(names.isEmpty)
        }
    }
#endif
