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

        func testMissingAppOffersLookupBeforeSharingAndRequiresSiteChoice() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            app.environment.installed = { name in
                XCTAssertEqual(name, "Cobalt")
                throw CommandEnvironment.MissingApplication()
            }
            let site = LiveSite(title: "Cobalt", url: "https://cobalt.example.org/")
            app.live.testLookup = { [self] name in
                names.append(name)
                return [site]
            }
            let phrase = "Could you open Cobalt and read the hours"
            try await send(phrase, app)
            XCTAssertTrue(app.live.offeringWebsiteInstead)
            XCTAssertTrue(names.isEmpty)
            let consent = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(consent.action, .lookUp("Cobalt", play: false))
            app.live.choose(consent, in: app)
            try await settle(app)
            XCTAssertEqual(names, ["Cobalt"])
            XCTAssertTrue(app.live.offeringWebsiteInstead)
            XCTAssertTrue(site.matches("Cobalt"))
            let destination = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(destination.action, .open(site))
            XCTAssertEqual(app.draft, phrase)
            app.draft = "Open something else"
            app.live.choose(destination, in: app)
            try await settle(app)
            XCTAssertTrue(app.live.choices.isEmpty)
            XCTAssertEqual(names, ["Cobalt"])
        }

        func testSpokenMissingAppNeverSelfApprovesOrUsesTheForeground() async throws {
            let speech = LookupSpeech()
            let app = studio(speech: speech)
            defer { app.live.stop(app) }
            app.environment.installed = { _ in throw CommandEnvironment.MissingApplication() }
            let callback = try XCTUnwrap(speech.receive)
            callback(.partial("Please open Cobalt"))
            XCTAssertTrue(app.live.choices.isEmpty)
            callback(.final("Please open Cobalt", confident: true, latencyMs: 5))
            try await settle(app)
            let offer = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(offer.action, .lookUp("Cobalt", play: false))
            XCTAssertTrue(app.live.offeringWebsiteInstead)
            XCTAssertFalse(app.listening.capturing)
            callback(.final("Yes, look up Cobalt", confident: true, latencyMs: 4))
            XCTAssertTrue(names.isEmpty)
            XCTAssertEqual(app.live.choices, [offer])
            app.live.stop(app)
            app.live.choose(offer, in: app)
            XCTAssertTrue(names.isEmpty && app.live.choices.isEmpty)
        }

        func testMissingAppLookupIgnoresNonOpenAndExplicitNativeRequests() throws {
            for goal in [
                "Launch Cobalt", "Start Cobalt", "Open the application Cobalt", "Open app Cobalt",
                "Open my project", "Open Private Draft", "Open Company Mail", "Open local drive",
                "In Cobalt, read the hours", "Open the first document", "Open Company Notes",
                "Open https://cobalt.example.org", "Open Personal Folder", "Open PDF document",
            ] {
                if let intent = try? CommandIntent.parse(goal) {
                    XCTAssertNil(LiveRequest.alternative(goal, for: intent), goal)
                }
            }
            let goal = "Open Cobalt then read the hours"
            let request = try XCTUnwrap(LiveRequest.alternative(goal, for: CommandIntent.parse(goal)))
            XCTAssertEqual(request.instruction, "read the hours")
            XCTAssertTrue(request.needsLookupReview && request.missingApp)
            XCTAssertFalse(request.directions)
        }

        func testMissingAppReviewRequiresPositiveLookupAuthorityAndDefiniteMiss() async throws {
            for scenario in ["local", "disabled", "ambiguous", "installed", "excluded"] {
                let app = studio(lookup: scenario != "disabled", localOnly: scenario == "local")
                defer { app.live.stop(app) }
                let known = CommandApp(
                    name: "Cobalt", bundle: "org.example.cobalt",
                    url: URL(fileURLWithPath: "/Applications/Cobalt.app"), pid: 111)
                app.environment.installed = { _ in
                    if scenario == "ambiguous" { throw UserIssue("Multiple candidates.") }
                    if scenario == "installed" || scenario == "excluded" { return known }
                    throw CommandEnvironment.MissingApplication()
                }
                app.environment.focusedWindow = { _, _ in throw UserIssue("No window") }
                if scenario == "excluded" { app.preferences.excludedApps.insert(known.bundle) }
                try await send("Open Cobalt", app)
                XCTAssertTrue(names.isEmpty, scenario)
                XCTAssertTrue(app.live.choices.isEmpty, scenario)
            }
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

        func testUnsafeSequenceCannotStartAnAppOrSendAPublicLookup() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            app.environment.installed = { _ in
                XCTFail("An unresolved web title cannot be a local app")
                throw CommandEnvironment.MissingApplication()
            }
            for phrase in [
                "Open the website Blue Forest and read its hours, then open Mail",
                "Visit the site Blue Forest then open Notes",
                "Open website https://green.example, then open the website Blue Forest",
                "Open website https://green.example and type hello, then open Notes",
                "Open website Blue Forest and read the title, then look for a file on my Mac",
                "Visit the website Blue Forest and draft an email",
            ] {
                app.problem = nil
                try await send(phrase, app)
                XCTAssertNotNil(app.problem, phrase)
                XCTAssertNil(app.destinations, phrase)
                XCTAssertNil(app.inquiry, phrase)
                XCTAssertTrue(app.live.choices.isEmpty, phrase)
                XCTAssertTrue(names.isEmpty, phrase)
            }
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

        func testConjunctionIsReviewedAsPartOfTheNameWithoutTheLaterInstruction() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            for (phrase, title, play) in [
                ("Open the website Parks and Recreation", "Parks and Recreation", false),
                ("Visit the site Light and Shade and read its hours", "Light and Shade", false),
                ("Open the game Moon and Sun and help me play it", "Moon and Sun", true),
            ] {
                names.removeAll()
                try await send(phrase, app)
                XCTAssertTrue(names.isEmpty, phrase)
                let review = try XCTUnwrap(app.live.choices.first, phrase)
                XCTAssertEqual(review.action, .lookUp(title, play: play), phrase)
                app.live.choose(review, in: app)
                try await settle(app)
                XCTAssertEqual(names, [title], phrase)
                app.live.cancelLookup(app)
            }
        }

        func testTitlesAreNotShortenedByPlaybackModifiers() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            for (phrase, title) in [
                ("Open the website Winter Live", "Winter Live"),
                ("Visit the site North Online then read the front page", "North Online"),
                ("Open the site called “Echo and Play”", "Echo and Play"),
                ("Play the game called Tide Live", "Tide Live"),
            ] {
                names.removeAll()
                try await send(phrase, app)
                XCTAssertEqual(names, [title], phrase)
                app.live.cancelLookup(app)
            }
        }

        func testUnknownSuffixNeverLeavesTheMacOnCancellationOrDraftChange() async throws {
            let app = studio()
            defer { app.live.stop(app) }
            try await send("Open the game Sky and Snow by a musician", app)
            let first = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(first.action, .lookUp("Sky and Snow by a musician", play: false))
            XCTAssertTrue(names.isEmpty)
            app.live.cancelLookup(app)
            app.live.choose(first, in: app)
            try await settle(app)
            try await send("Visit the website Sea and Shore and tell me the hours", app)
            let second = try XCTUnwrap(app.live.choices.first)
            XCTAssertEqual(second.action, .lookUp("Sea and Shore", play: false))
            app.draft = "Open another site"
            app.live.choose(second, in: app)
            try await settle(app)
            XCTAssertTrue(names.isEmpty)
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
