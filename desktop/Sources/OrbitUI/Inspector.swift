import OrbitCore
import OrbitIPC
import SwiftUI

struct AgentInspector: View {
    @Bindable var studio: Studio
    let task: Agent
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StatusLabel(
                    state: task.state, ready: task.awaitingInstruction == true,
                    following: task.followingCues == true)
                Text(task.mode.title).font(.callout).foregroundStyle(.secondary)
                Spacer()
                TaskActions(studio: studio, task: task)
                Menu {
                    Button("Review privacy") { studio.open(.privacy) }
                    Button("Show journal") {
                        studio.diagnosticsTab = 1; studio.open(.diagnostics)
                    }
                    if let receipt = ActionReceipt(task) {
                        Button("Export action sources…") { receipt.save(in: studio) }
                    }
                    if task.canContinue {
                        Divider()
                        Menu("Priority") {
                            ForEach(0..<10) { number in
                                Button {
                                    studio.run {
                                        try await studio.client.setPriority(
                                            id: task.id, priority: number)
                                    }
                                } label: {
                                    if number == task.priority {
                                        Label("\(number)", systemImage: "checkmark")
                                    } else {
                                        Text("\(number)")
                                    }
                                }
                            }
                        }
                        Button("Revoke permissions", role: .destructive) {
                            studio.control(.revoke, task.id)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Agent options")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(task.goal).font(.title3.weight(.semibold)).lineLimit(3).textSelection(.enabled)
                HStack(spacing: 5) {
                    Text(studio.targetName(task.target, task: task)).lineLimit(1)
                    Text("·")
                    Text(task.inspectorProvider)
                        .help("Activity shows which actions used a planner or a local control.")
                }.foregroundStyle(.secondary).font(.callout)
            }
            if task.requiresRestart == true {
                NewTaskGuidance(studio: studio, task: task)
            } else if task.confirmation != nil {
                ReviewBody(studio: studio, task: task)
            } else if let remaining = task.routineNavigation, remaining > 0 {
                Label(
                    "Routine navigation active · \(remaining) left · Pause to stop",
                    systemImage: "arrow.right.square"
                ).font(.callout).foregroundStyle(.secondary)
            }
            Picker("Section", selection: $tab) {
                Text("Activity").tag(0)
                Text("What Orbit sees").tag(1)
                Text("Performance").tag(2)
            }.labelsHidden().pickerStyle(.segmented).accessibilityLabel("Agent details")
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case 0: Activity(studio: studio, task: task)
                    case 1: PreviewPanel(studio: studio, task: task)
                    default: Metrics(task: task)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if task.canContinue {
                    Text("Priority \(task.priority)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if task.livePreview == true {
                        Button("Show live preview", systemImage: "eye") { studio.open(.privacy) }
                    } else {
                        Button("Follow up", systemImage: "arrow.turn.up.left") {
                            studio.beginFollowup(task)
                        }
                        .disabled(!studio.canDispatch)
                    }
                } else if let tab = studio.reusableTab(for: task) {
                    Button("New task on this tab", systemImage: "plus") {
                        studio.newAgent(for: tab)
                    }
                    .buttonStyle(.borderedProminent).disabled(!studio.canDispatch)
                    .help("Open a blank instruction without repeating any earlier action")
                } else if task.state.isTerminal && task.target == "demo" && task.mode == .dryRun {
                    Button("Run offline demo", systemImage: "play") {
                        studio.submit(demo: true, executeDemo: true)
                    }.buttonStyle(.borderedProminent).disabled(!studio.canDispatch)
                }
            }
        }
        .padding(Ink.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct NewTaskGuidance: View {
    @Bindable var studio: Studio
    let task: Agent
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("This task can’t resume", systemImage: "exclamationmark.circle")
                .font(.callout.weight(.semibold))
            Text(studio.restartGuidance(for: task))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if studio.currentTab(for: task) != nil {
                Button("Cancel task") {
                    studio.control(.cancel, task.id)
                    studio.selected = task.id
                    studio.open(.agents)
                }
            } else if task.target.hasPrefix("chrome:") {
                Button("View Chrome tabs") { studio.open(.browser) }
            } else {
                Button("New task") { studio.newAgent() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).background(Color.orange.opacity(0.085), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct Activity: View {
    let studio: Studio
    let task: Agent
    @State private var showingSources = false
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if !task.summary.isEmpty {
                Text(task.summary)
                    .font(.body)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let receipt = ActionReceipt(task) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Who chose each action?").fontWeight(.medium)
                        Text(receipt.summary)
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                            .setupControl("inspector.breakdown", studio: studio)
                    }
                    Button(showingSources ? "Hide steps" : "Show steps") {
                        showingSources.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(showingSources ? "Hide action sources" : "Show action sources")
                    .setupControl("inspector.sources", studio: studio)
                }
                if showingSources {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(
                            "Up to 40 checked actions, including earlier instructions in this workspace. Review records a separate approval."
                        )
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        ForEach(Array(receipt.steps.enumerated()), id: \.offset) { index, step in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                Text(
                                    step.verb.rawValue.replacingOccurrences(of: "_", with: " ")
                                        .capitalized
                                )
                                .fontWeight(.medium)
                                Spacer(minLength: 4)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(step.proposedBy.title)
                                        .multilineTextAlignment(.trailing)
                                    Text(
                                        step.outcome.rawValue.capitalized
                                            + (step.reviewed ? " · Reviewed" : "")
                                    )
                                    .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .setupControl(
                                "inspector.\(step.proposedBy.rawValue).\(index)", studio: studio)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.callout).padding(.vertical, 6)
                }
            } else if !task.history.isEmpty {
                Text("This history doesn’t record who chose each action.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .setupControl("inspector.unattributed", studio: studio)
            }
            if !task.history.isEmpty {
                Caption("Action history")
                ForEach(task.activityRows) { row in
                    ActionLabel(event: row.event, source: row.source)
                }
            }
            if task.mode == .dryRun {
                Label("Dry run leaves the target unchanged.", systemImage: "shield")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct ActionLabel: View {
    let event: String
    var source: DecisionSource?
    private static let names = [
        "click": "Clicked the control", "double_click": "Double-clicked the control",
        "type": "Entered text", "press": "Pressed a key", "scroll": "Scrolled",
        "drag": "Dragged the selection", "select": "Selected an item", "navigate": "Navigated",
        "open_application": "Opened the application", "focus_window": "Focused the window",
        "wait": "Waited for a change", "read": "Read the result", "extract": "Extracted text",
        "highlight": "Highlighted the target",
    ]
    private func title(_ parts: [String]) -> String {
        guard parts.count >= 2, let name = Self.names[parts[0]] else { return event }
        let verb = parts[0].replacingOccurrences(of: "_", with: " ").capitalized
        switch parts[1] {
        case "VERIFIED": return name
        case "FAILED": return "\(verb) failed"
        case "INCONCLUSIVE": return "\(verb) could not be verified"
        default: return event
        }
    }
    var body: some View {
        let parts = event.components(separatedBy: " · ")
        let verified = parts.count >= 2 && parts[1] == "VERIFIED"
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: verified ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(verified ? Ink.accent : .orange)
                .accessibilityLabel(verified ? "Verified" : "Needs attention")
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title(parts)).fontWeight(.medium)
                    if let source {
                        Text(source.title).font(.caption).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
                if verified && parts.count > 2 {
                    Text(parts.dropFirst(2).joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }.help(event)
    }
}

struct ReviewBody: View {
    @Bindable var studio: Studio
    let task: Agent
    @State private var choice = RoutineNavigationChoice()
    var body: some View {
        if let proposed = task.confirmation {
            let offer = RoutineNavigationChoice.Offer(task)
            let repeats = choice.enabled(for: offer)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Review before acting", systemImage: "hand.raised")
                        .fontWeight(.semibold)
                    Spacer(minLength: 8)
                    if let source = proposed.proposedBy {
                        Text(source.title).font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Text(studio.targetName(task.target, task: task))
                    .font(.callout).foregroundStyle(.secondary)
                if proposed.verb == .type, task.target.hasPrefix("native:") {
                    Label(
                        "Replaces all text in this field. Orbit can’t undo this edit.",
                        systemImage: "pencil"
                    )
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    Text(verbatim: proposed.description).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 45, maxHeight: 110)
                if let offer {
                    RoutineNavigationToggle(offer: offer, choice: $choice)
                        .disabled(!studio.canDispatch)
                }
                HStack(spacing: 9) {
                    Button("Decline", role: .destructive) { studio.decide(task, allow: false) }
                    Spacer()
                    if proposed.verb.rawValue == "scroll"
                        && (task.target == "web" || task.target.hasPrefix("chrome:"))
                    {
                        Button("Scroll permissions…") {
                            studio.dismissReview()
                            studio.settings(.permissions)
                        }.buttonStyle(.link)
                    }
                    Button(repeats ? "Allow repeats" : "Allow once") {
                        studio.decide(task, allow: true, routineNavigation: repeats)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!studio.canDispatch)
                }
            }
            .padding(14)
            .background(Color.orange.opacity(0.085), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

public struct ReviewPanel: View {
    @Bindable var studio: Studio
    public init(_ studio: Studio) { self.studio = studio }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                OrbitMark().frame(width: 23, height: 23)
                Text(Brand.name).fontWeight(.semibold)
                Spacer()
                Button("Review later") { studio.dismissReview() }
                    .buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            if let task = studio.review {
                Text(task.goal).lineLimit(2)
                ReviewBody(studio: studio, task: task)
            }
        }
        .padding(18).frame(width: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 17))
        .tint(Ink.accent)
    }
}
