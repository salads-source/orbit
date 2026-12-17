import Foundation
import OrbitAudio
import OrbitCore
import OrbitKeychain
import SwiftUI
import XCTest

@testable import OrbitUI

private actor VoiceKeys: CredentialStore {
    private(set) var accesses = [String]()
    private var waiting: CheckedContinuation<Void, Never>?
    private let hold: Bool
    private let present: Bool

    init(hold: Bool = false, present: Bool = true) { self.hold = hold; self.present = present }

    func get(_ account: String) async throws -> String? {
        accesses.append(account)
        if hold { await withCheckedContinuation { waiting = $0 } }
        return present ? "synthetic-voice" : nil
    }
    func save(_ key: String, account: String) { XCTFail("Unexpected key change") }
    func remove(account: String?) { XCTFail("Unexpected key removal") }
    func resume() { waiting?.resume(); waiting = nil }
}

private actor SpeechEndpoint {
    private(set) var calls = 0
    private let response: String
    private let hold: Bool
    private var pending: CheckedContinuation<Void, Never>?

    init(_ response: String, hold: Bool = false) { self.response = response; self.hold = hold }

    func request(_ samples: [Int16], model: String, key: String) async throws -> String {
        calls += 1
        XCTAssertEqual(samples.count, 4_000)
        XCTAssertEqual(model, "test-speech")
        XCTAssertEqual(key, "synthetic-voice")
        if hold { await withCheckedContinuation { pending = $0 } }
        return response
    }

    func resume() { pending?.resume(); pending = nil }
}

@MainActor final class CloudVoiceTests: XCTestCase {
    private let clip = [Int16](repeating: 1250, count: 4_000)

    private func studio(_ keys: VoiceKeys = VoiceKeys()) -> Studio {
        let app = Studio(
            testDirectory: FileManager.default.temporaryDirectory,
            credentials: CredentialSession(store: keys))
        app.connection = .online
        app.target = "demo"
        app.preferences.sendDictation = true
        app.preferences.continuousVoice = true
        app.preferences.provider = .mock
        return app
    }

    private func optIn(_ app: Studio) {
        app.preferences.localOnly = false
        app.credentials.reuseEnabled = true
        app.cloudVoice.enable(app, model: "test-speech")
        XCTAssertTrue(app.cloudVoice.enabled)
    }

    private func record(_ app: Studio, mode: VoiceMode = .phrase) throws -> UUID {
        let id = try XCTUnwrap(app.cloudVoice.begin(app, mode: mode))
        app.cloudVoice.receive(.success(clip), studio: app, id: id)
        XCTAssertTrue(app.microphoneActive)
        XCTAssertEqual(app.cloudVoice.phase, .review)
        XCTAssertEqual(app.cloudVoice.seconds, 0.25)
        return id
    }

    private func waitFor(_ operation: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await operation() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("A synthetic dictation did not settle")
    }

    func testSeparateConsentNoContinuousCaptureAndNoCredentialBeforeSend() async throws {
        let keys = VoiceKeys()
        let app = studio(keys)
        app.cloudVoice.enable(app, model: "test-speech")
        XCTAssertFalse(app.cloudVoice.enabled)
        XCTAssertNil(app.preferences.transcriptionModel)
        app.preferences.localOnly = false
        XCTAssertNil(app.cloudVoice.begin(app, mode: .press))
        app.appleSpeechNetwork = true
        optIn(app)
        XCTAssertFalse(app.appleSpeechNetwork)
        XCTAssertNil(app.cloudVoice.begin(app, mode: .continuous))
        app.toggleVoiceSession()
        XCTAssertFalse(app.listeningContinuously)
        XCTAssertFalse(app.listeningReview)
        let stale = try record(app)
        app.holdToTalk(true)
        app.holdToTalk(false)
        XCTAssertEqual(app.cloudVoice.phase, .review)
        app.talk()
        XCTAssertFalse(app.microphoneActive)
        let valid = try record(app, mode: .press)
        XCTAssertNotEqual(stale, valid)
        app.cloudVoice.send(
            app, id: stale,
            testing: { _, _, _ in
                XCTFail("Stale clip sent"); return ""
            })
        let reads = await keys.accesses
        XCTAssertTrue(reads.isEmpty)
        XCTAssertEqual(app.cloudVoice.phase, .review)
        app.endCommandEntry()
        XCTAssertFalse(app.microphoneActive)
        let restored = try PreferencesArchive.decode(PreferencesArchive.encode(app.preferences))
        XCTAssertEqual(restored.transcriptionModel, "test-speech")
        let next = studio()
        next.preferences = restored
        XCTAssertFalse(next.cloudVoice.enabled)
    }

    func testEachClipSendsOnceAndEveryFinalTranscriptOnlyEditsTheDraft() async throws {
        let keys = VoiceKeys()
        let app = studio(keys)
        optIn(app)
        for phrase in ["Emergency stop", "Allow once", "Open the calculator", "Scroll down"] {
            app.draft = ""
            let endpoint = SpeechEndpoint(phrase)
            let id = try record(app)
            for _ in 0..<2 {
                app.cloudVoice.send(app, id: id, testing: endpoint.request)
            }
            try await waitFor { !app.cloudVoice.active }
            let calls = await endpoint.calls
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(app.draft, phrase)
            XCTAssertFalse(app.emergency)
            XCTAssertFalse(app.launching)
            XCTAssertNil(app.pendingRemote)
            XCTAssertTrue(app.snapshot.tasks.isEmpty)
        }
        let accounts = await keys.accesses
        XCTAssertEqual(accounts, Array(repeating: CloudVoiceSession.account, count: 4))
        XCTAssertNotEqual(CloudVoiceSession.account, Profile().account(.openai))
        XCTAssertEqual(app.credentials.retainedCount, 0)
        let stored = try PreferencesArchive.encode(app.preferences)
        XCTAssertNil(stored.range(of: Data("synthetic-voice".utf8)))
        XCTAssertNil(stored.range(of: Data("Scroll down".utf8)))
        XCTAssertTrue(app.preferences.sendDictation)
        XCTAssertTrue(app.preferences.continuousVoice)
        XCTAssertEqual(app.preferences.provider, .mock)
    }

    func testLateKeychainAnswerAfterLockCannotStartTransfer() async throws {
        let keys = VoiceKeys(hold: true)
        let app = studio(keys)
        optIn(app)
        let id = try record(app)
        let endpoint = SpeechEndpoint("Late")
        app.cloudVoice.send(app, id: id, testing: endpoint.request)
        try await waitFor { await keys.accesses.count == 1 }
        app.lockCredentials()
        await keys.resume()
        try await Task.sleep(for: .milliseconds(35))
        let count = await endpoint.calls
        XCTAssertEqual(count, 0)
        XCTAssertFalse(app.cloudVoice.enabled)
        XCTAssertFalse(app.microphoneActive)
        XCTAssertTrue(app.draft.isEmpty)
    }

    func testMissingVoiceKeyNeverUsesPlannerKeyOrOtherRecognizer() async throws {
        let keys = VoiceKeys(present: false)
        let app = studio(keys)
        app.preferences.provider = .openai
        app.preferences.useWhisper = true
        optIn(app)
        let id = try record(app)
        let endpoint = SpeechEndpoint("Not expected")
        app.cloudVoice.send(app, id: id, testing: endpoint.request)
        try await waitFor { !app.cloudVoice.active }
        let accounts = await keys.accesses
        let calls = await endpoint.calls
        XCTAssertEqual(accounts, [CloudVoiceSession.account])
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(app.voice.active)
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertTrue(app.problem?.contains("voice key") == true)
    }

    func testLateResponsesAreDiscardedOnAnyWithdrawal() async throws {
        let withdrawals: [(Studio) -> Void] = [
            { $0.preferences.localOnly = true }, { $0.lockCredentials() }, { $0.cancelVoice() },
            { $0.emergencyStop() }, { $0.preferences.transcriptionModel = "changed" },
            { $0.endCommandEntry() }, { $0.credentials.forget() }, { $0.draft = "typed" },
            { $0.target = "web" }, { $0.connection = .offline }, { $0.pickingDisplays = true },
        ]
        for withdraw in withdrawals {
            let app = studio()
            optIn(app)
            let id = try record(app)
            let endpoint = SpeechEndpoint("Unwanted transcript", hold: true)
            app.cloudVoice.send(app, id: id, testing: endpoint.request)
            try await waitFor { await endpoint.calls == 1 }
            withdraw(app)
            try await waitFor { !app.microphoneActive }
            await endpoint.resume()
            try await Task.sleep(for: .milliseconds(10))
            XCTAssertFalse(app.draft.contains("Unwanted"))
            XCTAssertFalse(app.launching)
        }
    }

    func testTranscriptionCannotOverflowAnExistingDraftWithMultiScalarCharacters() async throws {
        let app = studio()
        optIn(app)
        let original = String(repeating: "e\u{301}", count: 2_040)
        app.draft = original
        let endpoint = SpeechEndpoint("The remainder is too long.")
        let id = try record(app)
        app.cloudVoice.send(app, id: id, testing: endpoint.request)
        try await waitFor { !app.microphoneActive }
        XCTAssertEqual(app.draft, original)
        XCTAssertTrue(app.problem?.contains("shorter phrase") == true)
        XCTAssertFalse(app.launching)
    }

    func testInvalidRecordingsNeverReachKeychainOrReview() async throws {
        let keys = VoiceKeys()
        let app = studio(keys)
        optIn(app)
        for input in [[], [Int16](repeating: 0, count: 4_000), [Int16](repeating: 1000, count: 320_001)]
        {
            let id = try XCTUnwrap(app.cloudVoice.begin(app, mode: .phrase))
            app.cloudVoice.receive(.success(input), studio: app, id: id)
            XCTAssertFalse(app.cloudVoice.active)
            XCTAssertNotNil(app.problem)
        }
        let accounts = await keys.accesses
        XCTAssertTrue(accounts.isEmpty)
    }

    func testExpiredClipAndLateRecordingAfterShutdownAreDiscarded() async throws {
        let keys = VoiceKeys()
        let app = studio(keys)
        optIn(app)
        let old = try XCTUnwrap(app.cloudVoice.begin(app, mode: .press))
        app.cloudVoice.receive(
            .success(clip), studio: app, id: old, stoppedAt: .now.advanced(by: .seconds(-61)))
        try await waitFor { !app.reviewingAudio && !app.microphoneActive }
        XCTAssertTrue(app.openAIVoiceEnabled)
        app.cloudVoice.send(
            app, id: old,
            testing: { _, _, _ in
                XCTFail("Expired clip sent"); return ""
            })
        let recording = try XCTUnwrap(app.cloudVoice.begin(app, mode: .phrase))
        await app.shutdown()
        app.cloudVoice.receive(.success(clip), studio: app, id: recording)
        XCTAssertFalse(app.openAIVoiceEnabled)
        XCTAssertFalse(app.microphoneActive)
        let reads = await keys.accesses
        XCTAssertTrue(reads.isEmpty)
    }

    #if ORBIT_VENDOR_UI_TEST
        func testCloudVoiceReviewAndSettingsFit() async throws {
            _ = NSApplication.shared
            let app = studio()
            app.setting = .voice
            optIn(app)
            _ = try record(app)
            let local = studio()
            defer { app.cancelVoice() }
            for dark in [false, true] {
                for (name, pane, width) in [
                    ("clip", AnyView(CommandBar(app)), 646.0),
                    ("voice", AnyView(SettingsPanel(app)), 720.0),
                    ("setup", AnyView(CloudVoiceSetup(studio: app).background(Ink.surface)), 472.0),
                    ("local", AnyView(CloudVoiceSetup(studio: local).background(Ink.surface)), 472.0),
                ] {
                    let view = NSHostingView(
                        rootView: pane.environment(\.colorScheme, dark ? .dark : .light))
                    view.sizingOptions = name == "voice" ? .minSize : .intrinsicContentSize
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: width, height: 524),
                        styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    try await Task.sleep(for: .milliseconds(75))
                    if name != "voice" {
                        XCTAssertEqual(view.fittingSize.width, width, accuracy: 1)
                        window.setContentSize(view.fittingSize)
                    }
                    view.layoutSubtreeIfNeeded()
                    XCTAssertEqual(view.bounds.width, width, accuracy: 1)
                    XCTAssertLessThanOrEqual(view.bounds.height, 524)
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    if ProcessInfo.processInfo.environment["ORBIT_SPEECH_RENDERS"] == "1" {
                        let output = URL(filePath: #filePath).deletingLastPathComponent()
                            .deletingLastPathComponent().deletingLastPathComponent()
                            .appending(path: ".build/cloud-\(name)-\(dark).png")
                        try bitmap.representation(using: .png, properties: [:])?.write(
                            to: output, options: .atomic)
                    }
                }
            }
        }
    #endif
}
