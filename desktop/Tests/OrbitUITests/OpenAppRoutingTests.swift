import ApplicationServices
import Foundation
import OrbitAudio
import OrbitCore
import XCTest

@testable import OrbitAccessibility
@testable import OrbitUI

@MainActor private final class NamedAppSpeech: SpeechRecognizer {
    typealias Receiver = @MainActor @Sendable (VoiceEvent) -> Void
    var receiver: Receiver?
    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Receiver) {
        XCTAssertEqual(mode, .continuous)
        receiver = receive
    }
    func finish() { XCTFail("No partial speech should be submitted.") }
    func cancel() { receiver = nil }
}

/// Synthetic routing stops at destination review. The optional running-app
/// check only resolves our own fixture's identity. Neither path reads windows.
@MainActor final class OpenAppRoutingTests: XCTestCase {
    private func makeApp(
        _ name: String = "PaperStudio", bundle: String = "example.studio",
        pid: pid_t = getpid()
    ) -> CommandApp {
        CommandApp(name: name, bundle: bundle, url: URL(filePath: "/samples/\(name).app"), pid: pid)
    }

    private func studio(_ apps: [CommandApp]) -> Studio {
        let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
        app.connection = .online
        app.preferences.onboarded = true
        app.preferences.startMode = .background
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.newAgent()
        app.environment.foreground = {
            XCTFail("A named command must not fall back to the front app.")
            throw UserIssue("Unexpected foreground lookup.")
        }
        app.environment.installed = { _ in throw CommandEnvironment.MissingApplication() }
        app.environment.runningMatch = { try RunningAppChoice.unique($0, among: apps) }
        app.environment.bindDocument = { window in
            var choice = window
            choice.identityDigest = WindowChoice.digest(
                document: "sample:original", title: "Local", identifier: "editor")
            return choice
        }
        app.environment.focusedWindow = { _, pid in
            XCTAssertEqual(pid, getpid())
            return WindowChoice(
                id: UUID(), title: "Local", owner: pid,
                window: AXUIElementCreateApplication(pid))
        }
        return app
    }

    private func settle(_ app: Studio) async throws {
        for _ in 0..<150 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(app.launching)
    }

    #if ORBIT_OPEN_APP_CHECK
        func testRunningFixtureResolvesByNameWithoutWindowAccess() async throws {
            let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
                url.deletingLastPathComponent()
            }
            let expected = root.appendingPathComponent("build/OrbitFixture.app", isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
            let environment = CommandEnvironment.live
            let match = try XCTUnwrap(
                environment.runningMatch("Orbit Fixture"), "Open the local fixture first.")
            XCTAssertEqual(match.url, expected)
            XCTAssertEqual(match.bundle, "org.orbit.fixture")
            XCTAssertNotNil(match.pid)
            XCTAssertEqual(try environment.runningMatch("OrbitFixture"), match)
        }
    #endif

    func testUninstalledRunningAppNeedsOneExactNameAndProcess() throws {
        let match = makeApp()
        for name in ["paperstudio", "PaperStudio", "paper studio"] {
            XCTAssertEqual(try RunningAppChoice.unique(name, among: [match]), match)
        }
        for name in [
            "studio", "Paper", "aperStudio", "Paper Studios", "Paper St udio", "../PaperStudio",
        ] {
            XCTAssertNil(try RunningAppChoice.unique(name, among: [match]))
        }
        for other in [
            makeApp(pid: 5), makeApp("OtherName"),
            makeApp("Paper Studio", bundle: "example.also"), makeApp(bundle: "example.other"),
        ] {
            XCTAssertThrowsError(try RunningAppChoice.unique("Paper Studio", among: [match, other]))
        }
        XCTAssertThrowsError(try RunningAppChoice.unique("PaperStudio", among: [makeApp(pid: 0)]))
        XCTAssertThrowsError(
            try RunningAppChoice.unique("PaperStudio", among: [makeApp(bundle: "bad\nid")]))
    }

    func testTypedMultiStepRequestReviewsOpenWindowAndSurvivesAppSwitch() async throws {
        let candidate = makeApp()
        let app = studio([candidate])
        app.draft = "In Paper Studio, type Cedar into Search then click Find"
        app.submit()
        try await settle(app)
        let approved = try XCTUnwrap(app.pendingRemote, app.problem ?? "No review")
        let route = try XCTUnwrap(approved.route)
        XCTAssertEqual(route.mode, .background)
        XCTAssertEqual(route.target, "native:" + candidate.bundle)
        XCTAssertEqual(route.goal, "type Cedar into Search then click Find")
        XCTAssertEqual(route.openApp?.app, candidate)
        XCTAssertFalse(route.launchIfNeeded)
        XCTAssertEqual(route.native?.window?.owner, candidate.pid)
        let window = try XCTUnwrap(route.native?.window)
        XCTAssertTrue(
            window.matchesLaunch(
                owner: getpid(), document: "sample:original", title: "Local", identifier: "editor"))
        XCTAssertFalse(
            window.matchesLaunch(
                owner: getpid(), document: "sample:other", title: "Local", identifier: "editor"))
        XCTAssertTrue(app.targetReviewMessage.contains(candidate.bundle))
        XCTAssertTrue(app.targetReviewMessage.contains("Provider charges"))
        XCTAssertFalse(app.targetReviewMessage.contains("/samples/"))
        app.foregroundChanged()
        XCTAssertEqual(approved, CommandScope(app, route: route))
        XCTAssertNoThrow(try app.validateOpenApp(route))
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
        app.declineRemote()
        XCTAssertNil(app.pendingRemote)
    }

    func testReplacedOrClosedProcessInvalidatesReviewBeforeStarting() async throws {
        let first = makeApp()
        for replacement in [[], [makeApp(pid: 5)], [makeApp(bundle: "other.copy")], [first, first]] {
            let app = studio([first])
            app.draft = "In PaperStudio, click Show notes"
            app.submit()
            try await settle(app)
            XCTAssertTrue(app.confirmRemote)
            app.environment.runningMatch = { try RunningAppChoice.unique($0, among: replacement) }
            app.submit(allowRemote: true)
            XCTAssertEqual(app.problem, RunningAppChoice.changed.localizedDescription)
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.launching)
            XCTAssertNil(app.activeCommand)
        }
    }

    func testSwitchWhileResolvingANamedAppNeverRetargetsOrAdmitsEdits() async throws {
        for changed in [false, true] {
            let app = studio([makeApp()])
            let seal = app.environment.bindDocument
            app.environment.bindDocument = { [weak app] window in
                app?.foregroundChanged()
                if changed { app?.draft = "In another app, read the first line" }
                return try await seal(window)
            }
            app.draft = "In Paper Studio, click Show notes"
            app.submit()
            try await settle(app)
            if changed {
                XCTAssertNil(app.pendingRemote)
            } else {
                XCTAssertEqual(app.pendingRemote?.route?.target, "native:example.studio")
                XCTAssertEqual(app.pendingRemote?.route?.goal, "click Show notes")
            }
            XCTAssertNil(app.activeCommand)
        }
    }

    func testWrongWindowOwnerNeverReachesReview() async throws {
        let app = studio([makeApp()])
        app.environment.backgroundWindow = { _, _ in
            WindowChoice(
                id: UUID(), title: "Unrelated", owner: getpid() + 1,
                window: AXUIElementCreateApplication(getpid()))
        }
        app.draft = "In Paper Studio, type Larch into Search then click Find"
        app.submit()
        try await settle(app)
        XCTAssertNotNil(app.problem)
        XCTAssertNil(app.pendingRemote)
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
    }

    func testUnidentifiableDocumentStopsBeforeReview() async throws {
        let app = studio([makeApp()])
        app.environment.bindDocument = { $0 }
        app.draft = "In Paper Studio, click the outline"
        app.submit()
        try await settle(app)
        XCTAssertEqual(app.problem, RunningAppChoice.changed.localizedDescription)
        XCTAssertNil(app.pendingRemote)
        XCTAssertNil(app.activeCommand)
    }

    func testFixtureRequestByNameFromAnotherAppStopsAtReview() async throws {
        let fixture = makeApp("OrbitFixture", bundle: "org.orbit.fixture")
        for text in [
            "In Orbit Fixture, type Mango into Search then click Run search",
            "In Orbit Fixture type Mango into Search then click Run search",
            "Open OrbitFixture and type Mango into Search then click Run search",
            "Okay, let’s open Orbit Fixture and type Mango into Search then click Run search",
            "Could you bring up Orbit Fixture and type Mango into Search then click Run search",
        ] {
            let app = studio([fixture])
            app.preferences.planOpenRequests = true
            app.live.start(app, listen: false, window: false, lookup: false, shareText: true)
            defer { app.live.stop(app) }
            app.testTranscript(text, final: false)
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.draft.isEmpty)
            app.testTranscript(text, final: true)
            try await settle(app)
            let route = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? text)
            XCTAssertEqual(route.target, "native:org.orbit.fixture")
            XCTAssertEqual(route.goal, "type Mango into Search then click Run search")
            XCTAssertEqual(app.remoteTarget, "OrbitFixture")
            XCTAssertNil(app.activeCommand)
            app.declineRemote()
        }
    }

    func testOriginalUnnamedSearchDoesNotReadTerminal() async throws {
        let app = studio([])
        let terminal = makeApp("Terminal", bundle: "com.apple.Terminal")
        app.environment.foreground = { terminal }
        app.environment.focusedWindow = { _, _ in
            XCTFail("Terminal was queried")
            throw UserIssue("Unexpected access")
        }
        app.draft = "Type mango into search then click Run search"
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.problem?.contains("terminal") == true)
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.activeCommand)
    }

    func testOpenEndedNamedGoalsUseTheContinuousFinalAndPreserveValues() async throws {
        for (sentence, goal) in [
            ("Orbit, in Paper Studio, rotate the page", "rotate the page"),
            ("Hey Orbit, in Paper Studio redistribute the rows", "redistribute the rows"),
            (
                "Orbit in Paper Studio align “NORTH  East” then mirror it",
                "align “NORTH  East” then mirror it"
            ),
            (
                "Orbit, could you in Paper Studio arrange layers then click Fit",
                "arrange layers then click Fit"
            ),
        ] {
            let app = studio([makeApp()])
            app.preferences.planOpenRequests = true
            let speech = NamedAppSpeech()
            app.live.start(app, listen: true, window: false, lookup: false, using: speech)
            defer { app.live.stop(app) }
            let receive = try XCTUnwrap(speech.receiver)
            receive(.partial(sentence))
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.snapshot.tasks.isEmpty && app.draft.isEmpty)
            receive(.final(sentence, confident: true, latencyMs: 4))
            try await settle(app)
            let route = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? sentence)
            XCTAssertEqual(route.goal, goal)
            XCTAssertEqual(route.target, "native:example.studio")
            XCTAssertEqual(route.openApp?.app, makeApp())
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
            XCTAssertFalse(app.listening.capturing)
        }
    }

    func testNamedGoalDoesNotUpgradeAmbientOrApprovalSpeech() async throws {
        for sentence in [
            "In Paper Studio, rotate the page", "In Paper Studio rotate then click Next",
            "We told Orbit in Paper Studio to rotate the page", "Orbit, in Paper Studio approve",
            "Orbit, in Paper Studio, please confirm that", "Orbit, in Paper Studio go ahead",
            "Orbit, in Paper Studio allow once", "Orbit, in Paper Studio resume",
            "Orbit, in Missing Studio rearrange the colors",
        ] {
            let app = studio([makeApp()])
            app.environment.focusedWindow = { _, _ in
                XCTFail("An invalid utterance reached window lookup."); throw CancellationError()
            }
            let speech = NamedAppSpeech()
            app.live.start(app, listen: true, window: false, lookup: false, using: speech)
            defer { app.live.stop(app) }
            let receive = try XCTUnwrap(speech.receiver)
            receive(.final(sentence, confident: true, latencyMs: 4))
            try await settle(app)
            XCTAssertNil(app.pendingRemote, sentence)
            XCTAssertNil(app.inquiry)
            XCTAssertTrue(app.live.choices.isEmpty && app.snapshot.tasks.isEmpty)
        }
    }

    func testTypedAppBoundaryNeedsAnExactUniquePermittedName() async throws {
        let editor = makeApp("Slate Board")
        let other = makeApp("Slate", bundle: "example.short")
        for (apps, sentence, allowed) in [
            ([editor], "In Slate Board regroup columns by Team", true),
            ([editor, other], "In Slate Board regroup columns by Team", false),
            ([other], "In Slate Board, regroup columns by Team", false),
            ([editor], "In Slat regroup columns by Team", false),
            ([editor, other], "In Slate Board", false),
            (
                [makeApp("Slate Board", bundle: "com.apple.Terminal")], "In Slate Board regroup columns",
                false
            ),
        ] {
            let app = studio([])
            app.live.start(app, listen: false, window: false, lookup: false, shareText: true)
            defer { app.live.stop(app) }
            XCTAssertFalse(app.live.sharing.isEmpty)
            app.environment.installed = { name in
                guard let match = apps.first(where: { $0.name == name }) else {
                    throw CommandEnvironment.MissingApplication()
                }
                return match
            }
            if !allowed {
                app.environment.focusedWindow = { _, _ in
                    XCTFail("An ambiguous or restricted target was read."); throw CancellationError()
                }
            }
            app.draft = sentence
            app.submit()
            try await settle(app)
            XCTAssertEqual(app.pendingRemote != nil, allowed, sentence)
            if allowed {
                XCTAssertEqual(app.pendingRemote?.route?.goal, "regroup columns by Team")
                XCTAssertNil(app.pendingRemote?.route?.openApp)
                XCTAssertTrue(app.pendingRemote?.route?.inferredAppBoundary == true)
            } else {
                XCTAssertNotNil(app.problem)
            }
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
    }

    func testEditedNamedGoalOrUncertainVoiceStopsBeforeWindowLookup() async throws {
        for confident in [true, false] {
            let app = studio([])
            let speech = NamedAppSpeech()
            let candidate = makeApp("Canvas")
            var lookups = 0
            app.environment.installed = { [weak app] _ in
                lookups += 1
                app?.draft = "New request"
                return candidate
            }
            app.environment.focusedWindow = { _, _ in
                XCTFail("The original command is no longer valid."); throw CancellationError()
            }
            app.live.start(app, listen: true, window: false, lookup: false, using: speech)
            defer { app.live.stop(app) }
            let receive = try XCTUnwrap(speech.receiver)
            let sentence = "Orbit, in Canvas straighten the horizon"
            receive(.final(sentence, confident: confident, latencyMs: 4))
            try await settle(app)
            XCTAssertEqual(lookups, confident ? 1 : 0)
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
    }

    func testSingleWindowFallbackOnlyForExplicitBackgroundApp() async throws {
        let candidate = makeApp()
        let app = studio([candidate])
        app.environment.foreground = { candidate }
        app.environment.installed = { _ in candidate }
        var backgroundLookups = 0
        let ordinary = app.environment.focusedWindow
        app.environment.backgroundWindow = { target, pid in
            backgroundLookups += 1
            return try await ordinary(target, pid)
        }
        let named = CommandIntent.application(name: "PaperStudio", instruction: "Read")
        for mode: Mode in [.guide, .dryRun, .companion, .background] {
            _ = try await app.resolve(.current, goal: "Read", mode: mode, preview: false)
            XCTAssertEqual(backgroundLookups, 0)
            _ = try await app.resolve(named, goal: "Read", mode: mode, preview: false)
            XCTAssertEqual(backgroundLookups, mode == .background ? 1 : 0)
        }
    }

    func testAutomaticBindsDocumentsForInstalledAndFrontAppsBeforeReview() async throws {
        let candidate = makeApp()
        for command in ["In PaperStudio, read the heading", "Read the heading"] {
            let app = studio([candidate])
            app.environment.foreground = { candidate }
            app.environment.installed = { _ in candidate }
            app.draft = command
            app.submit()
            try await settle(app)
            let route = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? command)
            XCTAssertNil(route.openApp)
            let choice = try XCTUnwrap(route.native?.window)
            XCTAssertTrue(
                choice.matchesLaunch(
                    owner: getpid(), document: "sample:original", title: "Local", identifier: "editor"))
            XCTAssertFalse(
                choice.matchesLaunch(
                    owner: getpid(), document: "sample:changed", title: "Local", identifier: "editor"))
            app.declineRemote()
            app.environment.bindDocument = { $0 }
            app.submit()
            try await settle(app)
            XCTAssertNil(app.pendingRemote)
            XCTAssertNotNil(app.problem)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
    }

    func testSpokenWindowReusingSameHandleMustStillShowOriginalDocument() async throws {
        let candidate = makeApp()
        let app = studio([candidate])
        app.environment.foreground = { candidate }
        let target = NativeTarget(bundle: candidate.bundle, application: candidate.url)
        let handle = try await app.environment.focusedWindow(target, getpid())
        app.environment.focusedWindow = { _, _ in handle }
        let goal = "Read this window"
        let original = try await app.environment.bindDocument(handle)
        let match = try await app.resolve(
            .current, goal: goal, mode: .background, preview: false,
            spokenFocus: SpokenFocus(startedMs: 1, window: original))
        XCTAssertEqual(match?.native?.window?.id, handle.id)
        var changed = original
        changed.identityDigest = WindowChoice.digest(
            document: "sample:other", title: "Local", identifier: "editor")
        for prior in [changed, handle] {
            do {
                _ = try await app.resolve(
                    .current, goal: goal, mode: .background, preview: false,
                    spokenFocus: SpokenFocus(startedMs: 1, window: prior))
                XCTFail("The reviewed document was replaced or unidentifiable")
            } catch let error as UserIssue {
                XCTAssertEqual(error.message, SpokenFocus.changed.message)
            }
        }
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
    }

    func testReviewStillRequiredForLocalAndLiveWithoutAppPermissions() async throws {
        for offline in [true, false] {
            let app = studio([makeApp()])
            if offline {
                app.preferences.provider = .mock
                app.preferences.localOnly = true
            } else {
                app.live.start(app, listen: false, window: false, lookup: false, shareText: true)
                XCTAssertFalse(app.live.sharing.isEmpty)
            }
            app.draft = "In PaperStudio, read the headings"
            app.submit()
            try await settle(app)
            XCTAssertTrue(app.confirmRemote, app.problem ?? "Skipped open app review")
            XCTAssertEqual(app.pendingRemote?.route?.openApp?.app, makeApp())
            XCTAssertEqual(app.targetReviewMessage.contains("local provider"), offline)
            XCTAssertNil(app.activeCommand)
            app.declineRemote()
            app.live.stop(app)
        }
    }

    func testNoFallbackForLaunchGeneratedPlanOrAmbiguousInstall() async throws {
        let app = studio([])
        app.environment.runningMatch = { _ in
            XCTFail("Unexpected running app lookup"); return nil
        }
        app.environment.focusedWindow = { _, _ in
            XCTFail("AX accessed"); throw UserIssue("No")
        }
        let command = "In PaperStudio, click Help"
        for text in ["Open PaperStudio", "In Mail, read the subject", "In PaperStudio, click Help"] {
            app.draft = text
            if text == command {
                app.environment.installed = { _ in throw UserIssue("Ambiguous installation") }
            }
            app.submit()
            try await settle(app)
            XCTAssertNotNil(app.problem)
            XCTAssertNil(app.pendingRemote)
        }
        app.environment.installed = { _ in throw CommandEnvironment.MissingApplication() }
        app.draft = "Do some research"
        do {
            _ = try await app.resolve(
                CommandIntent.parse(command), goal: command, mode: .background, preview: false)
            XCTFail("Inferred app selected without the user naming it")
        } catch is CommandEnvironment.MissingApplication {}
    }

    func testTerminalExclusionsAndAmbiguityStopBeforeAX() async throws {
        let first = makeApp()
        for apps in [[makeApp(bundle: "com.apple.Terminal")], [first, first], [first]] {
            let app = studio(apps)
            app.preferences.excludedApps = [first.bundle.uppercased()]
            app.environment.focusedWindow = { _, _ in
                XCTFail("AX accessed"); throw UserIssue("No")
            }
            app.draft = "In Paper Studio, type Juniper into the filter"
            app.submit()
            try await settle(app)
            XCTAssertNotNil(app.problem)
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
    }

    func testAppHintIsLocalAndDraftSwitchCannotRetargetSilently() async throws {
        let app = studio([])
        XCTAssertNil(app.automaticAppHint)
        app.beginCommandEntry()
        let first = makeApp()
        app.environment.foreground = { first }
        XCTAssertEqual(app.automaticAppHint, "Front · PaperStudio")
        app.draft = "Read this window"
        app.foregroundChanged()
        let second = makeApp("Notebook", bundle: "example.book")
        app.environment.foreground = { second }
        XCTAssertEqual(app.automaticAppHint, "Front · Notebook")
        app.submit()
        XCTAssertTrue(app.problem?.contains("front app changed") == true)
        XCTAssertNil(app.pendingRemote)
        app.submit()
        try await settle(app)
        XCTAssertEqual(app.pendingRemote?.route?.target, "native:example.book")
        app.declineRemote()
        app.preferences.excludedApps = [second.bundle]
        XCTAssertEqual(app.automaticAppHint, "Protected app")
        let shell = makeApp("Console", bundle: "com.apple.Terminal")
        app.environment.foreground = { shell }
        XCTAssertEqual(app.automaticAppHint, "Terminal blocked")
        app.endCommandEntry()
        XCTAssertNil(app.automaticAppHint)
    }

    func testNamedHintUsesOnlyUserSuppliedDestinationUntilReview() async throws {
        let app = studio([makeApp()])
        app.beginCommandEntry()
        app.draft = "Open https://example.org/unshared/path and read the heading"
        XCTAssertEqual(app.automaticAppHint, "Requested · example.org")
        app.draft = "In Paper Studio, type Cedar into Search then click Find"
        XCTAssertEqual(app.automaticAppHint, "Requested · Paper Studio")
        app.submit()
        try await settle(app)
        XCTAssertEqual(app.automaticAppHint, "Review · PaperStudio")
        app.declineRemote()
        app.endCommandEntry()
        XCTAssertNil(app.automaticAppHint)
    }
}
