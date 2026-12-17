import AVFoundation
import XCTest

@testable import OrbitAudio

final class SignalTests: XCTestCase {
    func testHealthyLocalAppleSilenceCanRenewAcrossManyDeadlines() {
        var start = ContinuousClock.now
        for _ in 0..<120 {
            var turn = ContinuousCapture(whisper: false, at: start)
            XCTAssertFalse(turn.canRenew(at: start))
            for second in 1...54 {
                let sample = start.advanced(by: .seconds(second))
                turn.received(speech: false, at: sample)
                XCTAssertTrue(turn.canRenew(at: sample))
                XCTAssertEqual(turn.check(at: sample), .wait(.seconds(min(4, 55 - second))))
            }
            start = start.advanced(by: .seconds(55))
            XCTAssertEqual(turn.check(at: start), .renew)
        }
        XCTAssertTrue(ContinuousCapture.noSpeech(NSError(domain: "kAFAssistantErrorDomain", code: 1110)))
        XCTAssertFalse(
            ContinuousCapture.noSpeech(NSError(domain: "kAFAssistantErrorDomain", code: 1101)))
        XCTAssertFalse(ContinuousCapture.noSpeech(NSError(domain: "unrelated", code: 1110)))
        XCTAssertFalse(ContinuousCapture.noSpeech(nil))
    }

    func testNoSilentRenewalAfterSpeechPartialOrMissingInput() {
        let start = ContinuousClock.now
        let end = start.advanced(by: .seconds(55))
        var turn = ContinuousCapture(whisper: false, at: start)
        XCTAssertEqual(turn.check(at: start.advanced(by: .seconds(4))), .lostInput)
        turn.received(speech: false, at: start.advanced(by: .seconds(50)))
        XCTAssertFalse(turn.canRenew(at: end))
        XCTAssertEqual(turn.check(at: end), .lostInput)
        turn.received(speech: false, at: end)
        var partial = turn
        partial.partial = true
        turn.received(speech: true, at: end)
        for active in [partial, turn] {
            XCTAssertFalse(active.canRenew(at: end))
            XCTAssertEqual(active.check(at: end), .cutoff)
        }
    }

    func testContinuousWhisperBudgetStartsWithSpeechAfterAnHourOfSilence() {
        let start = ContinuousClock.now
        var turn = ContinuousCapture(whisper: true, at: start)
        for second in 0..<3600 {
            let sample = start.advanced(by: .seconds(second))
            turn.received(speech: false, at: sample)
            XCTAssertEqual(turn.check(at: sample), .wait(.seconds(4)))
        }
        for second in 3600...3655 {
            let sample = start.advanced(by: .seconds(second))
            turn.received(speech: true, at: sample)
            let expected = ContinuousCapture.Check.wait(.seconds(min(4, 3655 - second)))
            XCTAssertEqual(turn.check(at: sample), second == 3655 ? .cutoff : expected)
        }
    }

    func testHardCaptureLimitRequiresReviewEvenWhenTheRecognizerIsConfident() {
        for cutoff in [true, false] {
            let event = VoiceEvent.recognition(
                "  Open Calendar  ", confident: true, reachedTimeLimit: cutoff, latencyMs: 9)
            guard case .final(let text, let confident, let duration) = event else {
                return XCTFail("A usable transcript should remain editable")
            }
            XCTAssertEqual(text, "Open Calendar")
            XCTAssertEqual(confident, !cutoff)
            XCTAssertEqual(duration, 9)
        }
        let long = String(repeating: "e\u{301}", count: 2049)
        guard
            case .failed = VoiceEvent.recognition(
                long, confident: true, reachedTimeLimit: false, latencyMs: 0)
        else { return XCTFail("Recognition must respect the same scalar limit as typed input") }
    }

    func testEndpointRequiresVoiceAndSilence() {
        var vad = Detector()
        vad.advance(rms: 0.00001, duration: 3)
        XCTAssertFalse(vad.shouldFinish)
        vad.advance(rms: 0.1, duration: 0.08)
        vad.advance(rms: 0.001, duration: 1)
        XCTAssertFalse(vad.shouldFinish, "A brief transient should not trigger a command.")
        vad.advance(rms: 0.055, duration: 0.8)
        vad.advance(rms: 0.001, duration: 0.4)
        XCTAssertFalse(vad.shouldFinish)
        vad.advance(rms: 0.001, duration: 0.45)
        XCTAssertTrue(vad.shouldFinish)
    }

    func testPCMResamplesDurationAndClamps() {
        for rate in [44100, 48000] {
            var audio = PCM16()
            for _ in 0..<rate { audio.append(0.5, at: Double(rate)) }
            XCTAssertEqual(audio.output.count, 16000)
            XCTAssertTrue(audio.output.allSatisfy { abs(Int($0) - 16384) <= 1 })
        }
        var input = PCM16()
        input.append(2, at: 16000)
        input.append(.nan, at: 16000)
        XCTAssertEqual(input.output, [32767, 0])
    }

    func testContinuousWhisperDropsLongIdleAudioButKeepsQuietOnsetAndWholePhrase() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        block.frameLength = block.frameCapacity
        let channel = try XCTUnwrap(block.floatChannelData?.pointee)
        let (_, idleLevels) = AsyncStream<Level>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let (_, pressLevels) = AsyncStream<Level>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let continuous = AudioPipe(apple: nil, levels: idleLevels, trimLeadingSilence: true)
        let pressed = AudioPipe(apple: nil, levels: pressLevels)
        channel.update(repeating: 0, count: Int(block.frameLength))
        // More than a full PCM buffer of silence before the first phrase.
        for _ in 0..<1300 { continuous.consume(block) }
        func feed(_ sample: Float, blocks: Int) {
            channel.update(repeating: sample, count: Int(block.frameLength))
            for _ in 0..<blocks {
                continuous.consume(block)
                pressed.consume(block)
            }
        }
        feed(0.001, blocks: 100)
        feed(0, blocks: 80)
        feed(0.004, blocks: 4)
        feed(0.15, blocks: 50)
        feed(0, blocks: 18)
        let whole = pressed.finish()
        let recent = continuous.finish()
        XCTAssertEqual(whole.count, 252 * 800)
        XCTAssertLessThan(recent.count, (40 + 50 + 18) * 800)
        XCTAssertGreaterThan(recent.count, (4 + 50 + 18) * 800)
        XCTAssertTrue(whole.suffix(recent.count).elementsEqual(recent))
        XCTAssertTrue(continuous.finish().isEmpty)
    }
}
