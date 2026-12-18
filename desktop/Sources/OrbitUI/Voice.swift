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

    public var microphoneActive: Bool { voice.active || listening.capturing || cloudVoice.active }
    public var reviewingAudio: Bool { cloudVoice.awaitingSend }
    public var openAIVoiceEnabled: Bool { cloudVoice.enabled }
    public var listeningContinuously: Bool { listening.active }
    public var isSpeaking: Bool { speaker.active }
    public var voicePhase: String {
        if cloudVoice.phase == .review { return "Held on this Mac" }
        if cloudVoice.phase == .sending { return "Transcribing with OpenAI" }
        if listening.active && !listening.capturing { return listening.status }
        return voice.phase.rawValue
    }

    var speechConfiguration: VoiceConfiguration {
        VoiceConfiguration(
            locale: preferences.speechLocale,
            whisperModel: preferences.useWhisper ? preferences.whisperModel : nil,
            appleNetwork: !live.active && !preferences.localOnly && appleSpeechNetwork)
    }

    /// Consent for directions dies with the grant. It cannot enable the
    /// ordinary command path or change future microphone preferences.
    var canListenBetweenTurns: Bool {
        live.active || preferences.continuousVoice
            || (arrows.grant?.directionVoice == true && !speechConfiguration.appleNetwork
                && !cloudVoice.enabled)
    }

    public func toggleContinuousListening() {
        if listening.active {
            cancelVoice()
            return
        }
        guard !isTesting, !cloudVoice.enabled, canListenBetweenTurns else { return }
        listening.start(self, using: voice) { [weak self] in self?.speaker.active == true }
    }

    public func talk() {
        if live.active {
            if listening.active { cancelVoice() } else { live.unmute(self) }
            return
        }
        if listening.active || cloudVoice.awaitingSend {
            cancelVoice()
        } else if voice.active {
            voice.finish()
        } else {
            listen(.phrase)
        }
    }

    public func holdToTalk(_ down: Bool) {
        guard !cloudVoice.awaitingSend else { return }
        if live.active && listening.active { return }
        if down {
            if voice.active && voice.mode == .press { return }
            listen(.press)
        } else if voice.active && voice.mode == .press {
            voice.finish()
        }
    }

    private func listen(_ mode: VoiceMode) {
        guard !isTesting, !emergency, !launching, fileVoice == nil,
            arrows.review == nil, !arrows.busy, !music.busy
        else { return }
        cancelVoice()
        present(.command)
        problem = nil
        if cloudVoice.enabled {
            cloudVoice.record(self, mode: mode)
            return
        }
        let scope = CommandScope(self)
        let reference = SpokenFocus.begin(self)
        voice.start(mode, configuration: speechConfiguration) { [weak self] event in
            self?.receiveSpeech(event, mode: mode, initial: scope, spokenFocus: reference)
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

    private func addressedRequest(_ text: String) -> String? {
        let name = NSRegularExpression.escapedPattern(for: Brand.name)
        let introduction = #"^(?:(?:hey|hi|hello)[!,.\s]+)?"# + name + #"[!,.:?\s]+"#
        guard let prefix = text.range(of: introduction, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        return String(text[prefix.upperBound...])
    }

    /// Do not broaden ambient command detection for the foreground desktop.
    /// A question without a screen reference needs both the spoken name and
    /// a live, specific recipient already shown in the command bar.
    private func addressedFollowupQuestion(_ text: String, initial: CommandScope) -> Bool {
        let ready = initial.target == "automatic" ? initial.readyWorkspace : nil
        guard (try? CommandIntent.parse(text)) == .current else { return false }
        if initial.openedWindow != nil && initial.followup == nil {
            guard initial.openedWindow == live.appWindow.revision, live.appWindow.ready,
                (try? live.appWindow.route(text, in: self)) != nil
            else { return false }
        } else {
            guard let id = initial.followup ?? ready, let task = commandAgent,
                task.id == id, task.canFollowUp, task.confirmation == nil,
                initial.followup != nil || task.awaitingInstruction == true
            else { return false }
        }
        let question = CommandIntent.followupBody(text)
        return question == addressedRequest(text)
            && question.range(
                of: #"^(?:who|which|what|when|where|why|how)\b"#,
                options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A foreground change can outlive a pinned workspace turn. Continue only
    /// a directly addressed question whose subject is the existing recipient.
    func addressedAfterSwitch(_ text: String, scope: CommandScope) -> Bool {
        let value = CommandIntent.followupBody(text).lowercased()
        // Only a single, clearly scoped question can cross a foreground
        // change. A second clause could refer to a different destination.
        return addressedFollowupQuestion(text, initial: scope) && CommandIntent.needsPriorWorkspace(text)
            && value.wholeMatch(of: /[\p{L}\p{N}'’ -]+[.?!]?/) != nil
            && !value.contains(/\b(?:and|then|or|also|next)\b/)
            && value.contains(/\b(?:it|its|they|them|their)\b/)
            && !value.contains(
                /\b(?:this|that|here|screen|app|application|window|tab|browser|desktop|foreground|current|visible|selected|file|folder|click|type|press|open up|submit|send|play|scroll|switch|visit)\b/
            )
    }

    /// These local controls only withdraw authority. They don't depend on
    /// the foreground window and never trigger a model or an action.
    static func speechStop(_ text: String) -> String? {
        guard let local = CommandIntent.control(text),
            ["stop", "stop all", "emergency stop", "stop listening", "cancel dictation"].contains(local)
        else { return nil }
        return local
    }

    func receiveSpeech(
        _ event: VoiceEvent, mode: VoiceMode, initial: CommandScope,
        spokenFocus: SpokenFocus? = nil
    ) {
        guard initial.liveID == live.id else { return }
        switch event {
        case .partial(let text):
            guard initial.arrowTurn == arrows.turn, initial.readerTurn == reader.turn,
                initial.openedWindow == live.appWindow.revision
            else { return }
            voiceTranscript = String(text.prefix(4096))
        case .failed(let message):
            guard initial.arrowTurn == arrows.turn, initial.readerTurn == reader.turn,
                initial.openedWindow == live.appWindow.revision
            else { return }
            if arrows.turn == nil && !voiceTranscript.isEmpty && draft.isEmpty {
                draft = voiceTranscript
            }
            arrows.stop(self)
            voiceTranscript = ""
            problem = message
        case .final(let text, let confident, let duration):
            voiceTranscript = ""
            let spoken = text
            let text =
                live.active
                ? LiveRequest.normalized(text) : text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if duration > 0 { lastVoiceMS = duration }
            let command = text.lowercased().trimmingCharacters(
                in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if live.active
                && ["end live", "stop live", "end live session", "stop listening"].contains(command)
            {
                live.stop(self)
                return
            }
            if let local = Self.speechStop(text) {
                _ = controlPhrase(local)
                return
            }
            guard initial.readerTurn == reader.turn,
                initial.openedWindow == live.appWindow.revision
            else { return }
            if live.active, let prompt = music.artistPromptID {
                if command == "cancel" { music.cancel(); return }
                guard confident, initial == CommandScope(self), draft.isEmpty, canDispatch,
                    let intro = text.range(
                        of: #"^by\s+"#, options: [.regularExpression, .caseInsensitive])
                else { return }
                let artist = String(text[intro.upperBound...]).trimmingCharacters(
                    in: CharacterSet(charactersIn: " .!?"))
                run { [self] in
                    guard music.artistPromptID == prompt, initial == CommandScope(self), live.active
                    else { return }
                    try await music.specifyArtist(artist, studio: self)
                }
                return
            }
            // A late recognition belongs to the turn in which it started.
            // Never reinterpret it as a command to the foreground or a model.
            if initial.arrowTurn != nil || arrows.turn != nil {
                guard arrows.grant != nil, !arrows.busy, initial == CommandScope(self),
                    !speechConfiguration.appleNetwork, !cloudVoice.enabled, draft.isEmpty,
                    mode != .continuous || (canListenBetweenTurns && listening.active)
                else { return }
                if let local = CommandIntent.control(text),
                    ["pause", "pause all", "cancel", "finish workspace", "finish this workspace"]
                        .contains(local)
                {
                    _ = controlPhrase(local)
                    return
                }
                guard DirectArrow.recognizes(spoken) else { return }
                guard confident, preferences.sendDictation else {
                    draft = spoken
                    notify("Check this direction and press Return to send it.")
                    return
                }
                arrows.send(spoken, in: self)
                return
            }
            if inquiry != nil {
                if command == "cancel" {
                    closeInquiry()
                } else {
                    notify("Review or dismiss the proposed steps before dictating.")
                }
                return
            }
            if orderedRun != nil {
                // A sequence has a fixed set of destinations. A second
                // utterance cannot append a destination or approve a review.
                if let local = CommandIntent.control(text),
                    ["pause", "cancel", "pause all"].contains(local)
                        || (["resume", "continue"].contains(local) && confident
                            && preferences.sendDictation && initial == CommandScope(self)
                            && orderedRun?.phase == .paused)
                {
                    _ = controlPhrase(local)
                } else {
                    notify("Only pause, resume or cancel is available during this command.")
                }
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
                if live.active && review { return }
                let liveSite = live.active ? try? LiveRequest.site(text) : nil
                // Preserve the normal imperative gate for side conversations.
                // Only a direct address may introduce an unfamiliar verb.
                var namedGoal = false
                if live.active, target == "automatic", followup == nil,
                    let app = CommandIntent.appGoal(text)
                {
                    let addressed =
                        addressedRequest(spoken.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
                    switch app {
                    case .explicit(let goal):
                        guard CommandIntent.AppGoal.usable(goal) else { return }
                    case .prefixes:
                        guard addressed else { return }
                    }
                    namedGoal = addressed
                }
                let direct =
                    namedGoal || CommandIntent.isVoiceCommand(text)
                    || (live.active
                        && ((DirectArrow.recognizes(text) && readyWorkspace != nil)
                            || text.range(
                                of:
                                    #"^(?:put on|listen to)\b.+\b(?:on|in|using|with) (?:the )?(?:spotify|(?:apple )?music)\b"#,
                                options: [.regularExpression, .caseInsensitive]) != nil
                            || (try? LiveFileIntent.parse(text)) != nil
                            || LocalAudio.recognizes(text)
                            || (reader.visible
                                && PDFCommand.recognizesSpeech(
                                    text, pinned: reader.pinned, spoken: spoken))
                            || (try? DocumentOpeningRequest.parse(text)) != nil
                            || liveSite != nil))
                    // Live removes the spoken name before routing. Check who
                    // was addressed against the original final transcript.
                    || addressedFollowupQuestion(
                        spoken.trimmingCharacters(in: .whitespacesAndNewlines), initial: initial)
                let website: Bool
                if liveSite?.address != nil {
                    website = true
                } else if let chain = try? OrderedCommand.parse(text) {
                    website = chain.steps.contains {
                        if case .website = $0.destination { return true }
                        return false
                    }
                } else if case .website = try? CommandIntent.parse(text) {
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
                (live.active || preferences.sendDictation),
                mode != .continuous || (canListenBetweenTurns && listening.active),
                canDispatch
            else {
                notify("Review the final transcript and press Return when ready.")
                return
            }
            submit(spokenFocus: spokenFocus)
        }
    }

    public func cancelVoice() {
        cloudVoice.cancel()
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
            !agent.summary.isEmpty, agent.confirmation == nil, !agent.isLocalExcerpt,
            agent.state == .completed || agent.awaitingInstruction == true
        else { return nil }
        if let speechAfterLock, speechAfterLock.command != id { return nil }
        // Result selection happens after the independent reads. Never speak
        // an intermediate result or an unselected source into the room.
        if let run = destinations, let index = run.entries.firstIndex(where: { $0.taskID == id }),
            index < run.entries.count - 1 || run.reviewStatus != nil
        {
            return nil
        }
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
        guard !isTesting, !cloudVoice.active, let summary = speechSummary(in: next) else { return }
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
            if studio.cloudVoice.awaitingSend {
                CloudVoiceStatus(studio: studio)
            } else {
                Label(studio.voicePhase, systemImage: paused ? "mic.slash" : "mic.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(paused ? Color.secondary : .red)
            }
            if studio.cloudVoice.phase == .recording {
                Text("OpenAI · Recording locally").font(.caption).foregroundStyle(.secondary)
            }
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
    @State private var cloudSetup = false
    private enum Source { case apple, whisper, openAI }

    private var source: Binding<Source> {
        Binding(
            get: {
                if studio.cloudVoice.enabled { return .openAI }
                return studio.preferences.useWhisper ? .whisper : .apple
            },
            set: { choice in
                studio.cancelVoice()
                if choice == .openAI {
                    cloudSetup = true
                } else {
                    studio.cloudVoice.disable()
                    studio.appleSpeechNetwork = false
                    studio.preferences.useWhisper = choice == .whisper
                }
            })
    }
    private static let available = SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted()
    private var phraseHint: String {
        let key = studio.preferences.voiceShortcut
        return key == .disabled ? "Click the microphone" : "Click the microphone or hold \(key.title)"
    }
    private var locales: [String] {
        Array(Set(Self.available + [studio.preferences.speechLocale])).sorted()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Picker("Recognition", selection: source) {
                Text("Apple Speech").tag(Source.apple)
                Text("Whisper.cpp").tag(Source.whisper)
                Text("OpenAI").tag(Source.openAI)
            }.pickerStyle(.segmented)
            if studio.cloudVoice.enabled {
                LabeledContent(
                    "OpenAI transcription", value: studio.preferences.transcriptionModel ?? "")
                Text(
                    "This session only. \(phraseHint) for up to \(OpenAITranscription.maxSeconds) seconds. Choose whether to send each recording to OpenAI, then check the transcript and press Return. Continuous listening and automatic sending are off."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Edit model or voice key…") {
                    studio.cancelVoice()
                    cloudSetup = true
                }
            } else if studio.preferences.useWhisper {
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
            if !studio.cloudVoice.enabled {
                Divider()
                Toggle(
                    "Send confident final transcripts automatically",
                    isOn: $studio.preferences.sendDictation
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
                    "\(phraseHint) for one phrase. Use the waveform button for continuous listening. Say “Stop listening” or close the bar to end a session. Partial transcripts never run actions."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if studio.preferences.useWhisper && studio.preferences.continuousVoice {
                    Text(
                        "During continuous listening, review website addresses transcribed by Whisper and press Return to send."
                    )
                    .font(.callout).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                }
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
                }.disabled(studio.isTesting || studio.microphoneActive || studio.emergency)
            }
            if let ms = studio.lastVoiceMS {
                LabeledContent("Last finalisation delay", value: "\(Int(ms.rounded())) ms")
            }
        }
        .sheet(isPresented: $cloudSetup) {
            CloudVoiceSetup(studio: studio)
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
            Button("Allow for this session") {
                guard !studio.emergency, !studio.preferences.localOnly,
                    !studio.preferences.useWhisper, !studio.cloudVoice.enabled
                else { return }
                studio.appleSpeechNetwork = true
            }
        } message: {
            Text(
                "Apple Speech may send microphone audio to Apple servers, including nearby voices during continuous listening. Orbit cannot filter this audio. Turn this off at any time in Voice settings."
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
