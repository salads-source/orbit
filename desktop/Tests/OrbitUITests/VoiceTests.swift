import Foundation
import OrbitAudio
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class VoiceTests: XCTestCase {
    private func studio() -> Studio {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.connection = .online
        studio.preferences.sendDictation = true
        return studio
    }

    func testPartialAndLowConfidenceTranscriptsCannotSend() {
        let app = studio()
        let scope = CommandScope(app)
        app.receiveSpeech(.partial("Emergency stop"), mode: .phrase, initial: scope)
        XCTAssertEqual(app.voiceTranscript, "Emergency stop")
        XCTAssertFalse(app.emergency)
        XCTAssertTrue(app.draft.isEmpty)
        XCTAssertFalse(app.launching)
        app.receiveSpeech(
            .final("Search for Orbit", confident: false, latencyMs: 332), mode: .phrase,
            initial: scope)
        XCTAssertFalse(app.launching)
        XCTAssertEqual(app.lastVoiceMS, 332)
        XCTAssertEqual(app.draft, "Search for Orbit")
        XCTAssertTrue(app.voiceTranscript.isEmpty)
    }

    func testChangingTargetDuringSpeechRequiresReview() {
        let app = studio()
        let initial = CommandScope(app)
        app.target = "chrome:synthetic"
        app.receiveSpeech(
            .final("Scroll down", confident: true, latencyMs: 0), mode: .press, initial: initial)
        XCTAssertFalse(app.launching)
        XCTAssertEqual(app.draft, "Scroll down")
    }

    func testExistingDraftAndFailedRecognitionKeepUserInput() {
        let app = studio()
        let scope = CommandScope(app)
        app.draft = "Read"
        app.receiveSpeech(
            .final("results", confident: true, latencyMs: 12), mode: .phrase, initial: scope)
        XCTAssertFalse(app.launching)
        XCTAssertEqual(app.draft, "Read results")
        app.receiveSpeech(.partial("search"), mode: .phrase, initial: scope)
        app.receiveSpeech(.failed("interrupted"), mode: .phrase, initial: scope)
        XCTAssertEqual(app.draft, "Read results")
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        XCTAssertFalse(app.launching)
    }

    func testLocalOnlyRevokesAppleNetworkConsentAndDiscardsPartialSpeech() {
        let app = studio()
        app.preferences.localOnly = false
        app.appleSpeechNetwork = true
        app.voiceTranscript = "Pending speech"
        app.preferences.localOnly = true
        XCTAssertFalse(app.appleSpeechNetwork)
        XCTAssertFalse(app.microphoneActive)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        app.preferences.localOnly = false
        XCTAssertFalse(app.appleSpeechNetwork)
    }

    func testVoiceCancellationIsLocal() {
        let app = studio()
        app.voiceTranscript = "Pending"
        app.receiveSpeech(
            .final("Stop listening.", confident: true, latencyMs: 5), mode: .continuous,
            initial: CommandScope(app))
        XCTAssertFalse(app.launching)
        XCTAssertFalse(app.emergency)
        XCTAssertTrue(app.voiceTranscript.isEmpty)
        app.receiveSpeech(
            .final("Emergency stop!", confident: true, latencyMs: 5), mode: .phrase,
            initial: CommandScope(app))
        XCTAssertTrue(app.emergency)
        XCTAssertFalse(app.canDispatch)
    }
}
