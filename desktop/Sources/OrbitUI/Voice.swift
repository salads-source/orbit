import OrbitAudio
import OrbitCore
import OrbitWhisper
import Speech
import SwiftUI

extension Studio {
    /// Drives the same path as the speech recognizer, without access to audio devices.
    public func testTranscript(_ text: String, final: Bool) {
        guard isTesting else { return }
        receiveSpeech(
            final ? .final(text, confident: true, latencyMs: 0) : .partial(text),
            mode: .phrase, initial: CommandScope(self))
    }

    public var microphoneActive: Bool { voice.active || listening.capturing }
    public var listeningContinuously: Bool { listening.active }
    public var isSpeaking: Bool { speaker.active }
    public var voicePhase: String {
        if listening.active && !listening.capturing { return listening.status }
        return voice.phase.rawValue
    }

    var speechConfiguration: VoiceConfiguration {
        VoiceConfiguration(
            locale: preferences.speechLocale,
            whisperModel: preferences.useWhisper ? preferences.whisperModel : nil,
            appleNetwork: !preferences.localOnly && appleSpeechNetwork)
    }

    public func toggleContinuousListening() {
        if listening.active {
            cancelVoice()
            return
        }
        guard !isTesting, preferences.continuousVoice else { return }
        listening.start(self, using: voice) { [weak self] in self?.speaker.active == true }
    }

    public func talk() {
        if listening.active {
            cancelVoice()
        } else if voice.active {
            voice.finish()
        } else {
            listen(.phrase)
        }
    }

    public func holdToTalk(_ down: Bool) {
        if down {
            if voice.active && voice.mode == .press { return }
            listen(.press)
        } else if voice.active && voice.mode == .press {
            voice.finish()
        }
    }

    private func listen(_ mode: VoiceMode) {
        guard !isTesting, !emergency, !launching, fileVoice == nil else { return }
        cancelVoice()
        present(.command)
        problem = nil
        let scope = CommandScope(self)
        voice.start(mode, configuration: speechConfiguration) { [weak self] event in
            self?.receiveSpeech(event, mode: mode, initial: scope)
        }
    }

    /// A spoken acknowledgment isn't an instruction or a permission grant.
    /// Keep it in the bar for editing even if no approval sheet is open.
    private static func needsTranscriptReview(_ command: String) -> Bool {
        let words = command.split { $0.isWhitespace || $0.isPunctuation }
            .filter { $0 != "please" }
        guard let first = words.first, command.contains(where: { $0.isLetter || $0.isNumber })
        else { return true }
        if words.count <= 4,
            [
                "yes", "yeah", "yep", "no", "nope", "ok", "okay", "sure", "allow", "approve",
                "confirm", "accept", "deny", "decline", "proceed",
            ].contains(first)
        {
            return true
        }
        return [
            "always allow", "i agree", "go ahead", "do it", "do that", "send it", "run it",
        ].contains(words.joined(separator: " "))
    }

    func receiveSpeech(_ event: VoiceEvent, mode: VoiceMode, initial: CommandScope) {
        switch event {
        case .partial(let text):
            voiceTranscript = String(text.prefix(4096))
        case .failed(let message):
            if !voiceTranscript.isEmpty && draft.isEmpty { draft = voiceTranscript }
            voiceTranscript = ""
            problem = message
        case .final(let text, let confident, let duration):
            voiceTranscript = ""
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if duration > 0 { lastVoiceMS = duration }
            let command = text.lowercased().trimmingCharacters(
                in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if let local = CommandIntent.control(text),
                ["stop", "stop all", "emergency stop", "stop listening", "cancel dictation"].contains(
                    local)
            {
                _ = controlPhrase(local)
                return
            }
            guard !confirmRemote, pendingRemote == nil,
                !snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil })
            else {
                notify("Review the request on screen. Voice can’t grant permission.")
                return
            }
            var review = Self.needsTranscriptReview(command)
            if mode == .continuous {
                let direct = CommandIntent.isVoiceCommand(text)
                let website: Bool
                if case .website = try? CommandIntent.parse(text) {
                    website = true
                } else {
                    website = false
                }
                // The same gate applies on pinned targets. Never append a
                // side conversation to a future model request.
                guard command.contains(where: { $0.isLetter || $0.isNumber }),
                    direct || review || website
                else { return }
                // Whisper's voice detector is evidence of sound, not of a
                // correctly transcribed address. Keep the destination editable.
                review = review || !direct || (website && preferences.useWhisper)
            }
            let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let unchanged = initial == CommandScope(self)
            draft = empty ? text : draft + " " + text
            guard unchanged, empty, confident, !review,
                preferences.sendDictation,
                mode != .continuous || (preferences.continuousVoice && listening.active),
                canDispatch
            else {
                notify("Review the final transcript and press Return when ready.")
                return
            }
            submit()
        }
    }

    public func cancelVoice() {
        fileVoice?.partial = ""
        fileVoice = nil
        listening.stop()
        voice.cancel()
        speaker.stop()
        voiceTranscript = ""
    }

    /// A Ready turn is already verified. Deliver its answer while the user
    /// can continue rather than replaying it when the idle browser closes.
    func speechSummary(in next: Snapshot) -> String? {
        guard preferences.speakResponses, !emergency, !next.stopped,
            let id = activeCommand, let agent = next.tasks.first(where: { $0.id == id }),
            !agent.summary.isEmpty, agent.confirmation == nil,
            agent.state == .completed || agent.awaitingInstruction == true
        else { return nil }
        if let prior = commandAgent {
            if prior.state == .completed { return nil }
            if prior.awaitingInstruction == true,
                agent.state == .completed || prior.updatedAt == agent.updatedAt
            {
                return nil
            }
        }
        return agent.summary
    }

    func speakCompleted(_ next: Snapshot) {
        guard !isTesting, let summary = speechSummary(in: next) else { return }
        if listening.active {
            // Give a person already speaking priority over a generated reply.
            guard
                !voice.active
                    || (!voice.heardSpeech && voiceTranscript.isEmpty && voice.phase != .transcribing)
            else { return }
            listening.pause("Speaking")
        } else if voice.active {
            return
        }
        speaker.say(summary, locale: preferences.speechLocale, rate: preferences.speechRate)
    }
}

struct VoiceStatus: View {
    @Bindable var studio: Studio
    var body: some View {
        HStack(spacing: 8) {
            let paused = studio.listeningContinuously && !studio.microphoneActive
            Label(studio.voicePhase, systemImage: paused ? "mic.slash" : "mic.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(paused ? Color.secondary : .red)
            if studio.listeningContinuously {
                Text("Continuous").font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            if studio.voice.network {
                Text("Apple network").font(.caption).foregroundStyle(.orange)
            }
            if studio.voice.phase == .listening {
                HStack(alignment: .center, spacing: 2) {
                    ForEach(studio.voice.levels.indices, id: \.self) { index in
                        Capsule().fill(Ink.accent)
                            .frame(width: 2, height: 2 + CGFloat(studio.voice.levels[index]) * 19)
                    }
                }.frame(height: 22).accessibilityHidden(true)
            }
            Text(studio.voiceTranscript).lineLimit(1).truncationMode(.head)
                .font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button(studio.listeningContinuously ? "Stop listening" : "Cancel") {
                studio.cancelVoice()
            }.buttonStyle(.borderless).fixedSize()
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(height: 36)
        .background(Ink.fill, in: RoundedRectangle(cornerRadius: 9))
    }
}

struct VoiceSettings: View {
    @Bindable var studio: Studio
    @State private var continuousConsent = false
    @State private var appleConsent = false
    private static let available = SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted()
    private var locales: [String] {
        Array(Set(Self.available + [studio.preferences.speechLocale])).sorted()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Picker("Recognition", selection: $studio.preferences.useWhisper) {
                Text("Apple Speech").tag(false)
                Text("Whisper.cpp").tag(true)
            }.pickerStyle(.segmented)
            if studio.preferences.useWhisper {
                WhisperSettings(model: $studio.preferences.whisperModel)
            } else {
                Picker("Language", selection: $studio.preferences.speechLocale) {
                    ForEach(locales, id: \.self) { id in
                        Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                    }
                }
                Toggle(
                    "Allow Apple network recognition for this session",
                    isOn: Binding(
                        get: { studio.appleSpeechNetwork },
                        set: {
                            if $0 {
                                appleConsent = true
                            } else {
                                studio.cancelVoice(); studio.appleSpeechNetwork = false
                            }
                        })
                )
                .disabled(studio.preferences.localOnly)
                Text(
                    studio.preferences.localOnly
                        ? "Only on-device recognition is allowed. Language support depends on macOS. Network recognition is unavailable in local-only mode."
                        : "Apple uses on-device recognition unless you explicitly allow network processing. This consent is separate from your model provider."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle(
                "Send confident final transcripts automatically", isOn: $studio.preferences.sendDictation
            )
            Toggle(
                "Allow continuous listening",
                isOn: Binding(
                    get: { studio.preferences.continuousVoice },
                    set: {
                        if $0 {
                            continuousConsent = true
                        } else {
                            studio.cancelVoice(); studio.preferences.continuousVoice = false
                        }
                    }))
            Text(
                "Click the microphone or hold \(studio.preferences.voiceShortcut.title) for one phrase. Use the waveform button for continuous listening. Say “Stop listening” or close the bar to end a session. Partial transcripts never run actions."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if studio.preferences.useWhisper && studio.preferences.continuousVoice {
                Text(
                    "During continuous listening, review website addresses transcribed by Whisper and press Return to send."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("Change shortcuts…") { studio.settings(.shortcuts) }
            Divider()
            Toggle("Speak completed task summaries", isOn: $studio.preferences.speakResponses)
            HStack {
                Slider(value: $studio.preferences.speechRate, in: 0.3...0.62) { Text("Speech rate") }
                Button(studio.speaker.active ? "Interrupt" : "Test voice") {
                    if studio.speaker.active {
                        studio.speaker.stop()
                    } else {
                        studio.speaker.say(
                            "Orbit is ready.", locale: studio.preferences.speechLocale,
                            rate: studio.preferences.speechRate)
                    }
                }.disabled(studio.isTesting || studio.voice.active || studio.emergency)
            }
            if let ms = studio.lastVoiceMS {
                LabeledContent("Last finalisation delay", value: "\(Int(ms.rounded())) ms")
            }
        }
        .alert("Keep listening between phrases?", isPresented: $continuousConsent) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { studio.preferences.continuousVoice = true }
        } message: {
            Text(
                "Start a session with the waveform button. Orbit can hear nearby people, and clear commands can start tasks if automatic sending is on. Listening pauses for approvals and spoken replies. Click Stop listening or close the bar to end the session."
            )
        }
        .alert("Allow Apple to receive microphone audio?", isPresented: $appleConsent) {
            Button("Cancel", role: .cancel) {}
            Button("Allow for this session") { studio.appleSpeechNetwork = true }
        } message: {
            Text(
                "Apple Speech may send your voice to Apple servers for transcription. Orbit cannot remove personal details from raw speech. You can turn this off at any time."
            )
        }
        .onChange(of: studio.preferences.whisperModel) { _, _ in studio.cancelVoice() }
        .onChange(of: studio.preferences.speechLocale) { _, _ in studio.cancelVoice() }
        .onChange(of: studio.preferences.useWhisper) { _, _ in
            studio.cancelVoice()
            studio.appleSpeechNetwork = false
        }
    }
}
