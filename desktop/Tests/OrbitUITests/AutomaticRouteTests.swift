import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class AutomaticRouteTests: XCTestCase {
    private func makeStudio() -> Studio {
        let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
        studio.connection = .online
        studio.preferences.onboarded = true
        studio.preferences.startMode = .background
        studio.newAgent()
        studio.environment.foreground = {
            XCTFail("Named requests must never inspect the foreground app.")
            throw UserIssue("Unexpected foreground lookup.")
        }
        studio.environment.focusedWindow = { _, _ in
            XCTFail("Must not query the window.")
            throw UserIssue("Unexpected accessibility call.")
        }
        return studio
    }

    private func settle(_ studio: Studio) async throws {
        for _ in 0..<90 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(studio.launching)
    }

    private func task(_ origin: String, id: String = "private-desktop") throws -> Agent {
        let values: [String: Any] = [
            "id": id, "target": "web", "mode": "autonomous", "goal": "Open website",
            "provider": "mock", "state": "WAITING_FOR_USER", "summary": "Ready",
            "created_at": 1000.0, "updated_at": 1001.0, "priority": 5, "history": [], "metrics": [:],
            "awaiting_instruction": true, "preview": ["origin": origin],
        ]
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: values))
    }

    func testMailToNamedSiteHasNoForegroundDependencyOrAccountImport() async throws {
        let app = makeStudio()
        XCTAssertEqual(app.target, "automatic")
        app.preferences.excludedApps = ["com.apple.mail"]
        let request = "Hey, can you open chess dot com and play a game"
        app.draft = request
        let route = try await app.resolve(
            CommandIntent.parse(request), goal: request, mode: app.mode, preview: false)
        let result = try XCTUnwrap(route)
        XCTAssertEqual(result.mode, .autonomous)
        XCTAssertEqual(result.url, "https://chess.com")
        XCTAssertEqual(result.wwwAlias, "https://www.chess.com")
        XCTAssertEqual(result.goal, "play a game")
        XCTAssertFalse(result.openInChrome)
        XCTAssertNil(result.native)
        XCTAssertEqual(app.target, "automatic")
        XCTAssertEqual(app.mode, .background)
        XCTAssertNil(app.activeCommand)
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
    }

    func testWebsiteDryRunAndOfflinePreviewCannotSelectOrOpenARealTab() {
        let app = makeStudio()
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.preferences.openSitesInChrome = true
        app.mode = .dryRun
        app.draft = "open chess.com and play a game"
        app.submit()
        XCTAssertTrue(app.routePreview?.contains("Chrome sign-ins") == true)
        XCTAssertNil(app.activeCommand)
        XCTAssertFalse(app.launching)
        XCTAssertFalse(app.confirmRemote)
        app.mode = .background
        XCTAssertNil(app.routePreview)
        app.submit(localPreview: true)
        XCTAssertTrue(app.routePreview?.contains("https://chess.com") == true)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.selectingTab)
        XCTAssertNil(app.pendingRemote)
        app.draft = "Read only"
        XCTAssertNil(app.routePreview)
    }

    func testExactSiteRestrictionAndAliasMasks() async throws {
        let app = makeStudio()
        // Construct stored restrictions before connecting. This unit test
        // has no child process to receive a live revocation.
        app.connection = .offline
        let site = "https://permit.test"
        let alternate = "https://www.permit.test"
        app.draft = "open permit.test"
        XCTAssertEqual(app.permittedAlias(site), alternate)
        XCTAssertNil(app.permittedAlias(site + "/post"))
        XCTAssertNil(app.permittedAlias("https://blog.permit.test"))
        app.preferences.sites = [site]
        XCTAssertNil(app.permittedAlias(site))
        app.preferences.sites.insert(alternate)
        XCTAssertEqual(app.permittedAlias(site), alternate)
        for key in [site, alternate] {
            var mask = MaskSet()
            mask.hidden = ["protected"]
            app.preferences.masks[key] = mask
            XCTAssertNil(app.permittedAlias(site))
            app.preferences.masks[key] = nil
        }
        app.draft = "open https://permit.test"
        XCTAssertNil(app.permittedAlias(site))
        app.draft = "open permit.test:443"
        XCTAssertNil(app.permittedAlias(site))
        app.draft = "open blocked.test"
        app.connection = .online
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.problem?.contains("allowlist") == true, app.problem ?? "No error")
        XCTAssertNil(app.pendingRemote)
        XCTAssertNil(app.activeCommand)
    }

    func testSaveMaskForSealedOriginOnlyWhicheverReplyArrivesFirst() throws {
        let app = makeStudio()
        let original = "https://permit.test"
        let landed = "https://www.permit.test"
        for first in [true, false] {
            let held = try task(landed, id: first ? "one" : "two")
            let state = Snapshot(tasks: [held])
            if first { app.apply(state) }
            var request = Start(goal: "Read", mode: .autonomous, target: "web", url: original)
            request.policy.allowedOrigins = [original, landed]
            request.allowWwwRedirect = true
            app.registerWorkspace(held.id, scope: original, request: request)
            if !first {
                XCTAssertNil(app.maskScope(for: held))
                app.apply(state)
            }
            XCTAssertEqual(app.activeScopes[held.id], landed)
            XCTAssertEqual(app.maskScope(for: held), landed)
            XCTAssertNil(app.maskScope(for: try task(original, id: held.id)))
        }
    }

    func testAutomaticFollowupCannotReuseABroaderGrant() throws {
        let app = makeStudio()
        let held = try task("https://permit.test")
        app.apply(Snapshot(tasks: [held]))
        app.activeCommand = held.id
        app.activeScopes[held.id] = "https://permit.test"
        app.automaticTasks[held.id] = ContinuationAuthority(CommandScope(app))
        for mode in [Mode.dryRun, .guide, .companion, .autonomous] {
            app.mode = mode
            app.draft = "Then click Search"
            app.submit()
            XCTAssertNil(app.followup)
            XCTAssertFalse(app.launching)
            XCTAssertTrue(app.problem?.contains("mode or permissions") == true)
        }
        app.mode = .background
        app.preferences.readOnly = true
        app.submit()
        XCTAssertNil(app.followup)
        XCTAssertFalse(app.launching)
        XCTAssertEqual(app.draft, "Then click Search")
    }

    func testLiveConsentDoesNotTransferToOlderTaskAtSameEndpoint() throws {
        let app = makeStudio()
        app.preferences.provider = .openai
        app.preferences.localOnly = false
        app.externalLabels = ["PUBLIC", "PERSONAL"]
        let old = try task("https://earlier.test")
        app.apply(Snapshot(tasks: [old]))
        app.automaticTasks[old.id] = ContinuationAuthority(CommandScope(app))
        app.remoteEndpoints[old.id] = app.remoteRecipients
        app.externalLabels = ["PUBLIC"]
        app.live.start(app, listen: false, window: false, lookup: false, shareText: true)
        XCTAssertTrue(app.live.active)
        XCTAssertFalse(app.live.sharing.isEmpty)
        XCTAssertEqual(app.remoteEndpoints[old.id], app.live.sharing)
        app.draft = "Current instruction"
        app.beginFollowup(old)
        XCTAssertFalse(app.canContinueTask(old.id))
        XCTAssertNil(app.followup)
        XCTAssertEqual(app.draft, "Current instruction")
        // Also exercise late stale selection after a previously valid review.
        app.followup = old.id
        app.submitPrepared(
            route: nil, goal: app.draft, allowRemote: false, demo: false,
            executeDemo: false, localPreview: false, livePreview: false)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.pendingRemote)
        XCTAssertTrue(app.followupUnavailable)
        app.followup = nil
        app.live.stop(app)
        XCTAssertTrue(app.canContinueTask(old.id))
    }

    func testDecliningAnAutomaticFollowupNeverPinsFutureDrafts() async throws {
        let app = makeStudio()
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        let held = try task("https://permit.test")
        app.apply(Snapshot(tasks: [held]))
        app.activeCommand = held.id
        app.activeScopes[held.id] = "https://permit.test"
        app.automaticTasks[held.id] = ContinuationAuthority(CommandScope(app))
        app.remoteEndpoints[held.id] = ["https://model.invalid"]
        app.draft = "Then click Search"
        app.submit()
        XCTAssertEqual(app.pendingRemote?.followup, held.id)
        XCTAssertEqual(app.remoteRecipients, ["https://model.invalid"])
        XCTAssertNil(app.followup)
        app.declineRemote()
        app.draft = "Open elsewhere.test and read the page"
        app.submit()
        try await settle(app)
        XCTAssertEqual(app.pendingRemote?.route?.url, "https://elsewhere.test")
        XCTAssertNil(app.pendingRemote?.followup)
        XCTAssertFalse(app.remoteRecipients.contains("https://model.invalid"))
    }

    func testReadySiteTakesOrdinaryInstructionsAndExpiryCannotSwitchToTheFrontApp() async throws {
        let app = makeStudio()
        let held = try task("https://permit.test")
        app.apply(Snapshot(tasks: [held]))
        app.activeCommand = held.id
        app.activeScopes[held.id] = "https://permit.test"
        app.automaticTasks[held.id] = ContinuationAuthority(CommandScope(app))
        app.draft = "Click Play"
        var seen: ResolvedCommand?
        app.prepareAutomatic(goal: app.draft, localPreview: false, livePreview: false) { seen = $0 }
        XCTAssertEqual(seen?.continuation, held.id)
        XCTAssertEqual(seen?.readyAt, held.updatedAt)
        XCTAssertEqual(seen?.goal, app.draft)
        app.apply(Snapshot())
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.problem?.contains("no longer ready") == true)
        XCTAssertNil(app.pendingRemote)
    }

    func testScopedApprovalDoesNotSelectAnotherWebsiteAfterEditingOrClosing() async throws {
        let app = makeStudio()
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.draft = "Open example.org and read this page"
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.confirmRemote)
        XCTAssertTrue(app.remoteTarget.contains("https://example.org"))
        XCTAssertEqual(app.pendingRemote?.route?.goal, "read this page")
        app.draft = "Open another.org"
        app.submit(allowRemote: true)
        XCTAssertTrue(app.problem?.contains("task changed") == true)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.pendingRemote)
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.remoteTarget.contains("https://another.org"))
        app.endCommandEntry()
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.confirmRemote)
        XCTAssertNil(app.activeCommand)
    }

    func testNamedAppsUseOnlyExactIdentityAndMayRequestLaunch() async throws {
        let app = makeStudio()
        let identity = CommandApp(
            name: "Fixture", bundle: "org.orbit.fixture",
            url: URL(filePath: "/test/Fixture.app"), pid: nil)
        app.environment.installed = { name in
            XCTAssertEqual(name, "Fixture")
            return identity
        }
        let text = "Open Fixture and Click Run"
        let result = try await app.resolve(
            CommandIntent.parse(text), goal: text, mode: .background, preview: false)
        let route = try XCTUnwrap(result)
        XCTAssertEqual(route.target, "native:org.orbit.fixture")
        XCTAssertEqual(route.goal, "Click Run")
        XCTAssertEqual(route.mode, .background)
        XCTAssertTrue(route.launchIfNeeded)
        XCTAssertTrue(route.native?.requireStopped == true)
        app.preferences.excludedApps = [identity.bundle]
        app.draft = text
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.problem?.contains("excluded") == true)
        XCTAssertNil(app.activeCommand)
    }

    func testExcludedForegroundAndUncertainAddressNeverReadUI() async throws {
        let app = makeStudio()
        for text in ["open https://private.test/?secret=1", "open report.pdf", "Read payments.xlsx"] {
            app.draft = text
            app.submit()
            try await settle(app)
            XCTAssertNotNil(app.problem)
            XCTAssertNil(app.activeCommand)
        }
        app.environment.foreground = {
            CommandApp(
                name: "Fixture", bundle: "org.orbit.fixture", url: URL(filePath: "/test/Fixture.app"),
                pid: 99)
        }
        app.preferences.excludedApps = ["org.orbit.fixture"]
        app.draft = "Read this window"
        app.submit()
        try await settle(app)
        XCTAssertTrue(app.problem?.contains("excluded") == true)
        XCTAssertNil(app.activeCommand)
    }

    func testTerminalNeedsPickerBeforeWindowLookupOrRemoteReview() async throws {
        let terminal = CommandApp(
            name: "Console", bundle: "com.apple.Terminal",
            url: URL(filePath: "/test/Console.app"), pid: 99)
        let app = makeStudio()
        app.preferences.provider = .openai
        app.preferences.localOnly = false
        app.environment.foreground = { terminal }
        app.environment.installed = { _ in terminal }
        for mode in [Mode.background, .companion, .guide, .dryRun] {
            app.mode = mode
            app.draft = "Read this window"
            app.submit()
            try await settle(app)
            XCTAssertTrue(app.problem?.contains("Choose application") == true, mode.rawValue)
            XCTAssertNil(app.pendingRemote)
            XCTAssertNil(app.activeCommand)
        }
        app.mode = .background
        app.live.start(app, listen: false, window: false, lookup: false, shareText: true)
        defer { app.live.stop(app) }
        XCTAssertFalse(app.live.sharing.isEmpty)
        for goal in ["Read this window", "Open Console", "In Console, read the visible text"] {
            app.draft = goal
            app.submit()
            try await settle(app)
            XCTAssertTrue(app.problem?.contains("terminal") == true, goal)
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.live.appWindow.engaged)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
    }

    func testPickerPolicyUsesExactBundleAndRespectsStricterExclusions() {
        let app = makeStudio()
        app.preferences.excludedApps = ["org.example.Hidden", "COM.APPLE.TERMINAL"]
        func identity(_ bundle: String) -> CommandApp {
            CommandApp(
                name: "Terminal", bundle: bundle, url: URL(filePath: "/test/Fixture.app"), pid: 99)
        }
        for bundle in [
            "COM.APPLE.Terminal", "com.googlecode.iTerm2", "com.mitchellh.ghostty",
            "com.github.wez.wezterm", "dev.warp.Warp-Stable", "org.alacritty", "net.kovidgoyal.kitty",
        ] {
            XCTAssertTrue(CommandApp.requiresExplicitSelection(bundle), bundle)
            XCTAssertThrowsError(try app.checkAutomaticAccess(to: identity(bundle)))
        }
        for bundle in [
            "com.apple.Terminal", "ORG.EXAMPLE.hidden", "com.apple.KeychainAccess",
            "com.apple.Passwords", "com.apple.SecurityAgent",
        ] {
            XCTAssertThrowsError(try app.checkAutomaticAccess(to: identity(bundle))) { error in
                XCTAssertTrue(error.localizedDescription.contains("excluded"), bundle)
            }
        }
        XCTAssertNoThrow(try app.checkAutomaticAccess(to: identity("com.apple.Terminal.helper")))
    }

    func testNamedAppStillRoutesWhileTerminalIsFrontmost() async throws {
        let app = makeStudio()
        app.environment.foreground = {
            CommandApp(
                name: "Terminal", bundle: "com.apple.Terminal",
                url: URL(filePath: "/test/Terminal.app"), pid: 99)
        }
        app.environment.installed = { name in
            XCTAssertEqual(name, "Canvas")
            return CommandApp(
                name: name, bundle: "test.Canvas", url: URL(filePath: "/test/Canvas.app"), pid: nil)
        }
        let text = "Open Canvas and read the heading"
        let route = try await app.resolve(
            CommandIntent.parse(text), goal: text, mode: .background, preview: false)
        XCTAssertEqual(route?.target, "native:test.Canvas")
        XCTAssertEqual(route?.goal, "read the heading")
        XCTAssertEqual(route?.launchIfNeeded, true)
    }
}
