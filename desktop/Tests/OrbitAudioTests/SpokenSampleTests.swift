import AVFAudio
import OrbitCore
import XCTest

@testable import OrbitAudio

@MainActor final class SpokenSampleTests: XCTestCase {
    private func block(
        _ kind: AVAudioCommonFormat = .pcmFormatFloat32, volume: Float = 0.5
    ) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: kind, sampleRate: 32_000, channels: 1, interleaved: false))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
        audio.frameLength = audio.frameCapacity
        for i in 0..<Int(audio.frameLength) {
            audio.floatChannelData?.pointee[i] = volume
            audio.int16ChannelData?.pointee[i] = Int16(volume * 32768)
        }
        return audio
    }

    func testBothVoiceFormatsResampleAndIgnoreLateBuffers() async throws {
        for kind: AVAudioCommonFormat in [.pcmFormatInt16, .pcmFormatFloat32] {
            let buffer = try block(kind)
            let capture = SampleCapture()
            capture.accept(buffer)
            buffer.frameLength = 0
            capture.accept(buffer)
            capture.accept(try block(volume: 0))
            let samples = try await capture.collect(until: .now.advanced(by: .seconds(2)))
            XCTAssertEqual(samples.count, 2000)
            XCTAssertTrue(samples.allSatisfy { abs(Int($0) - 16384) <= 1 })
        }
    }

    func testEmptySilentTruncatedOrUnsupportedAudioNeverReturnsAPartialPhrase() async throws {
        for scenario in 0..<4 {
            let capture = SampleCapture(limit: scenario == 2 ? 3000 : PCM16.maxSamples)
            if scenario != 0 { capture.accept(try block(volume: scenario == 1 ? 0 : 0.5)) }
            if scenario == 2 { capture.accept(try block()) }
            if scenario == 3 { capture.accept(try block(.pcmFormatInt32)) }
            let end = try block()
            end.frameLength = 0
            capture.accept(end)
            do {
                _ = try await capture.collect(until: .now.advanced(by: .seconds(1)))
                XCTFail("Invalid speech accepted.")
            } catch is UserIssue {}
        }
    }

    func testCancelledExpiredOrClosedCaptureCannotComplete() async throws {
        let capture = SampleCapture()
        capture.accept(try block())
        let collecting = Task { try await capture.collect(until: .now.advanced(by: .seconds(5))) }
        collecting.cancel()
        do {
            _ = try await collecting.value
            XCTFail("Cancelled capture completed.")
        } catch is CancellationError {}
        do {
            _ = try await capture.collect(until: .now)
            XCTFail("Expired capture completed.")
        } catch is UserIssue {}
        capture.close()
        let end = try block()
        end.frameLength = 0
        capture.accept(end)
        do {
            _ = try await capture.collect(until: .now.advanced(by: .seconds(1)))
            XCTFail("Late completion revived a closed capture.")
        } catch is UserIssue {}
    }

    func testMalformedPhrasesFailBeforeSynthesis() async throws {
        for phrase in ["", "    ", "...", "a\nb", "ab\u{202e}c", String(repeating: "t", count: 501)] {
            do {
                _ = try await SpokenSample.samples(phrase)
                XCTFail("Invalid sentence accepted.")
            } catch is UserIssue {}
        }
    }

    func testSystemVoiceRendersOnlyIntoMemory() async throws {
        guard AVSpeechSynthesisVoice(language: "en-US") != nil else {
            throw XCTSkip("No installed English voice.")
        }
        let audio = try await SpokenSample.samples("Group the rows by date.")
        XCTAssertTrue((1_600..<PCM16.maxSamples).contains(audio.count))
        XCTAssertTrue(audio.contains(where: { abs(Int($0)) > 180 }))
    }
}
