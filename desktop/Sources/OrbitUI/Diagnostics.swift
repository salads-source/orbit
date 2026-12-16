import OrbitCore
import OrbitIPC
import SwiftUI
import UniformTypeIdentifiers

struct Metrics: View {
    let task: Agent
    private func label(_ key: String) -> String {
        if key.hasPrefix("decision_") { return "Decision · " + label(String(key.dropFirst(9))) }
        switch key {
        case "llm_calls": return "LLM calls"
        case "model_ttft_ms": return "Model time to first token (ms)"
        case "estimated_usd", "estimated_cost_usd": return "Estimated cost (USD)"
        case "deduplicated": return "Duplicate observations dropped"
        case "local_completions": return "Finished with a local check"
        case "privacy_ms": return "Privacy filtering (ms)"
        default:
            let words = key.replacingOccurrences(of: "_ms", with: " (ms)")
                .replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Caption("Local measurements")
            if task.metrics.isEmpty {
                Text("No measurements yet.").foregroundStyle(.secondary)
            }
            ForEach(task.metrics.keys.sorted(), id: \.self) { key in
                HStack {
                    Text(label(key))
                    Spacer()
                    if let metric = task.metrics[key] {
                        Text(metric == .null ? "Unavailable" : metric.formatted)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

struct JournalEntry: Codable, Identifiable {
    let seq: Int
    let taskId: String
    let agentId: String
    let actionId: String
    let timestamp: Double
    let resource: String
    let category: String
    let previousVersion: Int
    let resultingVersion: Int
    let verification: String
    let reversal: String
    let recovery: String
    var id: Int { seq }
}

private struct Journal: Decodable {
    let entries: [JournalEntry]
}

struct Diagnostics: View {
    @Bindable var studio: Studio
    @State private var journal: [JournalEntry] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker("Diagnostics", selection: $studio.diagnosticsTab) {
                    Text("Performance").tag(0)
                    Text("Action journal").tag(1)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 245)
                Spacer()
                IconButton("Reload diagnostics", "arrow.clockwise") { load() }
                Button("Export metrics…", systemImage: "square.and.arrow.up") { export() }
                    .disabled(studio.snapshot.tasks.isEmpty)
            }
            if studio.diagnosticsTab == 0 {
                if let task = studio.inspected {
                    AgentPicker(studio: studio)
                    ScrollView { Metrics(task: task) }
                } else {
                    ContentUnavailableView(
                        "No measurements", systemImage: "waveform.path.ecg",
                        description: Text("Run a task to view local timings."))
                }
            } else if journal.isEmpty {
                ContentUnavailableView(
                    "No recorded actions", systemImage: "list.bullet.rectangle",
                    description: Text("Verified actions and recovery records appear here."))
            } else {
                List(journal) { entry in
                    DisclosureGroup {
                        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 5) {
                            GridRow {
                                Text("Resource"); Text(entry.resource)
                            }
                            GridRow {
                                Text("Task"); Text(entry.taskId)
                            }
                            GridRow {
                                Text("Action"); Text(entry.actionId)
                            }
                            GridRow {
                                Text("Version");
                                Text("\(entry.previousVersion) → \(entry.resultingVersion)")
                            }
                            GridRow {
                                Text("Reversal"); Text(entry.reversal)
                            }
                            GridRow {
                                Text("Recovery"); Text(entry.recovery)
                            }
                        }.textSelection(.enabled).font(.callout).padding(.vertical, 8)
                    } label: {
                        HStack(spacing: 14) {
                            Text("#\(entry.seq)").font(.caption.monospacedDigit()).foregroundStyle(
                                .secondary)
                            Text(entry.category).fontWeight(.medium)
                            Text(entry.verification).font(.caption)
                            Spacer()
                            Text(
                                Date(timeIntervalSince1970: entry.timestamp),
                                format: .dateTime.day().month().hour().minute().second()
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                }.listStyle(.inset)
            }
        }
        .padding(Ink.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { load() }
        .onChange(of: studio.diagnosticsTab) { _, _ in load() }
    }

    private func load() {
        guard studio.connection == .online else { return }
        studio.run {
            let response = try await studio.client.call("journal", Empty(), as: Journal.self)
            journal = response.entries
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-diagnostics.json"
        panel.allowedContentTypes = [.json]
        let metrics = studio.snapshot.tasks.map { task in
            task.metrics.filter { $0.value.double != nil }
        }
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            studio.run {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(metrics).write(to: url, options: [.atomic])
                studio.notify("Saved numeric diagnostics without goals or observations.")
            }
        }
    }
}

struct AgentPicker: View {
    @Bindable var studio: Studio
    var body: some View {
        if let current = studio.inspected {
            Picker("Agent", selection: Binding(get: { current.id }, set: { studio.selected = $0 })) {
                ForEach(studio.snapshot.tasks) { task in
                    Text(task.goal).lineLimit(1).tag(task.id)
                }
            }.frame(maxWidth: 360)
        }
    }
}
