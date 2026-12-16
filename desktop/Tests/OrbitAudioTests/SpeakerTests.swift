import AVFoundation
import XCTest

@testable import OrbitAudio

@MainActor private final class SilentPlayback: SpeechPlayback {
    var message: AVSpeechUtterance?
    var ended: (@MainActor @Sendable () -> Void)?
    var stops = 0

    func start(_ utterance: AVSpeechUtterance, ended: @escaping @MainActor @Sendable () -> Void) {
        message = utterance
        self.ended = ended
    }

    func stop() { stops += 1 }
}

@MainActor final class SpeakerTests: XCTestCase {
    func testDelayedCompletionCannotSuppressEmergencyInterruption() {
        let first = SilentPlayback()
        let next = SilentPlayback()
        var queue = [first, next]
        let speaker = Speaker { queue.removeFirst() }
        speaker.say("One", locale: "en-US", rate: 0.5)
        XCTAssertTrue(speaker.active)
        speaker.say("Two", locale: "en-US", rate: 0.5)
        XCTAssertEqual(first.stops, 1)
        first.ended?()
        XCTAssertTrue(speaker.active)
        speaker.stop()
        XCTAssertEqual(next.stops, 1)
        XCTAssertFalse(speaker.active)
        next.ended?()
        speaker.stop()
        XCTAssertEqual(next.stops, 1)
        XCTAssertFalse(speaker.active)
    }

    func testBoundedSpeechAndNaturalCompletion() {
        let playback = SilentPlayback()
        let speaker = Speaker { playback }
        speaker.say("", locale: "en-US", rate: 0.5)
        XCTAssertFalse(speaker.active)
        speaker.say(String(repeating: "a", count: 500), locale: "en-US", rate: 1)
        XCTAssertEqual(playback.message?.speechString.count, 380)
        XCTAssertEqual(playback.message?.rate, 0.62)
        playback.ended?()
        XCTAssertFalse(speaker.active)
        speaker.stop()
        XCTAssertEqual(playback.stops, 0)
    }
}
