import OrbitCore
import OrbitIPC
import SwiftUI

struct PlayWorkflow: Encodable, Sendable {
    let workflowId: String
    var request: Start
    let arguments: [String: String]
    var startAt: Double?
    var whenVisible: String?
    private(set) var repair = false

    mutating func withRecovery(_ instruction: String, using provider: ProviderKind) throws {
        let goal = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request.mode == .background || request.mode == .autonomous,
            provider == .apple || provider == .mock,
            (1...4096).contains(goal.unicodeScalars.count)
        else { throw UserIssue("Choose a local planner and enter a recovery instruction.") }
        request.provider = try Profile().configuration(provider, key: nil, localOnly: true)
        request.decision = nil
        request.policy.shareImage = false
        request.goal = goal
        repair = true
    }
}

@MainActor extension Studio {
    func playWorkflow(_ playback: PlayWorkflow, scope: String) async throws -> WorkflowID {
        guard canDispatch else { throw CancellationError() }
        launching = true
        defer { launching = false }
        let revision = policyRevision
        let cancel = cancellationGeneration
        let result = try await client.call("play_workflow", playback, as: WorkflowID.self)
        guard cancel == cancellationGeneration, revision == policyRevision, !emergency else {
            try? await client.control(.revoke, id: result.id)
            throw CancellationError()
        }
        registerWorkspace(result.id, scope: scope, request: playback.request)
        return result
    }
}

struct WorkflowRecovery: View {
    @Binding var enabled: Bool
    @Binding var provider: ProviderKind
    @Binding var instruction: String

    var body: some View {
        Toggle("Replan if the first step no longer matches", isOn: $enabled)
        if enabled {
            Picker("Local planner", selection: $provider) {
                Text(ProviderKind.mock.title).tag(ProviderKind.mock)
                Text(ProviderKind.apple.title).tag(ProviderKind.apple)
                    .disabled(OnDeviceModel.unavailable != nil)
            }
            TextField("Recovery instruction", text: $instruction, axis: .vertical)
                .lineLimit(1...4)
                .accessibilityHint("State the full goal, including any new values.")
            Text(
                "Include the values to use. Only this instruction and filtered text go to the local planner. A change after any completed step pauses the run. Preview skips recovery."
            ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let reason = OnDeviceModel.unavailable {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
