import OrbitCore
import OrbitIPC
import SwiftUI

private struct SelectionRequest: Encodable, Sendable {
    let id: String
    var recipientId: String?
    let observationId: String
    let elementId: String
    var value: String?
    let approved = true
}
private struct Audit: Decodable, Sendable {
    struct Item: Decodable, Identifiable, Sendable {
        let seq: Int
        let timestamp: Double
        let sender, recipient, category: String
        let allowed: Int
        var id: Int { seq }
    }
    let entries: [Item]
}
private struct Selection: Identifiable {
    let id: String
    let role: String
    let text: String
    var editable: Bool {
        ["textbox", "input", "textarea", "searchbox", "axtextfield", "axtextarea"].contains(
            role.lowercased())
    }
    init?(_ json: JSONValue) {
        guard let id = json["id"]?.string, let role = json["role"]?.string else { return nil }
        self.id = id
        self.role = role
        text = json["text"]?.string ?? ""
    }
}

struct SharingPane: View {
    @Bindable var studio: Studio
    @State private var source = ""
    @State private var recipient = ""
    @State private var selected = ""
    @State private var secret = ""
    @State private var history: [Audit.Item] = []
    @State private var transfer: SelectionRequest?
    @State private var approveExternal: String?
    private let categories = ["PERSONAL", "FINANCIAL", "CONFIDENTIAL"]

    private var task: Agent? { studio.snapshot.tasks.first { $0.id == source } }
    private var targets: [Agent] {
        studio.snapshot.tasks.filter {
            $0.id != source && $0.state == .paused && $0.livePreview != true
                && !$0.target.hasPrefix("display:")
        }
    }
    private var elements: [Selection] {
        guard case .array(let list) = task?.preview?["elements"] else { return [] }
        return list.compactMap { Selection($0) }
    }
    private var element: Selection? { elements.first { $0.id == selected } }
    private var observation: String? { task?.preview?["observation_id"]?.string }
    var body: some View {
        SectionTitle(
            title: "Data access", icon: "lock.shield",
            detail:
                "Choose which categories new agents may receive through Orbit. They start with public data only. External sharing still requires a configured provider and a task grant."
        )
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 9) {
            GridRow {
                Caption("New agents")
                Caption("Receive")
                Caption("Allow external processing")
            }
            ForEach(categories, id: \.self) { label in
                GridRow {
                    Text(label.capitalized)
                    Toggle("Receive " + label.capitalized, isOn: permission(label, false)).labelsHidden()
                    Toggle("External " + label.capitalized, isOn: permission(label, true)).labelsHidden()
                        .disabled(!studio.labels.contains(label) || studio.preferences.localOnly)
                }
            }
        }.toggleStyle(.checkbox)
            .alert(
                "Allow external processing?",
                isPresented: Binding(
                    get: { approveExternal != nil }, set: { if !$0 { approveExternal = nil } }),
                presenting: approveExternal
            ) { label in
                Button("Allow") { studio.externalLabels.append(label) }
                Button("Cancel", role: .cancel) {}
            } message: { label in
                Text(
                    "New agents with this grant may include \(label.lowercased()) information in requests to the selected remote provider. Automatic redaction is imperfect."
                )
            }
        Divider()
        SectionTitle(
            title: "Share one element", icon: "arrow.triangle.branch",
            detail:
                "Choose a sanitised observation and a paused recipient. Orbit checks both agents’ grants. Review the destination before resuming."
        )
        selectors
        if let task, let element, let observation {
            Text(element.text.isEmpty ? "Empty field" : element.text).font(.body)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .padding(11).background(Ink.fill, in: RoundedRectangle(cornerRadius: 9))
            HStack {
                Picker("Send to", selection: $recipient) {
                    Text("Choose a paused agent").tag("")
                    ForEach(targets) { agent in Text(title(agent)).tag(agent.id) }
                }.disabled(targets.isEmpty)
                Button("Review…") {
                    transfer = SelectionRequest(
                        id: source, recipientId: recipient, observationId: observation,
                        elementId: selected)
                }.disabled(
                    !targets.contains { $0.id == recipient } || element.text.isEmpty
                        || !studio.canDispatch)
            }
            if element.editable && task.state == .waitingForUser
                && ![Mode.guide, .dryRun].contains(task.mode)
            {
                valueInput(observation)
            }
        }
        Divider()
        HStack {
            Caption("Transfer history")
            Spacer()
            IconButton("Refresh transfers", "arrow.clockwise") { reload() }
        }
        if history.isEmpty { Text("No transfers recorded.").foregroundStyle(.secondary).font(.callout) }
        ForEach(history) { item in
            HStack {
                Image(systemName: item.allowed == 1 ? "checkmark.circle" : "hand.raised")
                    .foregroundStyle(item.allowed == 1 ? Ink.accent : .orange)
                    .accessibilityLabel(item.allowed == 1 ? "Allowed" : "Blocked")
                Text("\(item.sender.prefix(6)) → \(item.recipient.prefix(6))").monospaced()
                Text(item.category.lowercased())
                Spacer()
                Text(
                    Date(timeIntervalSince1970: item.timestamp),
                    format: .dateTime.month().day().hour().minute()
                )
                .foregroundStyle(.secondary)
            }.font(.callout)
        }
        // The audit collection starts empty. Its rows have no appearance
        // lifecycle until we have made this initial request.
        Color.clear.frame(height: 0)
            .onAppear {
                if studio.isTesting, let sample = studio.commandAgent { source = sample.id }
                reload()
            }
            .onChange(of: studio.connection) { _, _ in reload() }
            .onChange(of: source) { _, _ in
                selected = ""; recipient = ""; secret = ""
            }
            .onChange(of: selected) { _, _ in secret = "" }
            .onDisappear { secret = "" }
            .alert(
                "Share this selection?",
                isPresented: Binding(get: { transfer != nil }, set: { if !$0 { transfer = nil } }),
                presenting: transfer
            ) { request in
                Button("Share") {
                    studio.run {
                        defer { reload() }
                        _ = try await studio.client.call("share", request, as: Empty.self)
                        studio.notify("Selection shared. The recipient is still paused.")
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text(
                    "Send this text to \(targets.first(where:{$0.id==request.recipientId}).map(title) ?? "the paused agent")? Its provider may receive the selection on resume.\n\n\(String(element?.text.prefix(450) ?? ""))"
                )
            }
    }

    private var selectors: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Source", selection: $source) {
                Text("Choose an agent with a preview").tag("")
                ForEach(
                    studio.snapshot.tasks.filter {
                        $0.preview != nil && $0.livePreview != true && !$0.target.hasPrefix("display:")
                    }
                ) { agent in
                    Text(title(agent)).tag(agent.id)
                }
            }
            Picker("Element", selection: $selected) {
                Text("Choose visible content").tag("")
                ForEach(elements) { e in Text("\(e.role) · \(e.text.prefix(60))").tag(e.id) }
            }.disabled(elements.isEmpty)
        }
    }

    private func title(_ agent: Agent) -> String {
        "\(agent.goal.prefix(40)) · \(agent.provider) · \(agent.id.prefix(6))"
    }

    @ViewBuilder private func valueInput(_ observation: String) -> some View {
        SectionTitle(
            title: "Private field entry", icon: "key.horizontal",
            detail:
                "Replace the pending instruction with a one-time field entry. Orbit substitutes the value on this Mac after your next confirmation. It expires in two minutes. Never enter passwords or keys."
        )
        HStack {
            SecureField("Local value", text: $secret)
            Button("Prepare entry") {
                let params = SelectionRequest(
                    id: source, observationId: observation, elementId: selected, value: secret)
                secret = ""
                studio.run {
                    _ = try await studio.client.call("bind_value", params, as: Empty.self)
                    studio.selected = params.id
                    studio.open(.agents)
                }
            }.disabled(secret.isEmpty || !studio.canDispatch)
        }
    }
    private func permission(_ label: String, _ external: Bool) -> Binding<Bool> {
        Binding(
            get: { (external ? studio.externalLabels : studio.labels).contains(label) },
            set: { allowed in
                if external && allowed { approveExternal = label }
                if !allowed { studio.externalLabels.removeAll { $0 == label } }
                if !external {
                    studio.labels.removeAll { $0 == label }
                    if allowed { studio.labels.append(label) }
                }
            })
    }

    private func reload() {
        guard studio.connection == .online else { history = []; return }
        studio.run {
            history = try await studio.client.call("transfers", Empty(), as: Audit.self).entries
        }
    }
}
