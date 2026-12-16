#if ORBIT_ENGINE_TEST
    import AVFoundation
    import XCTest

    @testable import OrbitAudio

    /// Route the real synthesizer's PCM through the local audio input pipeline.
    /// No microphone, default output device or recordings.
    @MainActor final class SpeechEngineIntegrationTests: XCTestCase {
        func testRendersSpeechInMemoryAndInterruptsNextUtterance() async throws {
            let (events, levels) = AsyncStream<Level>.makeStream(bufferingPolicy: .bufferingNewest(2))
            let pipe = AudioPipe(apple: nil, levels: levels)
            let speaker = Speaker {
                SystemPlayback { @Sendable buffer in
                    guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                    pipe.consume(pcm)
                }
            }
            defer { speaker.stop() }
            speaker.say("The search is complete.", locale: "en-US", rate: 0.5)
            XCTAssertTrue(speaker.active)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while speaker.active && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(speaker.active, "No completion from the system synthesizer")
            let samples = pipe.finish()
            XCTAssertGreaterThan(samples.count, 4_000)
            XCTAssertTrue(samples.contains { $0 > 100 })
            var heard = false
            for await value in events { heard = heard || value.heardSpeech }
            XCTAssertTrue(heard)
            speaker.say(String(repeating: "Orbit. ", count: 45), locale: "en-US", rate: 0.35)
            XCTAssertTrue(speaker.active)
            speaker.stop()
            XCTAssertFalse(speaker.active)
        }
    }
#endif
