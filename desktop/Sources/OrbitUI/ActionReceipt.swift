import AppKit
import OrbitCore
import UniformTypeIdentifiers

/// An explicit, bounded export. Only the engine's closed enums and the
/// review bit leave this view. In particular, a configured provider is
/// neither evidence of a planner call nor a source for an unattributed row.
struct ActionReceipt: Encodable, Sendable {
    let formatVersion = 1
    let scope = "recent_checked_actions"
    let limit = 40
    let steps: [RecordedStep]

    init?(_ task: Agent) {
        guard let recorded = task.decisions, !recorded.isEmpty else { return nil }
        steps = Array(recorded.suffix(limit))
    }

    var summary: String {
        var order = [DecisionSource]()
        var counts = [DecisionSource: Int]()
        for step in steps {
            if counts[step.proposedBy] == nil { order.append(step.proposedBy) }
            counts[step.proposedBy, default: 0] += 1
        }
        return order.map { "\($0.title) × \(counts[$0, default: 0])" }.joined(separator: "  ·  ")
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(self)
    }

    @MainActor func save(in studio: Studio) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-action-sources.json"
        panel.allowedContentTypes = [.json]
        panel.message =
            "Save up to 40 recent actions with sources, review flags and outcomes. Goals, targets and observed content are omitted."
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            studio.run {
                try await Task.detached(priority: .utility) {
                    try self.data().write(to: url, options: .atomic)
                }.value
                studio.notify("Saved action sources without goals, targets or observations.")
            }
        }
    }
}

extension Agent {
    /// History can also contain workflow and sharing notices. Associate a
    /// source with an event only when both bounded lists match in full.
    var activityRows: [ActivityRow] {
        let records = decisions ?? []
        let aligned =
            history.count == records.count
            && zip(history, records).allSatisfy {
                event, step in
                let prefix = "\(step.verb.rawValue) · \(step.outcome.rawValue)"
                return event == prefix || event.hasPrefix(prefix + " · ")
            }
        return history.enumerated().map { index, event in
            ActivityRow(
                id: index, event: event,
                source: aligned ? records[index].proposedBy : nil)
        }
    }

    var inspectorProvider: String {
        if directScroll != nil || isLocalExcerpt { return "Local command" }
        if livePreview == true { return "Local preview" }
        if cueWorkspace == true && provider == "mock" { return "Local direction tracking" }
        let name = ProviderKind(rawValue: provider)?.title ?? "Unknown provider"
        return "Configured · \(name)"
    }
}

struct ActivityRow: Identifiable {
    let id: Int
    let event: String
    let source: DecisionSource?
}
