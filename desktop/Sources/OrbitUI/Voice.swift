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

    public var microphoneActive: Bool { voice.active }
    public var isSpeaking: Bool { speaker.active }
    public var voicePhase: String { voice.phase.rawValue }

    public func talk() {
        if voice.active {
            voice.finish()
        } else {
            listen(preferences.continuousVoice ? .continuous : .phrase)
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
        let configuration = VoiceConfiguration(
            locale: preferences.speechLocale,
            whisperModel: preferences.useWhisper ? preferences.whisperModel : nil,
            appleNetwork: !preferences.localOnly && appleSpeechNetwork)
        let scope = CommandScope(self)
        voice.start(mode, configuration: configuration) { [weak self] event in
            self?.receiveSpeech(event, mode: mode, initial: scope)
        }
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
            if duration > 0 { lastVoiceMS = duration }
            let command = text.lowercased().trimmingCharacters(
                in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if command == "stop listening" || command == "cancel dictation" {
                cancelVoice()
                return
            }
            if ["stop", "stop all", "emergency stop"].contains(command) {
                _ = controlPhrase(command)
                return
            }
            let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let unchanged = initial == CommandScope(self)
            draft = empty ? text : draft + " " + text
            guard unchanged, empty, confident, preferences.sendDictation,
                canDispatch
            else {
                notify("Review the final transcript and press Return when ready.")
                return
            }
            submit()
            guard mode == .continuous, preferences.continuousVoice, !confirmRemote, !emergency else {
                return
            }
            continuousTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                guard let self, self.draft.isEmpty, !self.emergency, self.review == nil,
                    self.problem == nil, self.preferences.continuousVoice,
                    !self.speaker.active, !self.confirmRemote
                else { return }
                self.listen(.continuous)
            }
        }
    }

    public func cancelVoice() {
        fileVoice?.partial = ""
        fileVoice = nil
        continuousTask?.cancel()
        continuousTask = nil
        voice.cancel()
        speaker.stop()
        voiceTranscript = ""
    }

    func speakCompleted(_ next: Snapshot) {
        guard preferences.speakResponses, !voice.active, !isTesting, !emergency, !next.stopped,
            let id = activeCommand, let agent = next.tasks.first(where: { $0.id == id }),
            agent.state == .completed, snapshot.tasks.first(where: { $0.id == id })?.state != .completed
        else { return }
        speaker.say(agent.summary, locale: preferences.speechLocale, rate: preferences.speechRate)
    }
}

struct VoiceStatus: View {
    @Bindable var studio: Studio
    var body: some View {
        HStack(spacing: 8) {
            Label(studio.voicePhase, systemImage: "mic.fill")
                .font(.callout.weight(.medium)).foregroundStyle(.red)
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
            Button("Cancel") { studio.cancelVoice() }.buttonStyle(.borderless)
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
                "Listen for another phrase after sending",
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
                "Start with the microphone button or hold \(studio.preferences.voiceShortcut.title). Close the command bar or say “Stop listening” to end a session. Partial transcripts never run actions."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                "After you turn on the microphone, Orbit can begin another phrase while the command bar is open. People nearby may be heard."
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
