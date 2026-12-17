import AVFoundation
import Foundation
import Observation
import OrbitCore
import OrbitWhisper
import Speech

public enum VoiceMode: Sendable { case press, phrase, continuous }

public struct VoiceConfiguration: Sendable {
    public let locale: String
    public let whisperModel: String?
    public let appleNetwork: Bool
    public init(locale: String, whisperModel: String? = nil, appleNetwork: Bool = false) {
        self.locale = locale
        self.whisperModel = whisperModel
        self.appleNetwork = appleNetwork && whisperModel == nil
    }
}

public enum VoiceEvent: Sendable {
    case partial(String)
    case final(String, confident: Bool, latencyMs: Double)
    case failed(String)
}

@MainActor public protocol SpeechRecognizer: AnyObject {
    func start(
        _ mode: VoiceMode, configuration: VoiceConfiguration,
        receive: @escaping @MainActor @Sendable (VoiceEvent) -> Void)
    func finish()
    func cancel()
}

@MainActor @Observable
public final class VoiceController: SpeechRecognizer {
    public enum Phase: String, Sendable {
        case idle = "Ready", preparing = "Preparing", listening = "Listening", transcribing =
            "Transcribing"
    }
    public private(set) var phase = Phase.idle
    public private(set) var levels = [Double](repeating: 0, count: 22)
    public private(set) var heardSpeech = false
    public private(set) var mode = VoiceMode.phrase
    public private(set) var network = false
    public var active: Bool { phase != .idle }
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var whisperModel: String?
    @ObservationIgnored private var packet: (@MainActor @Sendable (VoiceEvent) -> Void)?
    @ObservationIgnored private var microphone: Microphone?
    @ObservationIgnored private var stream: AudioPipe?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognition: SFSpeechRecognitionTask?
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    @ObservationIgnored private var processing: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var stoppedAt: ContinuousClock.Instant?
    public init() {}

    public func start(
        _ mode: VoiceMode, configuration: VoiceConfiguration,
        receive: @escaping @MainActor @Sendable (VoiceEvent) -> Void
    ) {
        cancel()
        self.mode = mode
        packet = receive
        phase = .preparing
        heardSpeech = false
        stoppedAt = nil
        network = configuration.appleNetwork
        whisperModel = configuration.whisperModel
        levels = Array(repeating: 0, count: 22)
        let session = token
        processing = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.authorize(configuration)
                try Task.checkCancellation()
                guard self.token == session else { return }
                try await self.record(configuration, session: session)
            } catch is CancellationError { return } catch { self.fail(error, session: session) }
        }
    }

    private func authorize(_ config: VoiceConfiguration) async throws {
        if let model = config.whisperModel {
            try await Whisper.preflight(model: model)
            try Task.checkCancellation()
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard mic else { throw UserIssue("Allow Microphone access in Privacy & Security to dictate.") }
        try Task.checkCancellation()
        guard config.whisperModel == nil else { return }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0.rawValue) }
        }
        guard status == SFSpeechRecognizerAuthorizationStatus.authorized.rawValue else {
            throw UserIssue("Speech recognition access is required for Apple Speech.")
        }
    }

    private func record(_ config: VoiceConfiguration, session: UUID) async throws {
        let apple: SFSpeechAudioBufferRecognitionRequest?
        if config.whisperModel == nil {
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: config.locale)),
                recognizer.isAvailable
            else { throw UserIssue("Apple Speech is unavailable for this language.") }
            guard config.appleNetwork || recognizer.supportsOnDeviceRecognition else {
                throw UserIssue(
                    "On-device recognition is unavailable. Choose another language or a local Whisper model."
                )
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = !config.appleNetwork
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            self.recognizer = recognizer
            recognition = Self.appleTask(recognizer, request) {
                [weak self] text, final, confident, failed in
                guard let self, self.token == session else { return }
                if failed {
                    self.fail(
                        UserIssue("Speech recognition ended without a final transcript."),
                        session: session)
                } else if final {
                    if text.isEmpty && self.renewSilentTurn() { return }
                    self.complete(
                        text, confident: confident && (self.mode != .continuous || self.heardSpeech))
                } else if !text.isEmpty {
                    self.packet?(.partial(text))
                }
            }
            apple = request
        } else {
            apple = nil
        }

        let (sequence, writer) = AsyncStream<Level>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let pipe = AudioPipe(apple: apple, levels: writer)
        stream = pipe
        let device = Microphone()
        microphone = device
        try await device.start(pipe)
        guard token == session else { await device.stop(); return }
        phase = .listening
        levelTask = Task { [weak self] in
            for await message in sequence {
                guard let self, self.token == session, self.phase == .listening else { break }
                self.heardSpeech = message.heardSpeech
                self.levels.removeFirst()
                self.levels.append(message.amplitude)
                if self.mode != .press && message.endpoint { self.finish(); break }
            }
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(55)) } catch { return }
            guard let self, self.token == session else { return }
            if self.renewSilentTurn() { return }
            self.finish()
        }
    }

    /// Retire an idle turn after an empty Apple final or at the buffer
    /// limit. Don't send silence to Whisper or dispatch a partial transcript.
    private func renewSilentTurn() -> Bool {
        guard mode == .continuous, phase == .listening, !heardSpeech else { return false }
        let callback = packet
        cancel()
        callback?(.final("", confident: false, latencyMs: 0))
        return true
    }

    private nonisolated static func appleTask(
        _ recognizer: SFSpeechRecognizer,
        _ request: SFSpeechAudioBufferRecognitionRequest,
        callback: @escaping @MainActor @Sendable (String, Bool, Bool, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let final = result?.isFinal == true
            let failure = error != nil
            let values = result?.bestTranscription.segments.map(\.confidence).filter { $0 > 0 } ?? []
            let confident = !values.isEmpty && values.reduce(0, +) / Float(values.count) >= 0.45
            Task { @MainActor in callback(text, final, confident, failure) }
        }
    }

    public func finish() {
        if phase == .preparing { cancel(); return }
        guard phase == .listening else { return }
        phase = .transcribing
        stoppedAt = .now
        let session = token
        let samples = endCapture()
        if let model = whisperModel {
            processing = Task { [weak self] in
                do {
                    let text = try await Whisper.transcribe(samples: samples, model: model)
                    guard let self, self.token == session else { return }
                    self.complete(text, confident: self.heardSpeech)
                } catch is CancellationError { return } catch { self?.fail(error, session: session) }
            }
        } else {
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.fail(
                    UserIssue("No final transcript. Review the text and submit it manually."),
                    session: session)
            }
        }
    }

    private func endCapture() -> [Int16] {
        timeout?.cancel()
        timeout = nil
        levelTask?.cancel()
        levelTask = nil
        let result = stream?.finish() ?? []
        stream = nil
        if let microphone { Task { await microphone.stop() } }
        microphone = nil
        return result
    }

    private func complete(_ transcript: String, confident: Bool) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 4096 else {
            fail(UserIssue("No usable final instruction. Try again."), session: token)
            return
        }
        let duration = (stoppedAt?.duration(to: .now) ?? .zero).components
        let ms = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
        let callback = packet
        cancel()
        callback?(.final(text, confident: confident, latencyMs: ms))
    }

    private func fail(_ error: Error, session: UUID) {
        guard token == session else { return }
        let callback = packet
        let message = (error as? LocalizedError)?.errorDescription ?? "Local transcription failed."
        cancel()
        callback?(.failed(message))
    }

    public func cancel() {
        token = UUID()
        packet = nil
        processing?.cancel()
        processing = nil
        _ = endCapture()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        network = false
        phase = .idle
    }
}
