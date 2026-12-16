import AVFoundation
import Observation

@MainActor @Observable
public final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    public private(set) var active = false
    @ObservationIgnored private lazy var synthesizer: AVSpeechSynthesizer = {
        let voice = AVSpeechSynthesizer()
        voice.delegate = self
        return voice
    }()

    public override init() { super.init() }

    public func say(_ value: String, locale: String, rate: Float) {
        stop()
        guard !value.isEmpty else { return }
        let message = AVSpeechUtterance(string: String(value.prefix(380)))
        message.voice = AVSpeechSynthesisVoice(language: locale)
        message.rate = min(max(rate, 0.3), 0.62)
        active = true
        synthesizer.speak(message)
    }

    public func stop() {
        if active { synthesizer.stopSpeaking(at: .immediate) }
        active = false
    }

    public nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in self?.active = false }
    }
}
