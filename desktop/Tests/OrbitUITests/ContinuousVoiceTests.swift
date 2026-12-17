import Foundation
import Observation
import OrbitAudio
import OrbitCore
import XCTest

@testable import OrbitUI

/// Retain old callbacks deliberately. Late Apple/Whisper results must not be
/// attributed to another phrase even after the microphone has been rearmed.
@MainActor private final class SyntheticRecognizer: SpeechRecognizer {
    typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
    var callbacks: [Callback] = []
    var cancellations = 0

    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
        XCTAssertEqual(mode, .continuous)
        XCTAssertFalse(configuration.appleNetwork)
        callbacks.append(receive)
    }
    func finish() { XCTFail("Stopping continuous listening must discard pending input") }
    func cancel() { cancellations += 1 }
    func emit(_ event: VoiceEvent) { callbacks.last?(event) }
}

@MainActor @Observable private final class SyntheticPlayback {
    var active = false
}

@MainActor final class ContinuousVoiceTests: XCTestCase {
    private func studio() -> Studio {
        let app = Studio(testDirectory: FileManager.default.temporaryDirectory)
        app.connection = .online
        app.target = "demo"
        app.preferences.continuousVoice = true
        app.preferences.sendDictation = true
        return app
    }

    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line)
        async throws
    {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Voice session did not settle", file: file, line: line)
    }

    private func task(
        _ state: Agent.State, ready: Bool = false, updated: Double = 120, id: String = "task",
        target: String = "demo", privateOrigin: String? = nil
    ) throws -> Agent {
        var item: [String: Any] = [
            "id": id, "target": target, "mode": "guide", "goal": "Synthetic search",
            "provider": "mock", "state": state.rawValue, "summary": "Result",
            "created_at": 100, "updated_at": updated, "priority": 5, "history": [], "metrics": [:],
        ]
        if ready {
            item["awaiting_instruction"] = true
        } else if state == .waitingForUser {
            item["confirmation"] = [
                "nonce": "review", "description": "Check action", "verb": "click",
                "expires_at": 4_000_000_000,
            ]
        }
        if let privateOrigin {
            item["mode"] = "autonomous"
            item["preview"] = ["origin": privateOrigin]
        }
        return try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: item))
    }

    private func listeningToReadySite(live: Bool = false) throws -> (Studio, SyntheticRecognizer, Agent)
    {
        let app = studio()
        app.target = "automatic"
        app.mode = .background
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        if live { app.live.start(app, listen: false, window: false, lookup: false) }
        let site = "https://fixture.invalid"
        let held = try task(.waitingForUser, ready: true, target: "web", privateOrigin: site)
        app.apply(Snapshot(tasks: [held]))
        app.activeCommand = held.id
        if live { app.live.track(held.id, session: app.live.id) }
        app.activeScopes[held.id] = site
        app.automaticTasks[held.id] = ContinuationAuthority(CommandScope(app))
        app.remoteEndpoints[held.id] = ["https://model.invalid"]
        app.environment.foreground = {
            XCTFail("A private question must never follow the physical foreground.")
            throw UserIssue("No foreground is available.")
        }
        let input = SyntheticRecognizer()
        if live {
            app.live.unmute(app, using: input)
        } else {
            app.listening.start(app, using: input) { false }
        }
        return (app, input, held)
    }

    func testLiveAddressedQuestionKeepsTheReadyRecipientAndConsent() async throws {
        for switched in [false, true] {
            let (app, input, held) = try listeningToReadySite(live: true)
            defer { app.live.stop(app, cancelWork: false) }
            input.emit(.partial("Hey Orbit, when"))
            if switched { app.foregroundChanged() }
            XCTAssertFalse(app.confirmRemote)
            XCTAssertTrue(app.draft.isEmpty)
            input.emit(.final("Hey Orbit, when does it open?", confident: true, latencyMs: 1))
            try await waitFor { !app.launching }
            XCTAssertEqual(app.pendingRemote?.followup, held.id)
            XCTAssertEqual(app.pendingRemote?.draft, "when does it open?")
            XCTAssertTrue(app.confirmRemote)
            XCTAssertFalse(app.microphoneActive)
            XCTAssertEqual(app.snapshot.tasks.count, 1)
        }
    }

    func testLiveUnaddressedOrRetargetedSpeechDoesNotReachTheReadyPage() async throws {
        for phrase in ["When does it open?", "Orbit, what does it say in this window?"] {
            let (app, input, _) = try listeningToReadySite(live: true)
            defer { app.live.stop(app, cancelWork: false) }
            input.emit(.partial("When"))
            if phrase.hasPrefix("Orbit") { app.foregroundChanged() }
            input.emit(.final(phrase, confident: true, latencyMs: 1))
            try await waitFor { input.callbacks.count == 2 }
            XCTAssertNil(app.pendingRemote)
            XCTAssertFalse(app.launching)
            XCTAssertTrue(app.draft.isEmpty)
        }
    }

    func testOnlyAnAddressedPrivateQuestionCanSurviveForegroundChanges() async throws {
        let (app, input, held) = try listeningToReadySite()
        defer { app.cancelVoice() }
        let question = "Orbit, when does it open?"
        input.emit(.partial("Orbit, when"))
        for _ in 0..<3 {
            app.foregroundChanged()
            await Task.yield()
        }
        XCTAssertTrue(app.microphoneActive)
        XCTAssertEqual(input.callbacks.count, 1)
        XCTAssertTrue(app.draft.isEmpty)
        input.emit(.final(question, confident: true, latencyMs: 4))
        XCTAssertEqual(app.pendingRemote?.followup, held.id)
        XCTAssertEqual(app.pendingRemote?.draft, question)
        XCTAssertEqual(app.remoteRecipients, ["https://model.invalid"])
        XCTAssertFalse(app.microphoneActive)
        XCTAssertTrue(app.confirmRemote)
        XCTAssertFalse(app.launching)
    }

    func testInterruptionOfPrivateSpeechAfterSwitchStopsWithoutReusingAPartial() throws {
        for failure in [true, false] {
            let (app, input, _) = try listeningToReadySite()
            defer { app.cancelVoice() }
            input.emit(.partial("Orbit, stop"))
            app.foregroundChanged()
            if failure {
                input.emit(.failed("Synthetic input interrupted"))
                XCTAssertEqual(app.problem, "Synthetic input interrupted")
            } else {
                input.emit(.final("Orbit, stop listening", confident: false, latencyMs: 2))
                XCTAssertNil(app.problem)
            }
            XCTAssertFalse(app.listeningContinuously)
            XCTAssertFalse(app.microphoneActive)
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.draft.isEmpty)
            XCTAssertTrue(app.voiceTranscript.isEmpty)
            XCTAssertFalse(app.launching)
        }
    }

    func testAmbiguousSpeechAndExpiredPrivateTargetsDoNotCrossApps() async throws {
        for phrase in [
            "When does it open?", "Orbit, what does it show in this window?",
            "Orbit, click the first result", "Orbit, open another.test",
            "Orbit, what is its status? Change the active settings.",
            "Orbit, where is it and then delete the record?",
        ] {
            let (app, input, _) = try listeningToReadySite()
            defer { app.cancelVoice() }
            input.emit(.partial("Orbit"))
            app.foregroundChanged()
            input.emit(.final(phrase, confident: true, latencyMs: 4))
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.draft.isEmpty)
            XCTAssertFalse(app.launching)
            try await waitFor { input.callbacks.count == 2 }
        }
        for expire in 0...4 {
            let (app, input, held) = try listeningToReadySite()
            defer { app.cancelVoice() }
            input.emit(.partial("Orbit, when"))
            app.foregroundChanged()
            switch expire {
            case 0: app.apply(Snapshot())
            case 1: app.readyWorkspace = nil
            case 2: app.automaticTasks[held.id] = nil
            case 3: app.activeScopes[held.id] = "https://elsewhere.invalid"
            default: app.apply(Snapshot(tasks: [try task(.waitingForUser)]))
            }
            input.emit(.final("Orbit, when does it open?", confident: true, latencyMs: 3))
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.draft.isEmpty)
            XCTAssertTrue(app.voiceTranscript.isEmpty)
            XCTAssertFalse(app.launching)
        }
    }

    func testRepeatedImmediateSilentFailuresStopAndExplicitRestartIsClean() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        for count in 1...3 {
            try await waitFor { input.callbacks.count == count }
            input.emit(.final("", confident: false, latencyMs: 0))
        }
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertNotNil(app.problem)
        XCTAssertTrue(app.draft.isEmpty)
        app.problem = nil
        app.listening.start(app, using: input) { false }
        XCTAssertTrue(app.microphoneActive)
        input.callbacks.first?(.final("Emergency stop", confident: true, latencyMs: 0))
        XCTAssertFalse(app.emergency)
        input.emit(.final("", confident: false, latencyMs: 0))
        try await waitFor { input.callbacks.count == 5 }
        XCTAssertTrue(app.microphoneActive)
    }

    func testSpeakVerifiedTurnsOnlyOnceBeforeTheWorkspaceCloses() throws {
        let app = studio()
        app.activeCommand = "task"
        let next = Snapshot(tasks: [try task(.waitingForUser, ready: true)])
        app.preferences.speakResponses = false
        XCTAssertNil(app.speechSummary(in: next))
        app.preferences.speakResponses = true
        XCTAssertNil(app.speechSummary(in: Snapshot(tasks: [try task(.waitingForUser)])))
        XCTAssertEqual(app.speechSummary(in: next), "Result")
        app.apply(next)
        XCTAssertNil(app.speechSummary(in: next))
        let later = Snapshot(tasks: [try task(.waitingForUser, ready: true, updated: 125)])
        XCTAssertEqual(app.speechSummary(in: later), "Result")
        app.apply(later)
        XCTAssertNil(app.speechSummary(in: Snapshot(tasks: [try task(.completed, updated: 250)])))
    }

    func testLockSilencesDelayedResultsEvenAfterASelectionOrFailedLaunch() throws {
        let app = studio()
        app.preferences.speakResponses = true
        app.activeCommand = "task"
        let planning = try task(.planning)
        app.apply(Snapshot(tasks: [planning]))
        let ready = Snapshot(tasks: [try task(.waitingForUser, ready: true, updated: 125)])
        let done = Snapshot(tasks: [try task(.completed, updated: 126)])
        XCTAssertEqual(app.speechSummary(in: ready), "Result")
        XCTAssertEqual(app.speechSummary(in: done), "Result")
        app.lockCredentials()
        XCTAssertTrue(app.preferences.speakResponses)
        XCTAssertNil(app.speechSummary(in: ready))
        XCTAssertNil(app.speechSummary(in: done))
        app.launching = true
        app.launching = false
        app.activeCommand = nil
        app.activeCommand = planning.id
        XCTAssertNil(app.speechSummary(in: done))
        app.apply(ready)
        app.beginFollowup(try XCTUnwrap(app.commandAgent))
        let later = Snapshot(tasks: [try task(.waitingForUser, ready: true, updated: 130)])
        XCTAssertNil(app.speechSummary(in: later))
        // A newly submitted follow-up can reuse the same task identifier.
        app.launching = true
        app.activeCommand = planning.id
        app.launching = false
        XCTAssertEqual(app.speechSummary(in: later), "Result")
        app.apply(later)
        XCTAssertNil(app.speechSummary(in: later))
    }

    func testLockDuringLaunchSuppressesLateRegistrationButAllowsFreshCommands() throws {
        let app = studio()
        app.preferences.speakResponses = true
        app.launching = true
        app.lockCredentials()
        app.activeCommand = "late"
        app.launching = false
        let late = Snapshot(tasks: [try task(.completed, id: "late")])
        XCTAssertNil(app.speechSummary(in: late))
        app.launching = true
        app.activeCommand = "fresh"
        app.launching = false
        let fresh = Snapshot(tasks: [try task(.completed, id: "fresh")])
        XCTAssertEqual(app.speechSummary(in: fresh), "Result")
        app.activeCommand = "late"
        XCTAssertNil(app.speechSummary(in: late))
        app.lockCredentials()
        app.activeCommand = "fresh"
        XCTAssertNil(app.speechSummary(in: fresh))
    }

    func testDoNotSpeakUnselectedSourcesOrIntermediateSteps() throws {
        let app = studio()
        app.preferences.speakResponses = true
        app.activeCommand = "task"
        let pair = try OrderedCommand(destinations: [
            .application(name: "Field Atlas", instruction: "Read the title"),
            .application(name: "Lantern", instruction: "Read the date"),
        ])
        let run = DestinationRun(pair, studio: app)
        app.destinations = run
        run.entries[0].taskID = "task"
        let ordinary = Snapshot(tasks: [try task(.completed)])
        XCTAssertNil(app.speechSummary(in: ordinary))
        run.entries[0].taskID = "earlier"
        run.entries[1].taskID = "task"
        XCTAssertEqual(app.speechSummary(in: ordinary), "Result")
        for pending in [DestinationRun.ReviewStatus.sources, .draft, .folder, .cleared] {
            run.reviewStatus = pending
            XCTAssertNil(app.speechSummary(in: ordinary))
        }
        app.destinations = nil
        let values: [String: Any] = [
            "id": "task", "target": "web", "mode": "guide", "goal": "Read the visible text",
            "provider": "mock", "state": "COMPLETED", "summary": "Unselected page contents",
            "created_at": 100, "updated_at": 125, "priority": 5, "history": [],
            "metrics": ["local_text_reads": 1],
        ]
        let excerpt = try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: values))
        XCTAssertTrue(excerpt.isLocalExcerpt)
        XCTAssertNil(app.speechSummary(in: Snapshot(tasks: [excerpt])))
    }

    func testOptInIsRequiredAndStopWorksDuringTheGap() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.preferences.continuousVoice = false
        app.listening.start(app, using: input) { false }
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertTrue(input.callbacks.isEmpty)
        app.preferences.continuousVoice = true
        app.listening.start(app, using: input) { false }
        XCTAssertTrue(app.microphoneActive)
        input.emit(.final("", confident: false, latencyMs: 0))
        XCTAssertTrue(app.listeningContinuously)
        XCTAssertFalse(app.microphoneActive)
        XCTAssertFalse(app.launching)
        app.talk()
        XCTAssertFalse(app.listeningContinuously)
        input.emit(.final("Emergency stop", confident: true, latencyMs: 1))
        try await Task.sleep(for: .milliseconds(410))
        XCTAssertEqual(input.callbacks.count, 1)
        XCTAssertFalse(app.emergency)
    }

    func testAddressedStopWinsEvenWhenSpeechIsUncertain() {
        for end in ["Hey Orbit, stop listening.", "Orbit, emergency stop!"] {
            let app = studio()
            let input = SyntheticRecognizer()
            app.listening.start(app, using: input) { false }
            input.emit(.final(end, confident: false, latencyMs: 2))
            XCTAssertFalse(app.listeningContinuously)
            XCTAssertEqual(app.emergency, end.contains("emergency"))
            XCTAssertTrue(app.draft.isEmpty)
        }
    }

    func testLaunchReviewCompletionAndSpeechResumeWithoutAnotherClick() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        let output = SyntheticPlayback()
        app.listening.start(app, using: input) { output.active }
        defer { app.cancelVoice() }
        input.emit(.partial("Search for"))
        XCTAssertEqual(app.voiceTranscript, "Search for")
        XCTAssertTrue(app.draft.isEmpty)
        app.launching = true
        try await waitFor { !app.microphoneActive }
        XCTAssertTrue(app.listeningContinuously)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        app.apply(Snapshot(tasks: [try task(.waitingForUser)]))
        app.launching = false
        try await waitFor { app.voicePhase == "Review the action" }
        XCTAssertNotNil(app.review)
        // An approval window can stay open far beyond the old 750 ms retry.
        try await Task.sleep(for: .milliseconds(820))
        input.emit(.final("Allow once", confident: true, latencyMs: 1))
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertNotNil(app.review)
        app.dismissReview()
        XCTAssertNil(app.review)
        try await Task.sleep(for: .milliseconds(410))
        XCTAssertEqual(input.callbacks.count, 1)
        output.active = true
        app.apply(Snapshot(tasks: [try task(.completed)]))
        try await waitFor { app.voicePhase == "Speaking" }
        XCTAssertFalse(app.microphoneActive)
        output.active = false
        try await waitFor { input.callbacks.count == 2 }
        XCTAssertTrue(app.microphoneActive)
        input.callbacks.first?(.final("Emergency stop", confident: true, latencyMs: 0))
        XCTAssertFalse(app.emergency)
        input.emit(.final("Stop listening.", confident: true, latencyMs: 3))
        XCTAssertFalse(app.listeningContinuously)
    }

    func testEveryRemotePhraseNeedsConsentAndClearingADraftRearms() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        for count in 1...2 {
            try await waitFor { input.callbacks.count == count }
            input.emit(.final("Read the synthetic page", confident: true, latencyMs: 3))
            XCTAssertTrue(app.confirmRemote)
            XCTAssertFalse(app.microphoneActive)
            XCTAssertTrue(app.listeningContinuously)
            XCTAssertFalse(app.launching)
            input.emit(.final("Approve", confident: true, latencyMs: 4))
            XCTAssertTrue(app.confirmRemote)
            XCTAssertEqual(app.draft, "Read the synthetic page")
            app.pendingRemote = nil
            app.confirmRemote = false
            try await waitFor { app.voicePhase == "Send or clear the draft" }
            app.draft = ""
        }
        try await waitFor { input.callbacks.count == 3 }
        XCTAssertFalse(app.launching)
    }

    func testAddressedQuestionGoesOnlyToReadyOrExplicitFollowupAndStillNeedsConsent() async throws {
        for ready in [true, false] {
            let app = studio()
            app.target = "automatic"
            app.mode = .background
            app.preferences.localOnly = false
            app.preferences.provider = .openai
            app.environment.foreground = {
                XCTFail("A voice follow-up must not inspect the front application.")
                throw UserIssue("No front application")
            }
            let site = "https://fixture.invalid"
            let held = try task(
                ready ? .waitingForUser : .planning, ready: ready, target: "web", privateOrigin: site)
            app.apply(Snapshot(tasks: [held]))
            app.activeCommand = held.id
            app.activeScopes[held.id] = site
            if !ready { app.beginFollowup(held) }
            app.automaticTasks[held.id] = ContinuationAuthority(CommandScope(app))
            app.remoteEndpoints[held.id] = ["https://model.invalid"]
            let input = SyntheticRecognizer()
            app.listening.start(app, using: input) { false }
            defer { app.cancelVoice() }
            input.emit(.final("When does it open?", confident: true, latencyMs: 10))
            XCTAssertTrue(app.draft.isEmpty)
            XCTAssertFalse(app.confirmRemote)
            try await waitFor { input.callbacks.count == 2 }
            let question = ready ? "Hey Orbit, when does it open?" : "Orbit, what's their address?"
            input.emit(.final(question, confident: true, latencyMs: 10))
            XCTAssertTrue(app.confirmRemote)
            XCTAssertEqual(app.draft, question)
            XCTAssertEqual(app.pendingRemote?.followup, held.id)
            XCTAssertEqual(app.remoteRecipients, ["https://model.invalid"])
            XCTAssertFalse(app.microphoneActive)
            XCTAssertFalse(app.launching)
            XCTAssertEqual(app.snapshot.tasks.count, 1)
        }
    }

    func testAddressedQuestionWithoutALiveRecipientCannotFallThroughToTheFrontApp() async throws {
        let app = studio()
        app.target = "automatic"
        app.environment.foreground = {
            XCTFail("The spoken question did not identify a window.")
            throw UserIssue("No front application")
        }
        let input = SyntheticRecognizer()
        let held = try task(.waitingForUser, ready: true, target: "web")
        app.apply(Snapshot(tasks: [held]))
        app.activeCommand = held.id
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        app.apply(Snapshot(tasks: [try task(.completed)]))
        input.emit(.final("Hey Orbit, when does it open?", confident: true, latencyMs: 0))
        try await waitFor { input.callbacks.count == 2 }
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertNil(app.problem)
        XCTAssertFalse(app.launching)
        XCTAssertFalse(app.confirmRemote)
    }

    func testOpeningLocalReviewSuspendsCaptureAndRejectsLateCancel() async throws {
        let app = studio()
        app.target = "automatic"
        let input = SyntheticRecognizer()
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        input.emit(.partial("Cancel"))
        let review = try XCTUnwrap(app.startInquiry("Find a local file"))
        input.emit(.final("Cancel", confident: true, latencyMs: 1))
        XCTAssertTrue(app.inquiry === review)
        XCTAssertFalse(app.microphoneActive)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        XCTAssertEqual(app.voicePhase, "Review the request")
        app.closeInquiry()
        try await waitFor { input.callbacks.count == 2 }
        XCTAssertTrue(app.microphoneActive)
    }

    func testChangingActiveAgentInTheSameWorkspaceDiscardsAnUnfinishedPhrase() async throws {
        let app = studio()
        let first = try task(.planning, id: "first")
        let second = try task(.planning, id: "second")
        app.apply(Snapshot(tasks: [first, second]))
        app.activeCommand = first.id
        let input = SyntheticRecognizer()
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        input.emit(.partial("Pause"))
        app.activeCommand = second.id
        input.emit(.final("Pause", confident: true, latencyMs: 1))
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertEqual(input.cancellations, 1)
        try await waitFor { input.callbacks.count == 2 }
        XCTAssertNil(app.problem)
        XCTAssertTrue(app.microphoneActive)
    }

    func testCloudDictationCannotStartAContinuousSessionAndLockClearsNetworkConsent() {
        let app = studio()
        let input = SyntheticRecognizer()
        app.preferences.localOnly = false
        app.cloudVoice.enable(app, model: "test-transcription")
        XCTAssertTrue(app.cloudVoice.enabled)
        app.listening.start(app, using: input) { false }
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertTrue(input.callbacks.isEmpty)
        app.lockCredentials()
        XCTAssertFalse(app.cloudVoice.enabled)
        app.appleSpeechNetwork = true
        app.lockCredentials()
        XCTAssertFalse(app.appleSpeechNetwork)
        XCTAssertFalse(app.speechConfiguration.appleNetwork)
    }

    func testAutomaticSelectionResumesButManualTargetChangesCancel() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.target = "automatic"
        app.listening.start(app, using: input) { false }
        input.emit(.final("", confident: false, latencyMs: 0))
        app.launching = true
        try await waitFor { app.voicePhase == "Starting task" }
        app.launching = false
        try await waitFor { input.callbacks.count == 2 }
        input.emit(.partial("Read"))
        app.target = "demo"
        input.emit(.final("Emergency stop", confident: true, latencyMs: 1))
        XCTAssertFalse(app.emergency)
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        XCTAssertFalse(app.listeningContinuously)

        app.target = "automatic"
        app.launching = true
        app.listening.start(app, using: input) { false }
        XCTAssertTrue(app.listeningContinuously)
        app.target = "web"
        app.launching = false
        try await waitFor { !app.listeningContinuously }
        XCTAssertEqual(input.callbacks.count, 2)
    }

    func testAmbiguousLowConfidenceAndTypedInputRequireReview() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        for phrase in ["Go ahead.", "Yes, please!", "Allow it."] {
            input.emit(.final(phrase, confident: true, latencyMs: 2))
            XCTAssertEqual(app.draft, phrase)
            XCTAssertFalse(app.launching)
            app.draft = ""
            try await waitFor { app.microphoneActive }
        }
        input.emit(.final("Click search", confident: false, latencyMs: 2))
        XCTAssertEqual(app.draft, "Click search")
        XCTAssertFalse(app.launching)
        app.draft = ""
        try await waitFor { app.microphoneActive }
        app.draft = "My text"
        input.emit(.final("Click search", confident: true, latencyMs: 3))
        XCTAssertEqual(app.draft, "My text")
        XCTAssertFalse(app.launching)
        XCTAssertFalse(app.microphoneActive)
    }

    func testAutomaticAndExplicitTargetsDiscardAmbientSpeechAndRearm() async throws {
        for target in ["automatic", "demo"] {
            let app = studio()
            let input = SyntheticRecognizer()
            app.target = target
            app.listening.start(app, using: input) { false }
            defer { app.cancelVoice() }
            input.emit(.partial("The kettle"))
            input.emit(.final("The kettle is boiling.", confident: true, latencyMs: 2))
            XCTAssertTrue(app.draft.isEmpty)
            XCTAssertTrue(app.voiceTranscript.isEmpty)
            XCTAssertFalse(app.launching)
            XCTAssertNil(app.problem)
            try await waitFor { input.callbacks.count == 2 }
            input.emit(.final("Read this page", confident: false, latencyMs: 2))
            XCTAssertEqual(app.draft, "Read this page")
            XCTAssertFalse(app.launching)
        }
    }

    func testUnscoredWebsiteNamesStayEditableWithoutRouting() {
        // Apple can report all-zero confidence. Whisper only reports VAD.
        for (target, whisper, confident, phrase) in [
            ("automatic", false, false, "Open fixture.invalid"),
            ("automatic", true, true, "Open fixture.invalid"),
            ("automatic", true, true, "fixture.invalid"),
            ("demo", true, true, "Open fixture.invalid"),
        ] {
            let app = studio()
            let input = SyntheticRecognizer()
            app.target = target
            app.preferences.useWhisper = whisper
            app.listening.start(app, using: input) { false }
            defer { app.cancelVoice() }
            input.emit(.final(phrase, confident: confident, latencyMs: 2))
            XCTAssertEqual(app.draft, phrase)
            XCTAssertNil(app.routePreview)
            XCTAssertFalse(app.confirmRemote)
            XCTAssertFalse(app.launching)
            XCTAssertFalse(app.microphoneActive)
            XCTAssertTrue(app.listeningContinuously)
        }
    }

    func testOnePhraseDictationDoesNotNeedContinuousConsent() {
        let app = studio()
        app.preferences.continuousVoice = false
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.testTranscript("Read the synthetic page", final: true)
        XCTAssertTrue(app.confirmRemote)
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertFalse(app.launching)
    }

    func testAutomaticForegroundSwitchDropsTheCurrentPhrase() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.target = "automatic"
        app.listening.start(app, using: input) { false }
        input.emit(.partial("Read this"))
        app.foregroundChanged()
        input.emit(.final("Read this window", confident: true, latencyMs: 0))
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        XCTAssertFalse(app.launching)
        try await waitFor { input.callbacks.count == 2 }
        XCTAssertTrue(app.microphoneActive)
        app.foregroundChanged()
        try await waitFor { !app.microphoneActive }
        app.endCommandEntry()
        XCTAssertFalse(app.listeningContinuously)
    }

    func testNamedPrivateWindowKeepsTheSamePhraseWhenOtherAppsBecomeActive() {
        let app = studio()
        let input = SyntheticRecognizer()
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.target = "web"
        app.mode = .autonomous
        app.address = "https://fixture.invalid"
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        input.emit(.partial("Read the"))
        app.foregroundChanged()
        input.emit(.final("Read the page", confident: true, latencyMs: 0))
        XCTAssertTrue(app.confirmRemote)
        XCTAssertEqual(app.pendingRemote?.target, "web")
        XCTAssertEqual(app.pendingRemote?.address, "https://fixture.invalid")
        XCTAssertEqual(app.pendingRemote?.draft, "Read the page")
        XCTAssertEqual(input.cancellations, 0)
        XCTAssertFalse(app.launching)
    }

    func testWithdrawalLockStopAndSettingsCancelCapture() async throws {
        let cancellations: [(Studio) -> Void] = [
            { $0.preferences.continuousVoice = false },
            { $0.lockCredentials() },
            { $0.credentials.forget() },
            { $0.preferences.speechLocale = "fr-FR" },
            { $0.appleSpeechNetwork = true },
            { $0.cancelVoice() },
            { $0.connection = .offline },
            { $0.apply(Snapshot(stopped: true)) },
        ]
        for cancel in cancellations {
            let app = studio()
            let input = SyntheticRecognizer()
            app.listening.start(app, using: input) { false }
            input.emit(.partial("Click"))
            cancel(app)
            try await waitFor { !app.listeningContinuously }
            XCTAssertFalse(app.microphoneActive)
            XCTAssertTrue(app.voiceTranscript.isEmpty)
            XCTAssertEqual(input.cancellations, 1)
            input.emit(.final("Click search", confident: true, latencyMs: 4))
            XCTAssertTrue(app.draft.isEmpty)
            XCTAssertFalse(app.launching)
        }
    }

    func testEditingVerificationTextDiscardsAnUnfinishedTurn() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.listening.start(app, using: input) { false }
        defer { app.cancelVoice() }
        input.emit(.partial("Emergency"))
        app.verifyText = "New verification requirement"
        try await waitFor { !app.microphoneActive }
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        try await waitFor { input.callbacks.count == 2 }
        input.callbacks.first?(.final("Emergency stop", confident: true, latencyMs: 0))
        XCTAssertFalse(app.emergency)
        XCTAssertTrue(app.microphoneActive)
    }

    func testRecognitionFailureEndsSessionWithoutAutomatedRetry() async throws {
        let app = studio()
        let input = SyntheticRecognizer()
        app.listening.start(app, using: input) { false }
        input.emit(.partial("Read"))
        input.emit(.failed("Synthetic microphone failure"))
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertEqual(app.draft, "Read")
        XCTAssertEqual(app.problem, "Synthetic microphone failure")
        XCTAssertFalse(app.launching)
    }
}

#if ORBIT_ENGINE_TEST
    /// Synthetic audio callbacks, real command-bar submission, and a fresh
    /// engine running only the local, intercepted Playwright demonstration.
    @MainActor final class ContinuousVoiceEngineIntegrationTests: XCTestCase {
        #if ORBIT_APPLE_MODEL_TEST
            func testAddressedQuestionAcrossSwitchUsesSamePrivatePageAndLocalModel() async throws {
                try await AutomaticAppleFixture.practice.run { app, url, origin, root in
                    app.preferences.continuousVoice = true
                    app.preferences.sendDictation = true
                    app.newAgent()
                    let input = SyntheticRecognizer()
                    app.listening.start(app, using: input) { false }
                    defer { app.cancelVoice() }
                    input.emit(.final("Open \(url)", confident: true, latencyMs: 1))
                    try await self.waitUntil {
                        app.pinnedAutomaticWebsite != nil && app.microphoneActive
                    }
                    let held = try XCTUnwrap(app.pinnedAutomaticWebsite)
                    let count = input.callbacks.count
                    input.emit(.partial("Orbit, what is"))
                    app.foregroundChanged()
                    try await Task.sleep(for: .milliseconds(60))
                    XCTAssertEqual(input.callbacks.count, count)
                    XCTAssertTrue(app.microphoneActive)
                    input.emit(.final("Orbit, what is its status?", confident: true, latencyMs: 1))
                    try await self.waitUntil {
                        app.problem != nil || app.review != nil || app.confirmRemote
                            || (app.pinnedAutomaticWebsite?.updatedAt != held.updatedAt
                                && app.pinnedAutomaticWebsite != nil && app.microphoneActive)
                    }
                    XCTAssertNil(app.problem)
                    XCTAssertTrue(try Data(contentsOf: root.appending(path: "events")).isEmpty)
                    guard app.review == nil else {
                        throw UserIssue("The answer requested an unexpected action. Approval withheld.")
                    }
                    XCTAssertFalse(app.confirmRemote)
                    let answer = try XCTUnwrap(app.pinnedAutomaticWebsite)
                    XCTAssertEqual(answer.id, held.id)
                    XCTAssertEqual(answer.preview?["origin"]?.string, origin)
                    XCTAssertEqual(answer.provider, "apple")
                    XCTAssertEqual(app.snapshot.tasks.count, 1)
                    XCTAssertGreaterThan(answer.metrics["llm_calls"]?.double ?? 0, 0)
                    XCTAssertTrue(answer.history.contains { $0.hasPrefix("read · VERIFIED") })
                    XCTAssertTrue(
                        answer.summary.localizedCaseInsensitiveContains("not started"), answer.summary)
                    XCTAssertTrue(app.microphoneActive)
                }
            }
        #endif

        func testTwoPhrasesAndAnInterveningTypedCommandInOneSession() async throws {
            try await runSession(automatic: false)
        }

        func testAutomaticRoutesEachNewPhraseOrTypedCommandAfterCompletion() async throws {
            try await runSession(automatic: true)
        }

        func testOfflineDemoIgnoresSelectedCloudProfileForVoiceAndTyping() async throws {
            try await runSession(automatic: true, cloudProfile: true)
        }

        func testContinuousFollowupsStayOnThePrivatePageAcrossForegroundChanges() async throws {
            let files = FileManager.default
            let root = URL(fileURLWithPath: "/private/tmp/orbit-practice-\(UUID().uuidString)")
            try files.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let app = Studio(testDirectory: root)
            let input = SyntheticRecognizer()
            let site = Process()
            func close() async {
                app.cancelVoice()
                if site.isRunning { site.terminate() }
                await app.shutdown()
                for _ in 0..<100 where site.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                XCTAssertFalse(site.isRunning)
                if !site.isRunning { try? files.removeItem(at: root) }
            }
            do {
                let helper = app.config.projectRoot.appending(path: "engine/tests/desktop_practice.py")
                site.executableURL = app.config.python
                site.arguments = ["-I", "-B", helper.path, root.path]
                try site.run()
                let ready = root.appending(path: "ready")
                try await waitUntil { !site.isRunning || files.fileExists(atPath: ready.path) }
                let url = try String(contentsOf: ready, encoding: .ascii)
                guard site.isRunning, let origin = Studio.webOrigin(url),
                    origin.hasPrefix("http://127.0.0.1:"), url.hasPrefix(origin + "/")
                else { throw UserIssue("Expected a temporary loopback fixture.") }
                func events() throws -> String {
                    try String(contentsOf: root.appending(path: "events"), encoding: .ascii)
                }
                app.preferences.continuousVoice = true
                app.preferences.sendDictation = true
                app.preferences.provider = .mock
                app.preferences.localOnly = true
                app.preferences.headless = true
                app.preferences.openSitesInChrome = false
                app.preferences.sites = [origin]
                app.target = "automatic"
                app.mode = .background
                app.environment.foreground = {
                    XCTFail("A Ready site must not inspect another window for voice follow-ups.")
                    throw UserIssue("No front application")
                }
                await app.connect()
                guard app.connection == .online else { throw UserIssue("Engine unavailable.") }
                app.listening.start(app, using: input) { false }
                input.emit(.final("Open \(url)", confident: true, latencyMs: 1))
                try await waitUntil {
                    app.commandAgent?.awaitingInstruction == true && app.microphoneActive
                }
                let held = try XCTUnwrap(app.commandAgent)
                XCTAssertEqual(held.target, "web")
                XCTAssertEqual(held.mode, .autonomous)
                XCTAssertEqual(held.provider, "mock")
                for (button, before, after) in [
                    ("Start practice", "", "start\n"),
                    ("Play round", "start\n", "start\nplay\n"),
                ] {
                    let previous = input.callbacks.count
                    input.emit(.partial("Click"))
                    app.foregroundChanged()
                    input.emit(.final("Click an unrelated control", confident: true, latencyMs: 1))
                    try await waitUntil { app.microphoneActive && input.callbacks.count > previous }
                    XCTAssertNil(app.review)
                    XCTAssertTrue(app.draft.isEmpty)
                    input.emit(.final("Click \(button)", confident: true, latencyMs: 1))
                    try await waitUntil { app.review != nil && !app.microphoneActive }
                    let task = try XCTUnwrap(app.review)
                    XCTAssertEqual(task.id, held.id)
                    XCTAssertTrue(task.confirmation?.description.contains(button) == true)
                    input.emit(.final("Approve", confident: true, latencyMs: 1))
                    XCTAssertEqual(app.review?.id, held.id)
                    XCTAssertEqual(try events(), before)
                    app.decide(task, allow: true)
                    try await waitUntil {
                        app.commandAgent?.awaitingInstruction == true && app.microphoneActive
                    }
                    XCTAssertEqual(try events(), after)
                    XCTAssertEqual(app.commandAgent?.id, held.id)
                    XCTAssertEqual(app.snapshot.tasks.count, 1)
                    XCTAssertEqual(app.commandAgent?.history.last, "click · VERIFIED")
                }
                input.emit(.final("Finish workspace", confident: true, latencyMs: 1))
                try await waitUntil {
                    app.commandAgent?.state == .completed && app.readyWorkspace == nil
                }
                app.talk()
                XCTAssertFalse(app.listeningContinuously)
                XCTAssertFalse(app.microphoneActive)
            } catch {
                await close()
                throw error
            }
            await close()
        }

        private func runSession(automatic: Bool, cloudProfile: Bool = false) async throws {
            let scratch = URL(fileURLWithPath: "/private/tmp/orbit-voice-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: scratch) }
            let app = Studio(testDirectory: scratch)
            let input = SyntheticRecognizer()
            app.preferences.continuousVoice = true
            app.preferences.sendDictation = true
            app.preferences.provider = cloudProfile ? .openai : .mock
            app.preferences.localOnly = true
            app.preferences.headless = true
            app.target = automatic ? "automatic" : "demo"
            app.mode = automatic ? .background : .autonomous
            await app.connect()
            do {
                guard app.connection == .online else { throw UserIssue("Engine unavailable.") }
                app.listening.start(app, using: input) { false }
                let terms = automatic ? ["Orbit", "Orbit", "Orbit"] : ["Cedar", "Maple", "Pine"]
                for (index, term) in terms.enumerated() {
                    XCTAssertTrue(app.microphoneActive)
                    XCTAssertTrue(app.listeningContinuously)
                    let previous = app.commandAgent?.id
                    let goal = "Search for " + term
                    let instruction = automatic ? "Start the offline demo" : goal
                    if index == 1 {
                        input.emit(.partial("Unfinished speech"))
                        app.draft = instruction
                        try await waitUntil { !app.microphoneActive }
                        input.emit(.final("Search for stale speech", confident: true, latencyMs: 1))
                        XCTAssertTrue(app.voiceTranscript.isEmpty)
                        XCTAssertEqual(app.draft, instruction)
                        XCTAssertEqual(app.snapshot.tasks.count, index)
                        XCTAssertFalse(app.launching)
                        app.submit()  // Return in the bar
                    } else {
                        input.emit(.partial(automatic ? "Start the" : "Search for"))
                        XCTAssertTrue(app.draft.isEmpty)
                        XCTAssertFalse(app.launching)
                        input.emit(.final(instruction, confident: true, latencyMs: 1))
                    }
                    try await waitUntil {
                        app.problem != nil || app.confirmRemote
                            || (app.snapshot.tasks.count == index + 1
                                && app.commandAgent?.id != previous
                                && app.commandAgent?.goal == goal
                                && app.commandAgent?.state.isTerminal == true && app.microphoneActive)
                    }
                    XCTAssertNil(app.problem)
                    XCTAssertFalse(app.confirmRemote)
                    let task = try XCTUnwrap(app.commandAgent)
                    XCTAssertEqual(task.state, .completed)
                    XCTAssertEqual(task.provider, "mock")
                    XCTAssertEqual(app.preferences.provider, cloudProfile ? .openai : .mock)
                    XCTAssertEqual(task.summary, "Results for " + term)
                    XCTAssertEqual(app.target, automatic ? "automatic" : "demo")
                    XCTAssertEqual(task.target, "demo")
                    XCTAssertTrue(app.draft.isEmpty)
                }
                XCTAssertEqual(input.callbacks.count, 4)
                XCTAssertEqual(Set(app.snapshot.tasks.map(\.id)).count, 3)
                app.talk()
                XCTAssertFalse(app.listeningContinuously)
            } catch {
                await app.shutdown()
                throw error
            }
            await app.shutdown()
        }

        private func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    throw UserIssue("The offline voice demo did not settle.")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }
#endif
