import OrbitAudio
import OrbitCore
import SwiftUI

struct CloudVoiceStatus: View {
    @Bindable var studio: Studio

    var body: some View {
        if studio.cloudVoice.phase == .review {
            let id = studio.cloudVoice.turn
            let model = studio.preferences.transcriptionModel ?? ""
            Label("\(studio.cloudVoice.seconds, specifier: "%.1f") s on Mac", systemImage: "waveform")
                .font(.callout.weight(.medium)).fixedSize()
            Text(model).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text("Charges may apply").font(.caption).foregroundStyle(.secondary).fixedSize()
            Button("Send audio to OpenAI") { studio.cloudVoice.send(studio, id: id) }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .fixedSize().disabled(!studio.canDispatch)
                .help("Send this unfiltered recording to \(OpenAITranscription.endpoint) using \(model)")
        } else {
            Label("Transcribing with OpenAI", systemImage: "waveform")
                .font(.callout.weight(.medium))
            Text("Cancel can’t recall sent audio").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct CloudVoiceSetup: View {
    @Bindable var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @State private var model = ""
    @State private var key = ""
    @State private var message: String?
    @State private var removing = false
    @State private var working = false
    private var unavailable: Bool {
        studio.credentials.changing || studio.isTesting || studio.emergency
            || studio.preferences.localOnly || working
    }
    private var modelID: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("OpenAI transcription", systemImage: "waveform")
                .font(.title2.weight(.semibold))
            Text(
                "Record one phrase at a time. Unsent clips expire after one minute. “Send audio to OpenAI” uploads the recording, including any personal details or voices nearby. OpenAI may charge for each request."
            )
            .fixedSize(horizontal: false, vertical: true)
            Text(OpenAITranscription.endpoint).font(.callout.monospaced())
                .foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Text("Model ID")
                TextField("Transcription model ID", text: $model)
                    .textFieldStyle(.roundedBorder)
                Menu("Examples") {
                    ForEach(
                        ["gpt-transcribe", "gpt-4o-mini-transcribe", "gpt-4o-transcribe", "whisper-1"],
                        id: \.self
                    ) { name in
                        Button(name) { model = name }
                    }
                }.fixedSize()
            }
            if !OpenAITranscription.validModel(modelID) {
                Text("Enter a model ID such as gpt-transcribe. Do not paste a key here.")
                    .font(.callout).foregroundStyle(.orange)
            }
            Divider()
            Text("Separate voice key").fontWeight(.semibold)
            HStack {
                SecureField("OpenAI API key", text: $key).textFieldStyle(.roundedBorder)
                Button("Save key") {
                    updateKey(key.trimmingCharacters(in: .whitespacesAndNewlines))
                }.disabled(unavailable || key.isEmpty)
                Button("Remove…", role: .destructive) { removing = true }
                    .disabled(studio.credentials.changing || studio.isTesting || working)
            }
            if let message {
                Text(message).foregroundStyle(.secondary).font(.callout)
            }
            Text(
                "Saved in Keychain separately from your planner. Leave the key blank if it’s already saved. You’ll review every transcript before starting a task."
            ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if studio.preferences.localOnly {
                Label(
                    "Local-only mode blocks OpenAI. To allow this option, change Privacy settings.",
                    systemImage: "lock.fill"
                )
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if studio.preferences.localOnly {
                    Button("Open Privacy") {
                        dismiss()
                        studio.settings(.privacy)
                    }
                } else {
                    Button("Use OpenAI this session") {
                        guard !unavailable, key.isEmpty else { return }
                        studio.cloudVoice.enable(studio, model: modelID)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(unavailable || !key.isEmpty || !OpenAITranscription.validModel(modelID))
                }
            }
        }
        .padding(22).frame(width: 472)
        .onAppear { model = studio.preferences.transcriptionModel ?? "gpt-transcribe" }
        .onDisappear { key = "" }
        .onChange(of: studio.credentials.revision) { _, _ in key = "" }
        .onChange(of: studio.preferences.localOnly) { _, value in if value { dismiss() } }
        .alert("Remove the OpenAI voice key?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove key", role: .destructive) { updateKey(nil) }
        } message: {
            Text("This ends OpenAI dictation and leaves your planner credentials unchanged.")
        }
    }

    private func updateKey(_ value: String?) {
        guard !studio.isTesting, !working else { return }
        key = ""
        message = nil
        working = true
        studio.cancelVoice()
        studio.cloudVoice.disable()
        let revision = studio.credentials.revision
        Task {
            defer { working = false }
            guard revision == studio.credentials.revision else { return }
            do {
                if let value {
                    try await studio.credentials.save(value, account: CloudVoiceSession.account)
                    message = "Voice key saved in Keychain."
                } else {
                    try await studio.credentials.remove(account: CloudVoiceSession.account)
                    message = "Voice key removed."
                }
            } catch {
                message = (error as? UserIssue)?.message ?? "Keychain could not update the voice key."
            }
        }
    }
}
