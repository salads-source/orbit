import OrbitAudio
import OrbitCore
import SwiftUI

/// The shared microphone is routed to a single, short-lived local editor.
/// Partial and final results never enter a planner draft or trigger a review.
@MainActor @Observable final class FileCommandDraft {
    var line = ""
    var partial = ""
    var message = ""

    func clear() {
        line = ""
        partial = ""
        message = ""
    }
}

@MainActor extension Studio {
    var fileSpeechConfiguration: VoiceConfiguration {
        VoiceConfiguration(
            locale: preferences.speechLocale,
            whisperModel: preferences.useWhisper ? preferences.whisperModel : nil, appleNetwork: false)
    }

    func dictateFileCommand(_ field: FileCommandDraft) {
        guard !isTesting, canDispatch, !preferences.readOnly, !voice.active, field.line.isEmpty else {
            return
        }
        cancelVoice()
        fileVoice = field
        field.clear()
        voice.start(.phrase, configuration: fileSpeechConfiguration) { [weak self, weak field] event in
            guard let field else { return }
            self?.receiveFileSpeech(event, field: field)
        }
    }

    func receiveFileSpeech(_ event: VoiceEvent, field: FileCommandDraft) {
        guard fileVoice === field else { return }
        guard !emergency, !preferences.readOnly, connection == .online else {
            cancelVoice()
            return
        }
        switch event {
        case .partial(let words): field.partial = String(words.prefix(1024))
        case .failed(let message):
            field.partial = ""
            field.message = message
            fileVoice = nil
        case .final(let words, _, let latency):
            fileVoice = nil
            field.partial = ""
            if latency > 0 { lastVoiceMS = latency }
            let phrase = words.lowercased().trimmingCharacters(
                in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if ["stop", "stop all", "emergency stop"].contains(phrase) {
                _ = controlPhrase(phrase)
                return
            }
            guard !["cancel", "stop listening", "cancel dictation"].contains(phrase),
                field.line.isEmpty
            else { return }
            guard words.utf8.count <= 8192 else {
                field.message = "Use a shorter instruction or enter the file details below."
                return
            }
            field.line = words
            field.message = "Check names, punctuation and text before filling the fields."
        }
    }
}

struct FileCommandEditor: View {
    @Bindable var studio: Studio
    let blocked: Bool
    let fill: (FileInstruction) -> Void
    @State private var field = FileCommandDraft()

    private var recording: Bool { studio.fileVoice === field }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Move notes.txt to Archive/notes.txt", text: $field.line)
                    .accessibilityLabel("Local file instruction")
                    .onSubmit { populate() }
                    .disabled(blocked || recording)
                if recording {
                    Label(studio.voicePhase, systemImage: "mic.fill").foregroundStyle(.red)
                    IconButton("Finish local dictation", "stop.circle") { studio.voice.finish() }
                    IconButton("Cancel local dictation", "xmark") { studio.cancelVoice() }
                } else {
                    IconButton("Dictate file instruction on this Mac", "mic.fill") {
                        studio.dictateFileCommand(field)
                    }.disabled(
                        blocked || studio.microphoneActive || studio.isTesting || !field.line.isEmpty)
                }
                Button("Fill fields") { populate() }.disabled(blocked || recording || field.line.isEmpty)
            }
            if !field.partial.isEmpty {
                Text(field.partial).lineLimit(2).foregroundStyle(.secondary)
            }
            if !field.message.isEmpty {
                Text(field.message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Local instructions and examples") {
                Text(
                    """
                    Move notes.txt to Archive/notes.txt
                    Rename "First draft.txt" to "Final draft.txt"
                    Create notes.txt with text Meeting at noon
                    Replace notes.txt with text Meeting at one
                    Trash old.txt

                    Dictation stays on this Mac. Fill fields replaces the draft below. Review and confirm each change separately.
                    """
                )
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }.font(.callout)
        }
        .onChange(of: studio.emergency) { _, stopped in if stopped { clear() } }
        .onChange(of: studio.preferences.readOnly) { _, readOnly in if readOnly { clear() } }
        .onChange(of: studio.connection) { _, state in if state != .online { clear() } }
        .onDisappear { clear() }
    }

    private func clear() {
        if recording { studio.cancelVoice() }
        field.clear()
    }

    private func populate() {
        guard !blocked, !recording, !field.line.isEmpty else { return }
        do {
            fill(try FileInstruction(field.line))
            field.clear()
        } catch {
            field.message = error.localizedDescription
        }
    }
}
