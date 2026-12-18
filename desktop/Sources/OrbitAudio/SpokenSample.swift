import AVFAudio
import Foundation
import OrbitCore
import OrbitWhisper

/// A local diagnostic. Render one English sentence into memory and use the
/// installed Whisper helper. No recording, speaker output or command delivery.
@MainActor public enum SpokenSample {
    public static func transcribe(_ phrase: String, model: String) async throws -> String {
        let audio = try await samples(phrase)
        let transcript = try await Whisper.transcribe(samples: audio, model: model)
        try Task.checkCancellation()
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            transcript.unicodeScalars.count <= 4096
        else { throw UserIssue("The local speech check returned no usable transcript.") }
        return transcript
    }

    /// Signed 16-bit mono at 16 kHz, ready for the same decoder as voice input.
    public static func samples(_ phrase: String) async throws -> [Int16] {
        try Task.checkCancellation()
        guard phrase.utf8.count <= 2048, phrase.unicodeScalars.count <= 500,
            phrase.contains(where: { $0.isLetter || $0.isNumber }),
            !phrase.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
            })
        else { throw UserIssue("Use one short sentence for the speech check.") }
        guard let voice = AVSpeechSynthesisVoice(language: "en-US") else {
            throw UserIssue("The local English voice is unavailable.")
        }
        let utterance = AVSpeechUtterance(string: phrase)
        utterance.voice = voice
        let synth = AVSpeechSynthesizer()
        let capture = SampleCapture()
        defer {
            capture.close()
            synth.stopSpeaking(at: .immediate)
        }
        synth.write(utterance) { @Sendable buffer in capture.accept(buffer) }
        return try await capture.collect(until: .now.advanced(by: .seconds(30)))
    }
}

/// Buffer callbacks can cross threads. Keep only bounded numeric samples and
/// never accept a partial sentence if a buffer is corrupt or the limit is hit.
final class SampleCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var pcm: PCM16
    private var finished = false
    private var invalid = false

    init(limit: Int = PCM16.maxSamples) {
        self.limit = min(limit, PCM16.maxSamples)
        pcm = PCM16(limit: self.limit)
    }

    func accept(_ buffer: AVAudioBuffer) {
        lock.withLock {
            guard !finished, !invalid else { return }
            guard let audio = buffer as? AVAudioPCMBuffer else { invalid = true; return }
            guard audio.frameLength > 0 else { finished = true; return }
            let rate = audio.format.sampleRate
            guard (8000...384000).contains(rate), audio.stride > 0 else { invalid = true; return }
            let floats = audio.floatChannelData?.pointee
            let integers = audio.int16ChannelData?.pointee
            for frame in 0..<Int(audio.frameLength) {
                let index = frame * audio.stride
                if let floats {
                    pcm.append(floats[index], at: rate)
                } else if let integers {
                    pcm.append(Float(integers[index]) / 32_768, at: rate)
                } else {
                    invalid = true
                    return
                }
                if pcm.output.count >= limit { invalid = true; return }
            }
        }
    }

    func close() {
        lock.withLock {
            invalid = true
            pcm = PCM16()
        }
    }

    func collect(until deadline: ContinuousClock.Instant) async throws -> [Int16] {
        while true {
            try Task.checkCancellation()
            guard .now < deadline else { throw UserIssue("The local speech check timed out.") }
            let output: [Int16]? = lock.withLock {
                if invalid { return [] }
                return finished ? pcm.output : nil
            }
            if let audio = output {
                guard audio.count >= 1600, audio.contains(where: { abs(Int($0)) > 180 }) else {
                    throw UserIssue("The speech sample was missing or incomplete.")
                }
                return audio
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
