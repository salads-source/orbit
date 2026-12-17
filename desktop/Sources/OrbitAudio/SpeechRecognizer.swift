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

    static func recognition(
        _ transcript: String, confident: Bool, reachedTimeLimit: Bool, latencyMs: Double
    ) -> Self {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 4096 else {
            return .failed("No usable final instruction. Try again.")
        }
        return .final(text, confident: confident && !reachedTimeLimit, latencyMs: latencyMs)
    }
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
    public typealias ClipHandler = @MainActor @Sendable (Result<[Int16], UserIssue>) -> Void
    @ObservationIgnored private var clip: ClipHandler?
    @ObservationIgnored private var microphone: Microphone?
    @ObservationIgnored private var stream: AudioPipe?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognition: SFSpeechRecognitionTask?
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    @ObservationIgnored private var processing: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var stoppedAt: ContinuousClock.Instant?
    @ObservationIgnored private var reachedTimeLimit = false
    @ObservationIgnored private var capture: ContinuousCapture?
    public init() {}

    public func start(
        _ mode: VoiceMode, configuration: VoiceConfiguration,
        receive: @escaping @MainActor @Sendable (VoiceEvent) -> Void
    ) {
        begin(mode, configuration: configuration, receive: receive, clip: nil)
    }

    /// Capture a bounded, locally held phrase without invoking any recognizer.
    /// The caller must obtain consent separately before sending it anywhere.
    public func recordClip(_ mode: VoiceMode, receive: @escaping ClipHandler) {
        guard mode != .continuous else {
            receive(.failure(UserIssue("Continuous listening is unavailable for cloud dictation.")))
            return
        }
        begin(mode, configuration: VoiceConfiguration(locale: ""), receive: nil, clip: receive)
    }

    private func begin(
        _ mode: VoiceMode, configuration: VoiceConfiguration,
        receive: (@MainActor @Sendable (VoiceEvent) -> Void)?, clip: ClipHandler?
    ) {
        cancel()
        self.mode = mode
        self.clip = clip
        packet = receive
        phase = .preparing
        heardSpeech = false
        reachedTimeLimit = false
        stoppedAt = nil
        network = configuration.appleNetwork
        whisperModel = configuration.whisperModel
        levels = Array(repeating: 0, count: 22)
        let session = token
        processing = Task { [weak self] in
            guard let self, self.token == session, !Task.isCancelled else { return }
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
        guard config.whisperModel == nil, clip == nil else { return }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0.rawValue) }
        }
        guard status == SFSpeechRecognizerAuthorizationStatus.authorized.rawValue else {
            throw UserIssue("Speech recognition access is required for Apple Speech.")
        }
    }

    private func record(_ config: VoiceConfiguration, session: UUID) async throws {
        if mode == .continuous {
            capture = ContinuousCapture(whisper: config.whisperModel != nil, at: .now)
        }
        let apple: SFSpeechAudioBufferRecognitionRequest?
        if config.whisperModel == nil && clip == nil {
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
            recognition = Self.appleTask(recognizer, request) { [weak self] event in
                guard let self, self.token == session else { return }
                switch event {
                case .failure(let silence):
                    if silence, !self.network, self.renewSilentTurn() { return }
                    self.fail(
                        UserIssue("Speech recognition ended without a final transcript."),
                        session: session)
                case .final(let text, let confident):
                    if text.isEmpty && self.renewSilentTurn() { return }
                    self.complete(
                        text, confident: confident && (self.mode != .continuous || self.heardSpeech))
                case .partial(let text):
                    self.capture?.partial = true
                    self.packet?(.partial(text))
                }
            }
            apple = request
        } else {
            apple = nil
        }

        let (sequence, writer) = AsyncStream<Level>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let limit = clip == nil ? PCM16.maxSamples : OpenAITranscription.sampleLimit
        let pipe = AudioPipe(
            apple: apple, levels: writer, limit: limit,
            trimLeadingSilence: mode == .continuous && config.whisperModel != nil)
        stream = pipe
        let device = Microphone()
        microphone = device
        try await device.start(pipe)
        guard token == session else { await device.stop(); return }
        phase = .listening
        levelTask = Task { [weak self] in
            for await message in sequence {
                guard let self, self.token == session, self.phase == .listening else { break }
                self.capture?.received(speech: message.heardSpeech, at: .now)
                self.heardSpeech = message.heardSpeech
                self.levels.removeFirst()
                self.levels.append(message.amplitude)
                if self.mode != .press && message.endpoint { self.finish(); break }
            }
        }
        if mode == .continuous {
            watchContinuousInput(session)
            return
        }
        let seconds = clip == nil ? 55 : OpenAITranscription.maxSeconds
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.token == session else { return }
            // The deadline may have cut off a qualifier or the destination.
            // Only a natural endpoint or user-finished phrase can auto-send.
            self.reachedTimeLimit = true
            self.finish()
        }
    }

    private func watchContinuousInput(_ session: UUID) {
        timeout = Task { [weak self] in
            while !Task.isCancelled, self?.token == session,
                let check = self?.capture?.check(at: .now)
            {
                switch check {
                case .wait(let delay):
                    do { try await Task.sleep(for: delay) } catch { return }
                case .lostInput:
                    self?.reportInputLoss(session)
                    return
                case .renew:
                    if self?.renewSilentTurn() == true { return }
                    fallthrough
                case .cutoff:
                    self?.reachedTimeLimit = true
                    self?.finish()
                    return
                }
            }
        }
    }

    private func reportInputLoss(_ session: UUID) {
        fail(
            UserIssue("Audio input stopped. Check the microphone and restart listening."),
            session: session)
    }

    /// A recognizer final or natural endpoint may reach the main actor
    /// before the timer, even though the capture deadline has elapsed.
    private func validateEndpoint() -> Bool {
        guard phase == .listening, let capture else { return true }
        switch capture.check(at: .now) {
        case .wait: return true
        case .lostInput:
            reportInputLoss(token)
            return false
        case .renew, .cutoff:
            reachedTimeLimit = true
            return true
        }
    }

    /// Retire an idle turn after an empty Apple final or at the buffer
    /// limit. Don't send silence to Whisper or dispatch a partial transcript.
    private func renewSilentTurn() -> Bool {
        guard mode == .continuous, phase == .listening, capture?.canRenew(at: .now) == true
        else { return false }
        retireEmptyTurn()
        return true
    }

    private func retireEmptyTurn() {
        let callback = packet
        cancel()
        callback?(.final("", confident: false, latencyMs: 0))
    }

    private enum AppleEvent: Sendable {
        case partial(String)
        case final(String, confident: Bool)
        case failure(silence: Bool)
    }

    private nonisolated static func appleTask(
        _ recognizer: SFSpeechRecognizer,
        _ request: SFSpeechAudioBufferRecognitionRequest,
        callback: @escaping @MainActor @Sendable (AppleEvent) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let event: AppleEvent
            if let error {
                event = .failure(silence: text.isEmpty && ContinuousCapture.noSpeech(error))
            } else if let result, result.isFinal {
                let values = result.bestTranscription.segments.map(\.confidence).filter { $0 > 0 }
                let confident = !values.isEmpty && values.reduce(0, +) / Float(values.count) >= 0.45
                event = .final(text, confident: confident)
            } else if !text.isEmpty {
                event = .partial(text)
            } else {
                return
            }
            Task { @MainActor in callback(event) }
        }
    }

    public func finish() {
        if phase == .preparing {
            let handler = clip
            cancel()
            handler?(.failure(UserIssue("Wait for the microphone to start before speaking.")))
            return
        }
        guard phase == .listening, validateEndpoint() else { return }
        phase = .transcribing
        stoppedAt = .now
        let session = token
        let samples = endCapture()
        if let clip {
            let heard = heardSpeech
            cancel()
            if heard, (1_600...OpenAITranscription.sampleLimit).contains(samples.count) {
                clip(.success(samples))
            } else {
                clip(.failure(UserIssue("No clear speech detected. The recording was discarded.")))
            }
        } else if let model = whisperModel {
            if samples.count >= PCM16.maxSamples { reachedTimeLimit = true }
            processing = Task { [weak self] in
                do {
                    let text = try await Whisper.transcribe(samples: samples, model: model)
                    guard let self, self.token == session else { return }
                    self.complete(text, confident: self.heardSpeech)
                } catch is CancellationError { return } catch {
                    guard let self, self.token == session else { return }
                    if self.mode == .continuous, !self.reachedTimeLimit, Whisper.isNoSpeech(error) {
                        self.retireEmptyTurn()
                    } else {
                        self.fail(error, session: session)
                    }
                }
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
        guard validateEndpoint() else { return }
        let duration = (stoppedAt?.duration(to: .now) ?? .zero).components
        let ms = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
        let result = VoiceEvent.recognition(
            transcript, confident: confident, reachedTimeLimit: reachedTimeLimit, latencyMs: ms)
        let callback = packet
        cancel()
        callback?(result)
    }

    private func fail(_ error: Error, session: UUID) {
        guard token == session else { return }
        let callback = packet
        let handler = clip
        let message = (error as? LocalizedError)?.errorDescription ?? "Local transcription failed."
        cancel()
        handler?(.failure(UserIssue(message)))
        callback?(.failed(message))
    }

    public func cancel() {
        token = UUID()
        packet = nil
        clip = nil
        processing?.cancel()
        processing = nil
        _ = endCapture()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        capture = nil
        network = false
        phase = .idle
    }
}
