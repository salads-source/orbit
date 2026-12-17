import ApplicationServices
import Foundation
import OrbitAudio
import OrbitCore
import XCTest

@testable import OrbitAccessibility
@testable import OrbitUI

@MainActor private final class LaunchSpeech: SpeechRecognizer {
    typealias Handler = @MainActor @Sendable (VoiceEvent) -> Void
    var receiver: Handler?
    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Handler) {
        receiver = receive
    }
    func finish() { XCTFail("No device audio") }
    func cancel() { receiver = nil }
}

/// The AX reference stands for our own process. Nothing reads its attributes.
/// Test targets are synthetic and all requests end before remote consent.
@MainActor final class LiveAppWindowTests: XCTestCase {
    private var identity: CommandApp {
        CommandApp(
            name: "Ledger", bundle: "org.example.ledger",
            url: URL(filePath: "/synthetic/Ledger.app"), pid: getpid())
    }

    private func choice(_ title: String = "Journal") -> WindowChoice {
        WindowChoice(
            id: UUID(), title: "Window", owner: getpid(),
            window: AXUIElementCreateApplication(getpid()),
            identityDigest: WindowChoice.digest(
                document: "test:file", title: title,
                identifier: "fixture"))
    }

    private func makeStudio(shareImage: Bool = false) -> Studio {
        let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
        app.connection = .online
        app.preferences.onboarded = true
        app.preferences.startMode = .background
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.preferences.shareImage = shareImage
        app.preferences.planOpenRequests = true
        app.newAgent()
        let identity = identity
        let selected = choice()
        app.environment.installed = { name in
            XCTAssertEqual(name.lowercased(), identity.name.lowercased())
            return identity
        }
        app.environment.foreground = {
            XCTFail("No implicit foreground lookup after naming an app")
            throw UserIssue("Unexpected foreground lookup.")
        }
        app.environment.focusedWindow = { target, pid in
            XCTAssertEqual(target.bundle, identity.bundle)
            XCTAssertEqual(pid, identity.pid)
            return selected
        }
        app.environment.bindDocument = { $0 }
        app.live.start(app, listen: false, window: false, lookup: false)
        return app
    }

    private func settle(_ app: Studio) async throws {
        for _ in 0..<150 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(app.launching)
    }

    private func open(_ app: Studio) async throws {
        app.draft = "Open Ledger"
        app.submit()
        try await settle(app)
        XCTAssertNil(app.pendingRemote)
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertNil(app.inquiry)
        XCTAssertTrue(app.live.appWindow.engaged, app.problem ?? "")
        app.environment.focusedWindow = { _, _ in
            XCTFail("A second lookup could return a different window")
            throw UserIssue("Unexpected second lookup.")
        }
    }

    func testLocalDocumentIdentityMustMatchEveryField() {
        let window = choice()
        XCTAssertTrue(
            window.matchesLaunch(
                owner: getpid(), document: "test:file",
                title: "Journal", identifier: "fixture"))
        XCTAssertFalse(
            window.matchesLaunch(
                owner: getpid(), document: "test:other",
                title: "Journal", identifier: "fixture"))
        XCTAssertFalse(
            window.matchesLaunch(
                owner: getpid(), document: "test:file",
                title: "Journal", identifier: "different"))
        XCTAssertFalse(
            window.matchesLaunch(
                owner: getpid(), document: "test:file",
                title: "Preview", identifier: "fixture"))
        XCTAssertFalse(
            window.matchesLaunch(
                owner: getpid() + 1, document: "test:file",
                title: "Journal", identifier: "fixture"))
        XCTAssertNil(WindowChoice.digest(document: "", title: "", identifier: ""))
    }

    func testExistingAppGetsOneLocalPinAndSeparateConsentAfterFocusChanges() async throws {
        let app = makeStudio()
        defer { app.live.stop(app) }
        try await open(app)
        let reference = try XCTUnwrap(app.live.appWindow.revision)
        XCTAssertTrue(app.live.appWindow.ready)
        app.foregroundRevision = UUID()
        app.draft = "How many items are overdue?"
        app.submit()
        try await settle(app)
        let consent = try XCTUnwrap(app.pendingRemote, app.problem ?? "")
        let route = try XCTUnwrap(consent.route)
        XCTAssertEqual(route.launchReference, reference)
        XCTAssertEqual(route.target, "native:" + identity.bundle)
        XCTAssertEqual(route.title, "Ledger")
        XCTAssertNil(route.continuation)
        XCTAssertFalse(route.launchIfNeeded)
        XCTAssertTrue(app.readyTurnStillCurrent(route))
        XCTAssertNil(app.activeCommand)
        app.live.appWindow.clear(app)
        XCTAssertFalse(app.readyTurnStillCurrent(route))
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.confirmRemote)
    }

    func testForegroundMustBeRequestedOutsideAValueOrQuotation() {
        for request in [
            "What’s on my screen?", "Read this window", "Which is the foreground app?",
            "Show me what’s in front of me", "What does it say in this window?",
            "In the active window, type North into Search", "Read the current desktop",
            "Click “Enter” in the front app", "On my screen, find the button labelled “this app”",
        ] {
            XCTAssertTrue(LiveRequest.explicitScreen(request), request)
        }
        for request in [
            "Type this window into Search", "Enter my screen in the field",
            "Paste in front of me into the filter", "Fill the field with current desktop",
            "Replace North with foreground app", "Click Search and then type active window",
            "Look for “in front of me”", "Click 'This Window'", "Select ‘my screen’",
            "Highlight \u{60}front app\u{60}", #"Read the caption "current window""#,
            #"Click "Label \"My Window\"""#, "Read “current app", "Search for this window",
        ] {
            XCTAssertFalse(LiveRequest.explicitScreen(request), request)
        }
    }

    func testTypedControlLabelKeepsLaunchPinWithoutReadingForeground() async throws {
        let app = makeStudio()
        defer { app.live.stop(app) }
        try await open(app)
        let revision = try XCTUnwrap(app.live.appWindow.revision)
        app.foregroundChanged()
        for request in ["Click “This Window”", "Type my screen into Search"] {
            app.draft = request
            app.submit()
            try await settle(app)
            let route = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? request)
            XCTAssertEqual(route.target, "native:" + identity.bundle)
            XCTAssertEqual(route.launchReference, revision)
            XCTAssertEqual(route.goal, request)
            app.declineRemote()
        }
    }

    func testExplicitForegroundRequestStillSelectsTheFrontApp() async throws {
        let app = makeStudio()
        defer { app.live.stop(app) }
        try await open(app)
        let front = CommandApp(
            name: "Canvas", bundle: "org.example.canvas",
            url: URL(filePath: "/synthetic/Canvas.app"), pid: getpid())
        let window = choice("Canvas")
        app.environment.foreground = { front }
        app.environment.focusedWindow = { target, pid in
            XCTAssertEqual(target.bundle, front.bundle)
            XCTAssertEqual(pid, front.pid)
            return window
        }
        app.foregroundChanged()
        app.draft = "Read this window"
        app.submit()
        try await settle(app)
        let route = try XCTUnwrap(app.pendingRemote?.route, app.problem ?? "")
        XCTAssertEqual(route.target, "native:" + front.bundle)
        XCTAssertEqual(route.native?.window?.id, window.id)
        XCTAssertNil(route.launchReference)
        XCTAssertNil(route.continuation)
    }

    func testSpokenFollowupRequiresFinalAddressAndCurrentWindow() async throws {
        let app = makeStudio()
        defer { app.live.stop(app) }
        try await open(app)
        let speech = LaunchSpeech()
        app.live.unmute(app, using: speech)
        let first = try XCTUnwrap(speech.receiver)
        first(.partial("Orbit, when"))
        XCTAssertNil(app.pendingRemote)
        first(.final("When is it due?", confident: true, latencyMs: 1))
        try await settle(app)
        XCTAssertNil(app.pendingRemote)
        for _ in 0..<90 where !app.listening.capturing {
            try await Task.sleep(for: .milliseconds(10))
        }
        let second = try XCTUnwrap(speech.receiver)
        second(.final("Orbit, when is it due?", confident: true, latencyMs: 1))
        try await settle(app)
        let consent = try XCTUnwrap(app.pendingRemote, app.problem ?? "")
        XCTAssertEqual(consent.route?.target, "native:" + identity.bundle)
        XCTAssertEqual(consent.route?.goal.lowercased(), "when is it due?")
        app.live.stop(app)
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.readyTurnStillCurrent(consent.route))
    }

    func testMissingWindowExpiryAndPrivacyChangeLeaveAFence() async throws {
        for condition in 0..<4 {
            let app = makeStudio(shareImage: condition == 3)
            defer { app.live.stop(app) }
            switch condition {
            case 0:
                app.environment.bindDocument = { _ in throw UserIssue("No stable handle") }
            case 1:
                app.live.appWindow.testLifetime = .milliseconds(40)
            case 2: break
            default:
                app.environment.focusedWindow = { _, _ in
                    XCTFail("Image mode cannot open a text-only handoff")
                    throw CancellationError()
                }
            }
            try await open(app)
            if condition == 1 { try await Task.sleep(for: .milliseconds(100)) }
            if condition == 2 {
                // A policy edit stops the whole session. Only deliver a late
                // result from that session, never simulate a new typed command.
                let previous = CommandScope(app)
                app.preferences.excludedApps = [identity.bundle]
                XCTAssertFalse(app.live.active)
                XCTAssertFalse(app.live.appWindow.engaged)
                app.receiveSpeech(
                    .final("Click the first row", confident: true, latencyMs: 2),
                    mode: .continuous, initial: previous)
                XCTAssertNil(app.pendingRemote)
                XCTAssertNil(app.inquiry)
                XCTAssertTrue(app.draft.isEmpty)
                continue
            }
            app.draft = "Click the first row"
            app.submit()
            try await settle(app)
            XCTAssertNil(app.pendingRemote)
            XCTAssertNil(app.inquiry)
            XCTAssertNotNil(app.problem, "Condition \(condition)")
            XCTAssertTrue(app.controlPhrase("finish workspace"))
            XCTAssertFalse(app.live.appWindow.engaged)
        }
    }

    func testLateRemoteApprovalIsDiscardedWhenLaunchTimesOut() async throws {
        let app = makeStudio()
        defer { app.live.stop(app) }
        app.live.appWindow.testLifetime = .milliseconds(230)
        try await open(app)
        app.draft = "Read the visible text"
        app.submit()
        try await settle(app)
        let consent = try XCTUnwrap(app.pendingRemote)
        try await Task.sleep(for: .milliseconds(280))
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.readyTurnStillCurrent(consent.route))
        XCTAssertFalse(app.live.appWindow.ready)
        XCTAssertTrue(app.live.appWindow.engaged)
    }

    func testSeparateLaunchNeedsBothItsOwnNativeHandleAndCompletedReceipt() throws {
        for mismatch in [false, true] {
            let app = makeStudio()
            defer { app.live.stop(app, cancelWork: false) }
            let id = "new-stopped"
            let target = "native:" + identity.bundle
            let command = ResolvedCommand(
                target: target, title: identity.name, mode: .background,
                goal: "Open application",
                native: NativeTarget(
                    bundle: identity.bundle,
                    application: identity.url,
                    requireStopped: true),
                launchIfNeeded: true)
            app.live.track(id, session: app.live.id)
            app.activeCommand = id
            let ref = app.live.appWindow
            ref.remember(command, task: id, in: app)
            XCTAssertEqual(ref.opening, id)
            XCTAssertThrowsError(try ref.route("Read", in: app))
            let opened = NativeTarget(
                bundle: identity.bundle, application: identity.url, window: choice())
            ref.received(opened, id: mismatch ? "wrong" : id, in: app)
            XCTAssertThrowsError(try ref.route("Read", in: app))
            let packet: [String: Any] = [
                "id": id, "target": target, "mode": "background", "goal": "Open application",
                "state": "COMPLETED", "provider": "mock", "summary": "Opened",
                "created_at": 1000, "updated_at": 1001, "priority": 5,
                "history": [], "metrics": [:],
            ]
            let task = try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: packet))
            app.apply(Snapshot(tasks: [task]))
            if mismatch {
                XCTAssertThrowsError(try ref.route("Read", in: app))
            } else {
                let followup = try ref.route("Read", in: app)
                XCTAssertEqual(followup.native?.window?.id, opened.window?.id)
                XCTAssertFalse(followup.launchIfNeeded)
                XCTAssertNil(followup.continuation)
            }
        }
    }

    func testExplicitDocumentSwitchDoesNotGrantAReadOrCancelAnIndependentAgent() async throws {
        let app = makeStudio()
        defer { app.live.stop(app, cancelWork: false) }
        try await open(app)
        let link = app.live.appWindow
        let earlier = try link.route("Read the balance", in: app)
        try app.live.selectDocument(in: app)
        XCTAssertFalse(link.engaged)
        XCTAssertFalse(link.valid(earlier, in: app))
        for ready in [false, true] {
            let packet: [String: Any] = [
                "id": "separate", "target": "native:" + identity.bundle,
                "mode": "background", "goal": "Read a row",
                "state": ready ? "WAITING_FOR_USER" : "EXECUTING", "provider": "mock",
                "summary": "Synthetic", "created_at": 1000, "updated_at": 1001,
                "priority": 5, "history": [], "metrics": [:], "awaiting_instruction": ready,
            ]
            let task = try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: packet))
            app.apply(Snapshot(tasks: [task]))
            app.activeCommand = task.id
            app.live.track(task.id, session: app.live.id)
            app.readyWorkspace = task.id
            if ready {
                try app.live.selectDocument(in: app)
                XCTAssertNil(app.readyWorkspace)
                XCTAssertNil(app.activeCommand)
                XCTAssertTrue(app.live.owns(task.id))
                XCTAssertTrue(app.snapshot.tasks[0].awaitingInstruction == true)
            } else {
                XCTAssertThrowsError(try app.live.selectDocument(in: app))
                XCTAssertEqual(app.activeCommand, task.id)
            }
        }
        XCTAssertNil(app.pendingRemote)
        XCTAssertNil(app.reader.grant)
    }
}
