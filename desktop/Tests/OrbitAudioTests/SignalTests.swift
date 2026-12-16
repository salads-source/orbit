import XCTest

@testable import OrbitAudio

final class SignalTests: XCTestCase {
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
}
