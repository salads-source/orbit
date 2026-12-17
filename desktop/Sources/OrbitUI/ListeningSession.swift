import Foundation
import Observation
import OrbitAudio

/// A visible session owns at most one recognizer turn. A review may last
/// arbitrarily long, so resume on state changes, never a one-shot poll.
@MainActor @Observable final class ListeningSession {
    /// An implicit control such as “pause” can target the active agent or the
    /// selected row. Neither may change under a phrase already in progress.
    private struct Turn: Equatable {
        let command: CommandScope
        let taskID: String?
        let artistPrompt: UUID?
        let sequence: ObjectIdentifier?
        let step: Int?
        let heldScope: String?
        let readyAt: Double?

        func samePrivateTurn(as other: Turn) -> Bool {
            heldScope != nil && heldScope == other.heldScope && readyAt == other.readyAt
                && sequence == nil && other.sequence == nil && taskID == other.taskID
                && artistPrompt == nil && other.artistPrompt == nil
                && command.differsOnlyByForeground(from: other.command)
        }
    }

    private enum Gate {
        case ready(Turn), pause(String), stop
    }

    private(set) var active = false
    private(set) var capturing = false
    private(set) var status = ""
    @ObservationIgnored private var identity = UUID()
    @ObservationIgnored private var utterance:
        (token: UUID, scope: Turn, started: ContinuousClock.Instant)?
    @ObservationIgnored private var rapidEnds = 0
    @ObservationIgnored private var source: (any SpeechRecognizer)?
    @ObservationIgnored private var speaking: (() -> Bool)?
    @ObservationIgnored private var baseline: CommandScope?
    @ObservationIgnored private var network = false
    @ObservationIgnored private var cooldown: Task<Void, Never>?

    func start(
        _ studio: Studio, using source: any SpeechRecognizer, speaking: @escaping () -> Bool
    ) {
        guard studio.canListenBetweenTurns, !studio.cloudVoice.enabled, !studio.emergency,
            studio.fileVoice == nil,
            studio.connection == .online, !studio.damagedPreferences
        else { return }
        guard !studio.music.busy else {
            studio.notify("Wait for the player to respond before turning on the mic.")
            return
        }
        studio.cancelVoice()
        studio.present(.command)
        self.source = source
        self.speaking = speaking
        baseline = CommandScope(studio)
        network = studio.appleSpeechNetwork
        active = true
        watch(studio, identity, immediately: true)
    }

    func stop() {
        identity = UUID()
        rapidEnds = 0
        active = false
        pause("")
        source = nil
        speaking = nil
        baseline = nil
    }

    func pause(_ reason: String) {
        cooldown?.cancel()
        cooldown = nil
        utterance = nil
        if capturing { source?.cancel() }
        capturing = false
        status = reason
    }

    private func gate(_ studio: Studio) -> Gate {
        guard let baseline, studio.connection == .online, !studio.emergency,
            !studio.snapshot.stopped, !studio.damagedPreferences, studio.fileVoice == nil,
            studio.canListenBetweenTurns, !studio.cloudVoice.enabled,
            studio.appleSpeechNetwork == network
        else { return .stop }
        let current = CommandScope(studio)
        guard baseline.session == current.session, baseline.liveID == current.liveID,
            baseline.settings == current.settings,
            baseline.generation == current.generation,
            baseline.revision == current.revision, baseline.labels == current.labels,
            baseline.externalLabels == current.externalLabels, baseline.patterns == current.patterns,
            baseline.credentialRevision == current.credentialRevision
        else { return .stop }
        // Automatic routing keeps the bar's selection intact. An actual change
        // of selection applies even while the microphone is paused for launch.
        guard current.target == baseline.target, current.tab == baseline.tab,
            current.window == baseline.window, current.application == baseline.application,
            current.mode == baseline.mode, current.display == baseline.display,
            current.address == baseline.address
        else { return .stop }
        if studio.live.active
            && ((studio.music.needsReview
                && (!studio.music.needsArtist || !studio.music.artistDraft.isEmpty))
                || studio.liveFileReview
                || !studio.live.choices.isEmpty)
        {
            return .pause("Review the request")
        }
        if studio.localAudio.isPlaying && !studio.localAudio.isMuted {
            return .pause("Listening paused during playback")
        }
        if studio.confirmRemote || studio.pendingRemote != nil {
            return .pause("Review the destination")
        }
        if studio.arrows.review != nil { return .pause("Review arrow controls") }
        if studio.arrows.busy { return .pause("Waiting for the page") }
        if studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil }) {
            return .pause("Review the action")
        }
        if studio.inquiry != nil { return .pause("Review the request") }
        if studio.pickingDisplays { return .pause("Choose displays") }
        if studio.launching { return .pause("Starting task") }
        if speaking?() == true { return .pause("Speaking") }
        if studio.problem != nil { return .pause("Review the issue") }
        if studio.followupUnavailable { return .stop }
        if !studio.draft.isEmpty { return .pause("Send or clear the draft") }
        let run = studio.orderedRun
        var heldScope: String?
        var readyAt: Double?
        if run == nil, current.check.isEmpty, current.followup == nil,
            let task = studio.pinnedAutomaticWorkspace, let scope = studio.activeScopes[task.id],
            task.target.hasPrefix("native:")
                || (task.target == "web" && task.mode == .autonomous
                    && task.preview?["origin"]?.string == scope),
            studio.automaticTasks[task.id] == ContinuationAuthority(current)
        {
            heldScope = scope
            readyAt = task.updatedAt
        }
        return .ready(
            Turn(
                command: current, taskID: studio.commandAgent?.id ?? studio.inspected?.id,
                artistPrompt: studio.music.artistPromptID,
                sequence: run.map(ObjectIdentifier.init), step: run?.index,
                heldScope: heldScope, readyAt: readyAt))
    }

    private func watch(_ studio: Studio, _ id: UUID, immediately: Bool = false) {
        guard active, id == identity else { return }
        let state = withObservationTracking {
            gate(studio)
        } onChange: { [weak self, weak studio] in
            // Observation fires before the write. Read the committed values on
            // the next main-actor turn, then register exactly one new observer.
            Task { @MainActor in
                if let studio { self?.watch(studio, id) }
            }
        }
        update(state, studio, immediately: immediately)
    }

    private func update(_ state: Gate, _ studio: Studio, immediately: Bool = false) {
        guard active else { return }
        switch state {
        case .stop:
            stop()
            studio.voiceTranscript = ""
        case .pause(let reason):
            pause(reason)
            studio.voiceTranscript = ""
        case .ready(let scope):
            // Changes such as a new follow-up or text check invalidate the
            // current phrase even when the user hasn't spoken another word.
            if let utterance, utterance.scope != scope {
                if utterance.scope.samePrivateTurn(as: scope),
                    !studio.voiceTranscript.isEmpty || (studio.voice.active && studio.voice.heardSpeech)
                {
                    return
                }
                pause("")
                studio.voiceTranscript = ""
            }
            guard !capturing, cooldown == nil else { return }
            if immediately {
                capture(studio, scope: scope)
                return
            }
            status = "Preparing next phrase"
            let id = identity
            // Give the previous capture or playback a moment to drain.
            cooldown = Task { [weak self, weak studio] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, let studio, id == self.identity else { return }
                self.cooldown = nil
                self.update(self.gate(studio), studio, immediately: true)
            }
        }
    }

    private func capture(_ studio: Studio, scope: Turn) {
        let token = UUID()
        let reference = SpokenFocus.begin(studio)
        utterance = (token, scope, .now)
        capturing = true
        status = ""
        source?.start(.continuous, configuration: studio.speechConfiguration) {
            [weak self, weak studio] event in
            guard let self, let studio, let turn = self.utterance, turn.token == token else { return }
            let state = self.gate(studio)
            guard case .ready(let current) = state else {
                self.pause("")
                studio.voiceTranscript = ""
                self.update(state, studio)
                return
            }
            if turn.scope != current {
                var accept = false
                if turn.scope.samePrivateTurn(as: current) {
                    switch event {
                    case .partial: accept = true
                    case .final(let text, let confident, _):
                        accept =
                            Studio.speechStop(text) != nil
                            || (confident && studio.addressedAfterSwitch(text, scope: current.command))
                    case .failed:
                        // Surface the device error without transferring
                        // a partial command into the new foreground.
                        studio.voiceTranscript = ""
                        accept = true
                    }
                }
                guard accept else {
                    self.pause("")
                    studio.voiceTranscript = ""
                    self.update(state, studio)
                    return
                }
            }
            switch event {
            case .partial:
                studio.receiveSpeech(event, mode: .continuous, initial: current.command)
                return
            case .failed:
                self.stop()
            case .final(let text, _, _):
                self.utterance = nil
                self.capturing = false
                // Repeated immediate empty finals indicate an unhealthy
                // recognizer. Normal silent turns can renew indefinitely.
                self.rapidEnds =
                    text.isEmpty && turn.started.duration(to: .now) < .seconds(1)
                    ? self.rapidEnds + 1 : 0
                if self.rapidEnds >= 3 {
                    self.stop()
                    studio.voiceTranscript = ""
                    studio.problem =
                        "Speech recognition repeatedly stopped. Check the microphone and restart listening."
                    return
                }
            }
            studio.receiveSpeech(
                event, mode: .continuous, initial: current.command,
                spokenFocus: reference)
            if self.active { self.update(self.gate(studio), studio) }
        }
    }
}
