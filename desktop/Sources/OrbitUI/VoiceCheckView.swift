import SwiftUI

/// Render only the local synthetic check and the normal product review.
/// Nothing from the workspace, other tasks, Spotify windows or other apps is drawn.
struct VoiceCheckView: View {
    let check: VoiceCheck
    @Environment(Studio.self) private var studio

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                OrbitMark().frame(width: 21, height: 21)
                Text("Voice test").font(.title3.weight(.semibold))
                Spacer()
                if check.recording {
                    Label("Recording this panel", systemImage: "record.circle.fill").foregroundStyle(
                        .red)
                } else if check.saved {
                    Label("Video saved", systemImage: "film")
                }
            }
            .font(.callout)
            VStack(alignment: .leading, spacing: 8) {
                Text("Generated voice").font(.callout).foregroundStyle(.secondary)
                Text(check.phrase.isEmpty ? "Preparing…" : check.phrase)
                    .font(.system(size: 19, weight: .medium)).lineLimit(2)
                if !check.heard.isEmpty {
                    Label(check.heard, systemImage: "waveform.badge.checkmark").font(.callout)
                        .foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Divider()
            Text(check.status).font(.headline).foregroundStyle(check.result ? Ink.accent : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            if check.showReview, let request = check.episode,
                request == studio.music.request, !studio.music.needsArtist
            {
                MusicPlaybackPane(singleUse: true)
                    .background(.quaternary.opacity(0.48), in: RoundedRectangle(cornerRadius: 11))
            }
            Spacer(minLength: 0)
            HStack {
                Label("Mic off", systemImage: "mic.slash")
                if check.coldStart {
                    Text("·").accessibilityHidden(true); Text("Started with player closed")
                }
                if check.appOpened { Label("Player open", systemImage: "checkmark") }
                Spacer()
                Button(check.active ? "Stop test" : "Close") { check.dismiss() }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .padding(22).frame(width: 620, height: 420)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
