import OrbitCore
import SwiftUI

/// The command panel stays visible while controls are armed. Turning them
/// off is always reachable, including during a continuous listening turn.
struct ArrowBar: View {
    let studio: Studio

    var body: some View {
        let arrows = studio.arrows
        if let review = arrows.review {
            VStack(alignment: .leading, spacing: 7) {
                Label("Enable arrow controls for this isolated page?", systemImage: "arrowkeys")
                    .fontWeight(.semibold)
                Text(verbatim: review.page.origin).fixedSize(horizontal: false, vertical: true)
                Text(
                    "Send one key per direction, up to 24 in 2 minutes. Orbit checks text and visible arrows locally. No planner calls. The microphone may pick up other people."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !studio.preferences.sendDictation {
                    Text("Spoken directions require Return while automatic sending is off.")
                        .font(.callout)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { arrows.stop(studio) }
                    if !studio.listening.active {
                        Button("Enable and listen for 2 minutes", systemImage: "mic") {
                            arrows.enable(studio, id: review.id, listen: true)
                        }
                        .help(
                            "Listen locally for directions until these controls turn off. Your Voice settings stay unchanged."
                        )
                    }
                    Button(studio.listening.active ? "Enable and keep listening" : "Enable arrows") {
                        arrows.enable(studio, id: review.id)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(10).background(Ink.fill, in: RoundedRectangle(cornerRadius: 10))
        } else if let grant = arrows.grant {
            HStack(spacing: 8) {
                Label("Arrows", systemImage: "arrowkeys").fontWeight(.semibold)
                Text(verbatim: grant.page.origin).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(grant.page.origin)
                Spacer(minLength: 0)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let seconds = max(
                        0, ContinuousClock.now.duration(to: grant.expires).components.seconds)
                    Text("\(grant.remaining) keys · \(seconds)s").monospacedDigit()
                }
                Button("Turn off") { arrows.stop(studio) }
                    .accessibilityLabel("Turn off arrow controls")
            }
            .font(.callout).padding(8).background(Ink.fill, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
