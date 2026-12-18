import OrbitCore
import SwiftUI

/// Session-local receipts only. Never retain a turn, prompt, filename, URL,
/// model output, service response, or free-form diagnostic in this list.
struct LiveActivity: Identifiable, Equatable {
    let id: UUID
    let outcome: Outcome
    let time = Date()

    enum Outcome: Equatable {
        case lookup
        case document(DocumentOpeningRequest.Application, confirmed: Bool)
        case pdfOpened, pdfClosed, pdfShown, pdfPage, pdfExact, pdfSaved
        case pdfModel(PDFReaderPlan.Operation, ProviderKind, confirmed: Bool)
        case file(FileOperation?, confirmed: Bool)
        case audioStarted, audioPaused, audioResumed, audioReleased
        case player(MusicService, confirmed: Bool)

        var uncertain: Bool {
            switch self {
            case .document(_, false), .pdfModel(_, _, false), .file(_, false), .player(_, false): true
            default: false
            }
        }

        var label: (title: String, detail: String) {
            switch self {
            case .lookup:
                ("Public name lookup", "External search · No planner")
            case .document(let app, let confirmed):
                (
                    "Open document in \(app.rawValue)",
                    confirmed
                        ? "App handoff · Document verified locally" : "App handoff · Open unconfirmed"
                )
            case .pdfOpened: ("PDF opened", "Local reader · Page verified")
            case .pdfClosed: ("PDF closed", "Local reader · Access released")
            case .pdfShown: ("PDF shown", "Local reader · Page verified")
            case .pdfPage: ("PDF page changed", "Local reader · Page verified")
            case .pdfExact: ("PDF text highlighted", "Local reader · Exact text matched")
            case .pdfSaved: ("PDF copy saved", "Reviewed destination · Local save")
            case .pdfModel(_, let provider, false):
                ("Model request for PDF", "\(provider.title) · Result unconfirmed")
            case .pdfModel(.answer, let provider, true):
                ("Model answered about the PDF", "\(provider.title) · Check the answer for accuracy")
            case .pdfModel(.passage, let provider, true):
                ("Model chose the highlight", "\(provider.title) · Exact text verified locally")
            case .file(let operation, let confirmed):
                (
                    operation?.label ?? "Undo file change",
                    confirmed ? "Reviewed · Verified locally" : "Reviewed · Change unconfirmed"
                )
            case .audioStarted: ("Playback started", "Selected file · Local player advanced")
            case .audioPaused: ("Playback paused", "Local player")
            case .audioResumed: ("Playback resumed", "Local player advanced")
            case .audioReleased: ("Audio file released", "Local player")
            case .player(let service, let confirmed):
                (
                    "Playback in \(service.rawValue)",
                    confirmed
                        ? "App handoff · Player confirmed the track"
                        : "App handoff · Playback unconfirmed"
                )
            }
        }
    }
}

struct LiveActivityButton: View {
    let studio: Studio
    @State private var showing = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            ViewThatFits(in: .horizontal) {
                Label("Activity", systemImage: "clock.arrow.circlepath")
                Image(systemName: "clock.arrow.circlepath")
            }
        }
        .buttonStyle(.borderless)
        .help("Live activity and planner use")
        .accessibilityLabel("Live activity")
        .accessibilityValue("\(studio.live.activity.count) results")
        .setupControl("live.activity", studio: studio)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            LiveActivityPanel(studio: studio)
        }
    }
}

struct LiveActivityPanel: View {
    let studio: Studio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let events = studio.live.activity
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live activity").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                    .setupControl("live.activity.done", studio: studio)
            }
            Text(
                "“Model” marks planner requests. The last \(LiveSession.activityLimit) tool results clear when Live ends."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if events.isEmpty {
                Text("No tool results yet.").foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(events.enumerated()), id: \.element.id) { index, event in
                            let label = event.outcome.label
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(
                                    systemName: event.outcome.uncertain
                                        ? "questionmark.circle" : "checkmark.circle"
                                )
                                .foregroundStyle(event.outcome.uncertain ? Color.orange : Ink.accent)
                                .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label.title).font(.body.weight(.medium))
                                    Text(label.detail).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Text(event.time, format: .dateTime.hour().minute().second())
                                    .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                            .accessibilityElement(children: .combine)
                            .setupControl("live.activity.row.\(index)", studio: studio)
                        }
                    }.padding(.trailing, 4)
                }
                .frame(height: min(240, CGFloat(events.count) * 46))
            }
            Divider()
            HStack {
                Text("See the agent inspector for browser and desktop actions.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                Spacer()
                if let agent = studio.commandAgent, studio.live.owns(agent.id) {
                    Button("Inspect agent") {
                        guard studio.commandAgent?.id == agent.id, studio.live.owns(agent.id) else {
                            return
                        }
                        dismiss()
                        studio.selected = agent.id
                        studio.open(.agents)
                    }.controlSize(.small)
                }
            }
        }
        .frame(width: 330, alignment: .leading).padding(15)
        // Reset the secondary tint inherited from the command bar's status line.
        .foregroundStyle(Color.primary, Color.secondary)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
