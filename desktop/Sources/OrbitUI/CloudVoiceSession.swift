import Foundation
import Observation
import OrbitAudio
import OrbitCore

/// This choice belongs to a single unlocked app session. There is no
/// background queue and no method to approve more than one recorded phrase.
@MainActor @Observable final class CloudVoiceSession {
    enum Phase { case idle, recording, review, sending }

    static let account = "voice.openai.api.openai.com.v1.audio.transcriptions"
    private(set) var enabled = false
    private(set) var phase: Phase = .idle
    private(set) var seconds: Double = 0
    private(set) var turn = UUID()
    var active: Bool { phase != .idle }
    var awaitingSend: Bool { phase == .review || phase == .sending }

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var deadline: ContinuousClock.Instant?
    @ObservationIgnored private var pending: [Int16]?
    @ObservationIgnored private var scope: CommandScope?

    func enable(_ studio: Studio, model: String) {
        guard !studio.preferences.localOnly, !studio.emergency, !studio.damagedPreferences,
            OpenAITranscription.validModel(model)
        else { return }
        studio.cancelVoice()
        studio.listeningReview = false
        studio.appleSpeechNetwork = false
        studio.preferences.transcriptionModel = model
        enabled = !studio.emergency && !studio.damagedPreferences
    }

    private func available(_ studio: Studio) -> Bool {
        enabled && studio.canDispatch && !studio.preferences.localOnly && !studio.snapshot.stopped
            && studio.fileVoice == nil && !studio.listening.active && !studio.credentials.changing
            && studio.inquiry == nil && studio.orderedRun == nil && !studio.followupUnavailable
            && !studio.pickingDisplays
            && !studio.confirmRemote && studio.pendingRemote == nil
            && !studio.snapshot.tasks.contains { $0.canContinue && $0.confirmation != nil }
            && OpenAITranscription.validModel(studio.preferences.transcriptionModel ?? "")
    }

    private func current(_ studio: Studio, id: UUID) -> Bool {
        turn == id && available(studio) && scope == CommandScope(studio)
    }

    // Context withdrawal must also abort an in-flight request, even if the
    // user doesn't touch the voice controls again.
    private func watch(_ studio: Studio, id: UUID) {
        guard turn == id else { return }
        let valid = withObservationTracking {
            current(studio, id: id)
        } onChange: { [weak self, weak studio] in
            Task { @MainActor in
                if let studio { self?.watch(studio, id: id) }
            }
        }
        if !valid {
            studio.cancelVoice()
            studio.notify("The command changed. Voice dictation stopped.")
        }
    }

    func begin(_ studio: Studio, mode: VoiceMode) -> UUID? {
        guard mode != .continuous, !active, available(studio) else { return nil }
        turn = UUID()
        phase = .recording
        scope = CommandScope(studio)
        watch(studio, id: turn)
        return turn
    }

    func record(_ studio: Studio, mode: VoiceMode) {
        guard !studio.isTesting, let id = begin(studio, mode: mode) else {
            studio.notify("Finish the current review or check Voice settings before dictating.")
            return
        }
        studio.voice.recordClip(mode) { [weak studio, weak self] result in
            if let studio { self?.receive(result, studio: studio, id: id) }
        }
    }

    func receive(
        _ result: Result<[Int16], UserIssue>, studio: Studio, id: UUID,
        stoppedAt: ContinuousClock.Instant = .now
    ) {
        guard id == turn, phase == .recording else { return }
        guard current(studio, id: id) else { cancel(); return }
        switch result {
        case .failure(let error):
            cancel()
            studio.problem = error.message
        case .success(let samples):
            guard (1600...(16_000 * OpenAITranscription.maxSeconds)).contains(samples.count),
                samples.contains(where: { abs(Int($0)) > 180 })
            else {
                cancel()
                studio.problem = "Record a short, audible phrase and try again."
                return
            }
            pending = samples
            seconds = Double(samples.count) / 16_000
            phase = .review
            let limit = min(ContinuousClock.now, stoppedAt).advanced(by: .seconds(60))
            deadline = limit
            expiry = Task { [weak self, weak studio] in
                do { try await ContinuousClock().sleep(until: limit) } catch { return }
                guard let self, self.turn == id else { return }
                self.cancel()
                studio?.notify("The unsent voice clip expired.")
            }
        }
    }

    typealias Transcribe = @Sendable ([Int16], String, String) async throws -> String

    /// The click on Send audio supplies this recording's identity. Never let
    /// an old view, a repeated click or a late Keychain prompt send another clip.
    func send(_ studio: Studio, id: UUID, testing: Transcribe? = nil) {
        guard id == turn, phase == .review, studio.isTesting == (testing != nil) else { return }
        guard current(studio, id: id), let model = studio.preferences.transcriptionModel,
            let deadline, .now < deadline
        else { cancel(); return }
        phase = .sending
        let dispatch: Transcribe =
            testing ?? { samples, model, key in
                try await OpenAITranscription().transcribe(samples: samples, model: model, key: key)
            }
        work = Task { [weak self, weak studio] in
            guard let self, let studio, self.current(studio, id: id) else { return }
            do {
                guard let key = try await studio.credentials.get(Self.account, allowReuse: false)
                else { throw UserIssue("Add a separate OpenAI voice key in Voice settings.") }
                try Task.checkCancellation()
                guard self.current(studio, id: id), .now < deadline, let samples = self.pending
                else { throw CancellationError() }
                self.pending = nil
                self.expiry?.cancel()
                let started = ContinuousClock.now
                let text = try await dispatch(samples, model, key)
                try Task.checkCancellation()
                guard self.current(studio, id: id) else { throw CancellationError() }
                let draft = studio.draft.isEmpty ? text : studio.draft + " " + text
                guard !text.isEmpty, draft.unicodeScalars.count <= 4096 else {
                    throw UserIssue("Use a shorter phrase or clear the current draft.")
                }
                let duration = started.duration(to: .now).components
                self.cancel()
                studio.lastVoiceMS =
                    Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
                // Even a transcript such as "approve", "send" or "stop" stays
                // editable. Never feed cloud output to the command interpreter.
                studio.draft = draft
                studio.notify("Review the OpenAI transcript. Press Return to send the instruction.")
            } catch {
                guard self.turn == id else { return }
                self.cancel()
                if !(error is CancellationError) {
                    studio.problem = (error as? UserIssue)?.message ?? "Voice transcription failed."
                }
            }
        }
    }

    func cancel() {
        turn = UUID()
        work?.cancel()
        work = nil
        expiry?.cancel()
        expiry = nil
        deadline = nil
        pending = nil
        scope = nil
        phase = .idle
        seconds = 0
    }

    func disable() {
        cancel()
        enabled = false
    }
}
