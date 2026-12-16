import AppKit
import OrbitCore
import OrbitIPC
import SwiftUI

struct RecordedBrowserSteps: Codable, Sendable {
    struct Step: Codable, Sendable {
        let action, id, role: String
        let bounds: OrbitCore.Rect
        let parameter: String?
    }
    let version: Int
    let origin: String
    var steps: [Step]

    nonisolated static func load(_ file: URL) throws -> Self {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 65_537), data.count <= 65_536 else {
            throw UserIssue("Choose a recording smaller than 64 KiB.")
        }
        let recipe = try JSONDecoder().decode(Self.self, from: data)
        guard recipe.version == 1, (1...32).contains(recipe.steps.count),
            recipe.steps.allSatisfy({ ["type", "select", "click"].contains($0.action) })
        else {
            throw UserIssue("This recording format is unsupported.")
        }
        return recipe
    }
}
struct WorkflowList: Decodable, Sendable {
    struct Workflow: Identifiable, Decodable, Sendable {
        let id, name, origin: String
        let revision: Int
        let steps, parameters: [String]
    }
    let workflows: [Workflow]
}

struct SaveWorkflow: Encodable, Sendable {
    let name: String
    let taskId: String?
    let recording: RecordedBrowserSteps?
}
struct WorkflowID: Decodable, Sendable { let id: String }
private struct LearnRequest: Encodable, Sendable { let bindingId: String; let policy: Policy }
struct WorkflowPane: View {
    @Bindable var studio: Studio
    @State private var workflows: [WorkflowList.Workflow] = []
    @State private var workflowID = ""
    @State private var chosen = ""
    @State private var label = ""
    @State private var tabID = ""
    @State private var arguments: [String: String] = [:]
    @State private var imported: RecordedBrowserSteps?
    @State private var address = ""
    @State private var target = ""
    @State private var confirmLearn = false
    @State private var submitting = false
    @State private var scheduled = false
    @State private var start = Date().addingTimeInterval(120)
    @State private var requiredText = ""
    @State private var completionText = ""
    @State private var recover = false
    @State private var instruction = ""
    @State private var planner = ProviderKind.mock
    private var active: WorkflowList.Workflow? { workflows.first { $0.id == workflowID } }
    private var matching: [TabBinding] {
        studio.snapshot.bindings.filter { $0.origin == active?.origin }
    }
    private var demo: Bool { active?.origin == "https://demo.orbit.invalid" }
    var body: some View {
        HStack(alignment: .top) {
            SectionTitle(
                title: "Saved workflows", icon: "point.3.connected.trianglepath.dotted",
                detail:
                    "Replay verified browser steps locally. Each run checks the site, controls and permissions again."
            )
            Spacer()
            IconButton("Refresh library", "arrow.clockwise") { refresh() }
        }
        if workflows.isEmpty {
            Label(
                "Run the offline search or import a demonstration to get started.", systemImage: "tray"
            )
            .font(.callout).foregroundStyle(.secondary)
        } else {
            Picker("Workflow", selection: $workflowID) {
                Text("Choose a workflow").tag("")
                ForEach(workflows) { w in Text("\(w.name) · v\(w.revision)").tag(w.id) }
            }
            .onChange(of: workflowID) { _, _ in
                arguments = [:]
                scheduled = false
                requiredText = ""
                completionText = ""
                recover = false
                instruction = ""
                target = demo ? "demo" : ""
                address = active?.origin ?? ""
            }
            if let active { playback(active) }
        }
        Divider()
        SectionTitle(
            title: "Save a workflow", icon: "square.and.arrow.down",
            detail:
                "Choose a completed run with stable controls. Using the same name creates another version. Orbit saves control references and asks for new field values each time."
        )
        if let recording = imported {
            review(recording)
        } else {
            Picker("Completed run", selection: $chosen) {
                Text("Choose an agent").tag("")
                ForEach(studio.snapshot.tasks.filter { $0.reusable == true }) { task in
                    Text("\(task.goal.prefix(40)) · \(task.id.prefix(6))").tag(task.id)
                }
            }
        }
        HStack {
            TextField("Workflow name", text: $label)
            Button("Save version") { save() }
                .disabled(
                    !studio.canDispatch || submitting || label.isEmpty
                        || (imported?.steps.isEmpty ?? chosen.isEmpty))
        }
        Divider()
        SectionTitle(
            title: "Learn from a demonstration", icon: "hand.point.up.left",
            detail:
                "Allow one idle tab for five minutes. Start and stop the recording in Chrome, review the steps and export its JSON. Inputs become parameters. Protected controls are excluded."
        )
        HStack {
            Picker("Assigned tab", selection: $tabID) {
                Text("Choose an idle tab").tag("")
                ForEach(studio.snapshot.bindings) { tab in
                    Text("\(tab.origin) · \(tab.tabId)").tag(tab.id)
                }
            }
            Button("Allow…") { confirmLearn = true }
                .disabled(!studio.canDispatch || tabID.isEmpty || !studio.customPatterns.isEmpty)
            Button("Import JSON…") { loadRecording() }.disabled(studio.isTesting)
        }
        .alert("Allow demonstration recording?", isPresented: $confirmLearn) {
            Button("Cancel", role: .cancel) {}
            Button("Allow once") { authorize() }
        } message: {
            Text(
                "This enables the recording button only for the selected tab. The extension can record control references for up to three minutes after you start. Release the tab to revoke access."
            )
        }
        if !studio.customPatterns.isEmpty {
            Text("Recording is unavailable with custom redaction patterns.").font(.callout)
                .foregroundStyle(.secondary)
        }
        Color.clear.frame(height: 0).onAppear { refresh() }
            .onChange(of: studio.connection) { _, _ in refresh() }
            .onDisappear {
                arguments = [:]; requiredText = ""; completionText = ""
                recover = false; instruction = ""
            }
    }

    @ViewBuilder private func playback(_ w: WorkflowList.Workflow) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                w.steps.map { $0.replacingOccurrences(of: "_", with: " ").capitalized }.joined(
                    separator: "  →  ")
            )
            .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if demo {
                Label("Offline demo · New isolated context", systemImage: "lock").foregroundStyle(
                    .secondary)
            } else {
                Picker("Target", selection: $target) {
                    Text("Choose a browser target").tag("")
                    Text("Isolated browser · \(w.origin)").tag("web")
                    ForEach(matching) { tab in
                        Text("Chrome · \(tab.origin) · \(tab.tabId)").tag(tab.target)
                    }
                }
                if target == "web" { TextField("Starting URL", text: $address) }
            }
            ForEach(w.parameters, id: \.self) { field in
                TextField(
                    field.replacingOccurrences(of: "_", with: " ").capitalized,
                    text: Binding(get: { arguments[field] ?? "" }, set: { arguments[field] = $0 }))
            }
            DisclosureGroup("Timing, verification and recovery") {
                VStack(alignment: .leading, spacing: 9) {
                    Toggle("Start once at a chosen time", isOn: $scheduled)
                        .onChange(of: scheduled) { _, enabled in
                            if enabled { start = Date().addingTimeInterval(90) }
                        }
                    if scheduled {
                        DatePicker(
                            "Start time", selection: $start,
                            displayedComponents: [.date, .hourAndMinute])
                    }
                    TextField("Wait for visible text before starting (optional)", text: $requiredText)
                    TextField("Check for text before completing (optional)", text: $completionText)
                    Text(
                        "Orbit must stay open. The grant lasts \(studio.preferences.ttlMinutes) minutes from now. Waiting for text observes this target locally. Preview skips the wait."
                    )
                    .font(.caption).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                    WorkflowRecovery(enabled: $recover, provider: $planner, instruction: $instruction)
                }
                .padding(.top, 8)
            }
            HStack {
                Button("Preview first step") { play(w, preview: true) }
                Button(scheduled || !requiredText.isEmpty ? "Queue workflow" : "Run workflow") {
                    play(w, preview: false)
                }.buttonStyle(.borderedProminent)
                    .disabled(
                        recover && instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !demo {
                    Text("Live changes need approval.").font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(
                (!demo && target.isEmpty) || !studio.canDispatch || submitting
                    || w.parameters.contains { arguments[$0, default: ""].isEmpty })
        }.padding(14).background(Ink.fill, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func review(_ recipe: RecordedBrowserSteps) -> some View {
        HStack {
            Text(recipe.origin).font(.headline)
            Spacer()
            Button("Discard import") { imported = nil }
        }
        ForEach(Array(recipe.steps.enumerated()), id: \.offset) { i, step in
            HStack {
                Text("\(i+1)").foregroundStyle(.secondary).monospacedDigit()
                Text(step.action.capitalized + " · " + step.role)
                if let input = step.parameter { Text(input).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                IconButton("Remove step \(i+1)", "minus.circle") { imported?.steps.remove(at: i) }
            }
        }
    }

    private func refresh() {
        guard studio.connection == .online else { workflows = []; return }
        studio.run {
            workflows = try await studio.client.call("workflows", Empty(), as: WorkflowList.self)
                .workflows
            if !workflows.contains(where: { $0.id == workflowID }) {
                workflowID = workflows.first?.id ?? ""
            }
        }
    }

    private func save() {
        let request = SaveWorkflow(
            name: label, taskId: imported == nil ? chosen : nil, recording: imported)
        submitting = true
        studio.run {
            defer { submitting = false }
            let saved = try await studio.client.call("save_workflow", request, as: WorkflowID.self)
            label = ""; chosen = ""; imported = nil
            workflows = try await studio.client.call("workflows", Empty(), as: WorkflowList.self)
                .workflows
            workflowID = saved.id
            studio.notify("Workflow saved locally.")
        }
    }

    private func authorize() {
        let id = tabID
        studio.run {
            let target = "chrome:" + id
            let scope = try studio.scope(target)
            let grant = LearnRequest(bindingId: id, policy: studio.policy(target: target, scope: scope))
            _ = try await studio.client.call("learn", grant, as: Empty.self)
            studio.notify("Start the demonstration from the Orbit extension on your assigned tab.")
        }
    }
    private func loadRecording() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { result in
            guard result == .OK, let file = panel.url else { return }
            studio.run {
                do {
                    imported = try await Task.detached { try RecordedBrowserSteps.load(file) }.value
                    chosen = ""
                } catch { throw UserIssue("Choose a supported Orbit browser recording under 64 KiB.") }
            }
        }
    }

    private func play(_ w: WorkflowList.Workflow, preview: Bool) {
        let id = demo ? "demo" : target
        let revision = studio.policyRevision
        let cancel = studio.cancellationGeneration
        let url = id == "web" ? address : nil
        let values = arguments
        let startAt = scheduled && !preview ? start.timeIntervalSince1970 : nil
        let condition = requiredText.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = completionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let recovery = recover && !preview ? instruction : nil
        let recoveryPlanner = planner
        submitting = true
        studio.run {
            defer { submitting = false }
            let scope: String
            if id == "web" {
                guard let url, Studio.webOrigin(url) == w.origin,
                    studio.preferences.sites.isEmpty || studio.preferences.sites.contains(w.origin)
                else { throw UserIssue("Use a permitted URL on the saved site.") }
                scope = w.origin
            } else {
                scope = try studio.scope(id)
            }
            let mode: Mode = preview ? .dryRun : (id.hasPrefix("chrome:") ? .background : .autonomous)
            var spec = Start(
                goal: w.name, mode: mode, target: id, url: url, headless: studio.preferences.headless,
                policy: studio.policy(target: id, scope: scope), readOnly: studio.preferences.readOnly,
                ttlSeconds: studio.preferences.ttlMinutes * 60)
            spec.maxSteps = studio.preferences.maxSteps
            spec.maxRetries = studio.preferences.maxRetries
            spec.maxTokens = studio.preferences.maxTokens
            spec.labels = studio.labels
            if !preview {
                guard condition.count <= 160, expected.count <= 256 else {
                    throw UserIssue("Use up to 160 characters to wait and up to 256 to verify.")
                }
                spec.verifyText = expected.isEmpty ? nil : expected
            }
            guard studio.canDispatch, cancel == studio.cancellationGeneration,
                revision == studio.policyRevision
            else { throw CancellationError() }
            var request = PlayWorkflow(
                workflowId: w.id, request: spec, arguments: values,
                startAt: startAt,
                whenVisible: preview || condition.isEmpty ? nil : condition)
            if let recovery { try request.withRecovery(recovery, using: recoveryPlanner) }
            _ = try await studio.playWorkflow(request, scope: scope)
            arguments = [:]
            requiredText = ""; completionText = ""; scheduled = false
            recover = false; instruction = ""
            studio.open(.agents)
        }
    }
}
