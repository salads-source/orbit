import AppKit
import OrbitCore
import SwiftUI

public enum Ink {
    public static let accent = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(srgbRed: 0.34, green: 0.81, blue: 0.76, alpha: 1)
            }
            return NSColor(srgbRed: 0.02, green: 0.415, blue: 0.405, alpha: 1)
        })
    static let fill = Color.primary.opacity(0.045)
    static let surface = Color(nsColor: .windowBackgroundColor)
    static let content = Color(nsColor: .textBackgroundColor)
    static let border = Color.primary.opacity(0.1)
    static let margin: CGFloat = 22
}

/// Two independent tracks share a focus. Drawn at the destination size.
public struct OrbitMark: View {
    public init() {}
    public var body: some View {
        GeometryReader { bounds in
            let unit = min(bounds.size.width, bounds.size.height)
            ZStack {
                Circle().fill(Ink.accent).frame(width: unit * 0.24, height: unit * 0.24)
                Circle().stroke(Ink.accent.opacity(0.45), lineWidth: unit * 0.055)
                    .frame(width: unit * 0.72, height: unit * 0.72)
                Ellipse().stroke(Ink.accent, lineWidth: unit * 0.063)
                    .frame(width: unit, height: unit * 0.45)
                    .rotationEffect(.degrees(-38))
                Circle().fill(Ink.accent)
                    .frame(width: unit * 0.16, height: unit * 0.16)
                    .offset(x: unit * 0.36, y: -unit * 0.31)
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
        }.accessibilityHidden(true)
    }
}

struct IconButton: View {
    let label: String
    let symbol: String
    var color: Color?
    let action: () -> Void

    init(_ label: String, _ symbol: String, color: Color? = nil, action: @escaping () -> Void) {
        self.label = label
        self.symbol = symbol
        self.color = color
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 23, height: 23)
                .contentShape(Rectangle())
        }
        .foregroundStyle(color ?? .secondary)
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct Caption: View {
    let label: String
    init(_ label: String) { self.label = label }
    var body: some View {
        Text(label).font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

struct StatusLabel: View {
    let state: Agent.State
    var ready = false
    var following = false
    var color: Color {
        switch state {
        case .completed, .executing, .verifying: Ink.accent
        case .failed: .red
        case .waitingForUser: .orange
        case .paused, .cancelled: .secondary
        default: .blue
        }
    }
    var symbol: String {
        switch state {
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .cancelled: "xmark.circle"
        case .paused: "pause.circle"
        case .waitingForUser: "hand.raised.fill"
        case .created, .queued: "clock"
        default: "circle.fill"
        }
    }
    var body: some View {
        Label(
            following ? "Following arrows" : ready ? "Ready" : state.label,
            systemImage: following ? "arrowkeys" : ready ? "text.bubble" : symbol
        )
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle((ready || following) ? Ink.accent : color)
    }
}

struct MessageBar: View {
    @Bindable var studio: Studio
    var body: some View {
        if let message = studio.problem ?? studio.status {
            HStack(spacing: 10) {
                Image(
                    systemName: studio.problem == nil ? "checkmark.circle" : "exclamationmark.triangle"
                )
                .foregroundStyle(studio.problem == nil ? Ink.accent : .orange)
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                IconButton("Dismiss", "xmark") {
                    studio.problem = nil
                    studio.status = nil
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Ink.fill, in: RoundedRectangle(cornerRadius: 9))
            .accessibilityElement(children: .contain)
        }
    }
}

struct ConnectionBar: View {
    @Bindable var studio: Studio
    var body: some View {
        if studio.damagedPreferences {
            HStack {
                Label(
                    "Privacy settings are unreadable. Tasks are disabled.",
                    systemImage: "exclamationmark.triangle")
                Spacer()
                Button("Review local data…") { studio.settings(.storage) }
            }.font(.callout)
        }
        if studio.connection != .online || studio.emergency {
            HStack(spacing: 10) {
                if studio.emergency {
                    Label("Emergency stop is on", systemImage: "stop.circle.fill").foregroundStyle(.red)
                } else {
                    Text(
                        studio.connection == .connecting
                            ? "Starting local engine…" : "Local engine offline")
                }
                Spacer()
                if studio.connection == .connecting {
                    ProgressView().controlSize(.small)
                } else if studio.connection == .offline {
                    Button("Connect") { Task { await studio.connect() } }
                } else if studio.emergency {
                    Button("Allow new tasks") { studio.resetStop() }.disabled(studio.awaitingStop)
                }
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Ink.fill, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct Elapsed: View {
    let agent: Agent
    var body: some View {
        if agent.canContinue {
            TimelineView(.periodic(from: .now, by: 1)) { time in
                duration(through: time.date.timeIntervalSince1970)
            }
        } else {
            duration(through: agent.updatedAt)
        }
    }

    private func duration(through end: TimeInterval) -> some View {
        let value = max(0, Int(end - agent.createdAt))
        return Text(String(format: "%d:%02d", value / 60, value % 60))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityLabel("\(value) seconds elapsed")
    }
}

struct InstructionRow: View {
    let symbol: String
    let title: String
    let detail: String
    init(_ symbol: String, _ title: String, _ detail: String) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
    }
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 30, height: 30)
                .foregroundStyle(Ink.accent)
                .background(Ink.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.accessibilityElement(children: .combine)
    }
}
