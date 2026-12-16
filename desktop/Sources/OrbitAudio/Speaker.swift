import AVFoundation
import Observation

@MainActor protocol SpeechPlayback: AnyObject {
    func start(_ utterance: AVSpeechUtterance, ended: @escaping @MainActor @Sendable () -> Void)
    func stop()
}

/// A distinct delegate per utterance keeps delayed cancellation events tied to the
/// speech they belong to. An earlier event must not disable the current stop control.
@MainActor final class SystemPlayback: NSObject, SpeechPlayback, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private let output: AVSpeechSynthesizer.BufferCallback?

    init(output: AVSpeechSynthesizer.BufferCallback? = nil) {
        self.output = output
        super.init()
    }
    private var completion: (@MainActor @Sendable () -> Void)?

    func start(_ utterance: AVSpeechUtterance, ended: @escaping @MainActor @Sendable () -> Void) {
        completion = ended
        synthesizer.delegate = self
        if let output {
            synthesizer.write(utterance, toBufferCallback: output)
        } else {
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        completion = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func ended() {
        let callback = completion
        completion = nil
        callback?()
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in self?.ended() }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in self?.ended() }
    }
}

@MainActor @Observable
public final class Speaker {
    private let create: @MainActor () -> any SpeechPlayback
    private var playing: (any SpeechPlayback)?
    public var active: Bool { playing != nil }

    public init() { create = { SystemPlayback() } }
    init(create: @escaping @MainActor () -> any SpeechPlayback) { self.create = create }

    public func say(_ value: String, locale: String, rate: Float) {
        stop()
        guard !value.isEmpty else { return }
        let message = AVSpeechUtterance(string: String(value.prefix(380)))
        message.voice = AVSpeechSynthesisVoice(language: locale)
        message.rate = min(max(rate, 0.3), 0.62)
        let speech = create()
        playing = speech
        speech.start(message) { [weak self, weak speech] in
            guard let self, let speech, self.playing === speech else { return }
            self.playing = nil
        }
    }

    public func stop() {
        let current = playing
        playing = nil
        current?.stop()
    }
}
