import AVFoundation
import Foundation
import OrbitCore
import Speech

/// Local RMS endpoint detection. Time comes from sample counts, independent of callback cadence.
struct Detector {
    var speech = 0.0
    var silence = 0.0
    var noise = 0.002
    var heardVoice: Bool { speech >= 0.12 }
    var shouldFinish: Bool { heardVoice && silence >= 0.82 }

    mutating func advance(rms: Float, duration: Double) {
        guard duration > 0, duration.isFinite, rms.isFinite else { return }
        if Double(rms) > max(0.008, noise * 3.2) {
            speech += duration
            silence = 0
        } else {
            silence += duration
            noise = min(0.011, max(0.0002, noise * 0.96 + Double(rms) * 0.04))
            if !heardVoice && silence > 0.25 { speech = 0 }
        }
    }
}

/// Uniform, low-pass box integration preserves duration across 44.1 and 48 kHz callbacks.
/// Inference receives 16 kHz mono PCM. Stop collecting at the session limit.
struct PCM16 {
    private(set) var output: [Int16] = []
    private var sum = 0.0
    private var phase = 0.0
    static let rate = 16000.0
    static let maxSamples = 16_000 * 60
    private let limit: Int

    init(limit: Int = Self.maxSamples) {
        self.limit = min(limit, Self.maxSamples)
    }

    /// Keep a full second before the speech detector fires so quiet initial
    /// syllables survive. Discard in batches instead of moving every sample.
    mutating func trimWhileIdle() {
        let second = Int(Self.rate)
        if output.count > 2 * second { output.removeFirst(output.count - second) }
    }

    mutating func append(_ sample: Float, at rate: Double) {
        guard rate > 0 && rate.isFinite && output.count < limit else { return }
        let period = rate / Self.rate
        var end = 1.0
        while end > 1e-10, output.count < limit {
            let fraction = min(end, period - phase)
            let clamped: Float = sample.isFinite ? min(max(sample, -1), 1) : 0
            sum += Double(clamped) * fraction
            phase += fraction
            end -= fraction
            if phase >= period - 1e-10 {
                output.append(Int16(clamping: Int((sum / period * 32767).rounded())))
                sum = 0
                phase = 0
            }
        }
    }
}

struct Level: Sendable {
    let amplitude: Double
    let heardSpeech: Bool
    let endpoint: Bool
}

/// Use the service's time limit for Apple, but start Whisper's phrase
/// budget at speech onset. A quiet input still produces audio buffers.
struct ContinuousCapture {
    typealias Instant = ContinuousClock.Instant
    enum Check: Equatable {
        case wait(Duration), lostInput, renew, cutoff
    }

    private let started: Instant
    private let whisper: Bool
    private var latest: Instant?
    private var onset: Instant?
    var partial = false

    init(whisper: Bool, at now: Instant) {
        self.whisper = whisper
        started = now
    }

    mutating func received(speech: Bool, at now: Instant) {
        latest = now
        if speech && onset == nil { onset = now }
    }

    func canRenew(at now: Instant) -> Bool {
        guard let latest else { return false }
        return !whisper && onset == nil && !partial && latest.duration(to: now) < .seconds(4)
    }

    func check(at now: Instant) -> Check {
        let inputDeadline = (latest ?? started).advanced(by: .seconds(4))
        guard now < inputDeadline else { return .lostInput }
        let start = whisper ? onset : started
        guard let start else { return .wait(now.duration(to: inputDeadline)) }
        let deadline = start.advanced(by: .seconds(55))
        if now >= deadline { return canRenew(at: now) ? .renew : .cutoff }
        return .wait(now.duration(to: min(inputDeadline, deadline)))
    }

    /// A recognizer reporting silence is different from an unavailable
    /// device, service error, denied permission or network interruption.
    static func noSpeech(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == "kAFAssistantErrorDomain" && error.code == 1110
    }
}

/// Only this object crosses the audio thread boundary. It copies bounded numeric samples
/// and levels, never retains a borrowed AVAudioPCMBuffer or writes a microphone file.
final class AudioPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var detector = Detector()
    private var pcm: PCM16
    private let trimLeadingSilence: Bool
    private let request: SFSpeechAudioBufferRecognitionRequest?
    private let levels: AsyncStream<Level>.Continuation

    init(
        apple: SFSpeechAudioBufferRecognitionRequest?, levels: AsyncStream<Level>.Continuation,
        limit: Int = PCM16.maxSamples, trimLeadingSilence: Bool = false
    ) {
        pcm = PCM16(limit: limit)
        self.trimLeadingSilence = trimLeadingSilence && apple == nil
        request = apple
        self.levels = levels
    }

    func consume(_ audio: AVAudioPCMBuffer) {
        guard let channel = audio.floatChannelData?.pointee, audio.frameLength > 0 else { return }
        let rate = audio.format.sampleRate
        let count = Int(audio.frameLength)
        let stride = audio.stride
        guard (8000...384000).contains(rate), stride > 0 else { return }
        lock.withLock {
            guard !closed else { return }
            var sum: Float = 0
            for index in 0..<count {
                let sample = channel[index * stride]
                sum += sample * sample
                if request == nil { pcm.append(sample, at: rate) }
            }
            request?.append(audio)
            let rms = sqrt(sum / Float(count))
            detector.advance(rms: rms, duration: Double(count) / rate)
            if trimLeadingSilence && !detector.heardVoice { pcm.trimWhileIdle() }
            levels.yield(
                .init(
                    amplitude: rms.isFinite ? min(1, Double(rms) * 9) : 0,
                    heardSpeech: detector.heardVoice, endpoint: detector.shouldFinish))
        }
    }

    func finish() -> [Int16] {
        lock.withLock {
            guard !closed else { return [] }
            closed = true
            levels.finish()
            request?.endAudio()
            defer { pcm = PCM16() }
            return pcm.output
        }
    }
}

actor Microphone {
    private var engine: AVAudioEngine?
    private var closed = false
    func start(_ pipe: AudioPipe) throws {
        guard !closed else { throw CancellationError() }
        try Task.checkCancellation()
        let instance = AVAudioEngine()
        let input = instance.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0, format.commonFormat == .pcmFormatFloat32
        else {
            throw UserIssue("Connect a microphone with an available audio input.")
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { @Sendable buffer, _ in
            pipe.consume(buffer)
        }
        instance.prepare()
        do {
            try instance.start()
            engine = instance
        } catch {
            input.removeTap(onBus: 0)
            throw UserIssue("The microphone could not start. Check the input device and permissions.")
        }
    }

    func stop() {
        closed = true
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}
