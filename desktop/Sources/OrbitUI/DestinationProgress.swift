import OrbitCore
import OrbitIPC
import SwiftUI

struct DestinationProgress: View {
    @Bindable var studio: Studio
    let run: DestinationRun
    @State private var expanded = false

    private var label: String {
        switch run.phase {
        case .completed:
            run.entries.count == 1
                ? "Destination verified" : "\(run.entries.count) destinations verified"
        case .paused: "Paused at \(run.index + 1) of \(run.entries.count)"
        case .stopped: "Stopped at \(run.index + 1) of \(run.entries.count)"
        default: "Step \(run.index + 1) of \(run.entries.count)"
        }
    }

    private var detail: String {
        if let reason = run.reason { return reason }
        if run.phase == .consent { return "Review the destination in the command bar." }
        if let status = run.reviewStatus, run.last || status == .cleared { return status.rawValue }
        if !run.last { return "Next · \(run.entries[run.index + 1].title)" }
        return run.phase == .completed ? "Inspect each result in Steps." : "Final destination"
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    ForEach(run.entries.indices, id: \.self) { index in
                        Capsule()
                            .fill(
                                run.entries[index].verified
                                    ? Ink.accent
                                    : index == run.index ? Color.secondary : Color.secondary.opacity(0.2)
                            )
                            .frame(width: 14, height: 3)
                    }
                }.accessibilityHidden(true)
                Text(label).font(.callout.weight(.medium)).monospacedDigit()
            }.fixedSize()
            VStack(alignment: .leading, spacing: 1) {
                Text(run.entries[run.index].title).fontWeight(.medium).lineLimit(1)
                    .truncationMode(.middle)
                Text(detail).foregroundStyle(.secondary).font(.caption).lineLimit(2)
            }.help(detail)
            Spacer(minLength: 0)
            Button("Steps", systemImage: "list.number") { expanded.toggle() }
                .buttonStyle(.borderless).fixedSize()
                .popover(isPresented: $expanded) {
                    VStack(alignment: .leading, spacing: 12) {
                        Caption("Destinations in order")
                        ForEach(run.entries.indices, id: \.self) { index in
                            let entry = run.entries[index]
                            HStack(spacing: 9) {
                                Image(
                                    systemName: entry.verified
                                        ? "checkmark.circle.fill" : "\(index + 1).circle"
                                )
                                .foregroundStyle(entry.verified ? Ink.accent : .secondary)
                                Text(entry.title).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if let id = entry.taskID,
                                    studio.snapshot.tasks.contains(where: { $0.id == id })
                                {
                                    Button("Inspect") {
                                        expanded = false
                                        studio.selected = id
                                        studio.open(.agents)
                                    }
                                    .accessibilityLabel("Inspect step \(index + 1)")
                                } else if entry.verified, let app = entry.runningApp, !studio.isTesting {
                                    Button("Show app") {
                                        expanded = false
                                        studio.showRunningApplication(app)
                                    }
                                    .disabled(
                                        !studio.canDispatch
                                            || studio.preferences.excludedApps.contains(app.bundle))
                                } else if entry.verified {
                                    Text("Already open").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Divider()
                        Text(
                            "Each destination has its own permissions and context. Only the remaining time and budget carry over."
                        )
                        .font(.caption).foregroundStyle(.secondary).fixedSize(
                            horizontal: false, vertical: true)
                    }.padding(16).frame(width: 320)
                }
            if run.running {
                if run.phase == .consent {
                    Button("Review") { studio.present(.command) }
                } else if let id = run.child,
                    let task = studio.snapshot.tasks.first(where: { $0.id == id }),
                    task.canContinue && task.awaitingInstruction != true
                {
                    if task.confirmation != nil {
                        Button("Review") {
                            studio.reviewId = id
                            studio.present(.confirmation)
                        }
                    }
                    let paused = task.state == .paused
                    IconButton(
                        paused ? "Resume command" : "Pause command", paused ? "play.fill" : "pause.fill"
                    ) {
                        studio.control(paused ? .resume : .pause, id)
                    }.disabled(!studio.canDispatch)
                }
                Button("Stop", role: .destructive) {
                    studio.endDestinations("Command stopped.", cancelChild: true)
                }
                .accessibilityLabel("Stop this command and clear later steps")
            } else {
                if studio.inquiry?.precedingRun === run {
                    Button("Review") { studio.present(.command) }
                }
                if run.phase == .stopped
                    && run.reason?.localizedCaseInsensitiveContains("accessibility") == true
                {
                    Button("Permissions") { studio.settings(.permissions) }
                }
                if studio.inquiry?.precedingRun !== run {
                    IconButton("Dismiss command progress", "xmark") { studio.destinations = nil }
                }
            }
        }
        .controlSize(.small)
        .padding(10)
        .background(Ink.fill, in: RoundedRectangle(cornerRadius: 10))
    }
}
