import OrbitCore
import SwiftUI

/// A download starts only after an explicit click. Changing model never installs weights.
public struct WhisperSettings: View {
    @Binding private var model: String
    @State private var controller = ModelControl()
    @State private var confirmRemoval = false

    public init(model: Binding<String>) { _model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Speech model", selection: $model) {
                ForEach(SpeechModel.all) { item in
                    Text("\(item.title) · \(item.size)").tag(item.id)
                }
            }
            .disabled(controller.downloading)
            if !Whisper.isAvailable {
                Label(
                    WhisperError.missingRuntime.localizedDescription,
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange)
            }
            if let item = try? SpeechModel.lookup(model) {
                modelControls(item)
                Text(
                    "Downloads come from Hugging Face. \(Brand.name) verifies the model and runs speech recognition on this Mac."
                )
                .font(.callout).foregroundStyle(.secondary)
                if let error = controller.error {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                }
            } else {
                Text(WhisperError.unknownModel.localizedDescription).foregroundStyle(.orange)
            }
        }
        .onChange(of: model, initial: true) { _, selected in
            if let item = try? SpeechModel.lookup(selected) { controller.inspect(item) }
        }
        .onDisappear { controller.cancel() }
    }

    @ViewBuilder private func modelControls(_ item: SpeechModel) -> some View {
        if controller.downloading {
            let bytes = ByteCountFormatter.string(fromByteCount: controller.received, countStyle: .file)
            HStack {
                ProgressView(value: Double(controller.received), total: Double(item.bytes))
                    .accessibilityLabel("Downloading \(item.title)")
                Text("\(bytes) of \(item.size)").monospacedDigit().font(.caption)
                Button("Cancel download") { controller.inspect(item) }
            }
        } else {
            switch controller.state {
            case .none:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking local model…").foregroundStyle(.secondary)
                }
            case .missing:
                Button("Download \(item.size)", systemImage: "arrow.down.circle") {
                    controller.download(item)
                }
                .disabled(!Whisper.isAvailable)
            case .damaged, .installed:
                HStack {
                    if controller.state == .installed {
                        Label("Model verified", systemImage: "checkmark.seal")
                    } else {
                        Label("Verification failed", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Button("Remove model…", role: .destructive) { confirmRemoval = true }
                }
                .alert("Remove \(item.title)?", isPresented: $confirmRemoval) {
                    Button("Cancel", role: .cancel) {}
                    Button("Remove", role: .destructive) { controller.remove(item) }
                } message: {
                    Text("You will need to download this model again to use it.")
                }
            }
        }
    }
}

/// Ignore late progress or completion callbacks from a cancelled selection.
@Observable @MainActor final class ModelControl {
    private(set) var state: Installation?
    private(set) var downloading = false
    private(set) var received: Int64 = 0
    private(set) var error: String?
    private let files: ModelFiles
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var selection = UUID()

    init(files: ModelFiles = .local) { self.files = files }

    func cancel() {
        selection = UUID()
        job?.cancel()
        job = nil
        downloading = false
        received = 0
        error = nil
    }

    func inspect(_ model: SpeechModel) {
        cancel()
        state = nil
        job = Task { [weak self, files, selection] in
            let status = await files.status(model)
            guard self?.selection == selection else { return }
            self?.state = status
        }
    }

    func download(_ model: SpeechModel, using transport: any ModelTransport = WeightDownload()) {
        cancel()
        downloading = true
        job = Task { [weak self, files, selection] in
            do {
                try await files.install(model, using: transport) { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.selection == selection, self.downloading else { return }
                        self.received = max(count, self.received)
                    }
                }
                guard self?.selection == selection else { return }
                self?.state = .installed
            } catch {
                guard self?.selection == selection else { return }
                let status = await files.status(model)
                guard self?.selection == selection else { return }
                self?.error = (error as? WhisperError ?? .storage).localizedDescription
                self?.state = status
            }
            guard self?.selection == selection else { return }
            self?.downloading = false
        }
    }

    func remove(_ model: SpeechModel) {
        cancel()
        do {
            try files.remove(model)
            state = .missing
        } catch {
            self.error = WhisperError.storage.localizedDescription
        }
    }
}
