import SwiftUI

struct LocalAudioPane: View {
    @Environment(Studio.self) private var studio

    private func clock(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? max(0, Int(seconds)) : 0
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    var body: some View {
        let audio = studio.localAudio
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: audio.isMuted ? "speaker.slash.fill" : "waveform")
                    .foregroundStyle(Ink.accent)
                Text(verbatim: audio.name ?? "Local audio")
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                if audio.busy {
                    ProgressView().controlSize(.small)
                } else if audio.needsReview {
                    Button("Search folder…") { audio.choose(studio, folder: true) }
                        .disabled(studio.isTesting || !studio.canDispatch)
                    Button("Choose file…") { audio.choose(studio) }
                        .disabled(studio.isTesting || !studio.canDispatch)
                        .buttonStyle(.borderedProminent).tint(Ink.accent)
                } else if audio.isPlaying || audio.isPaused {
                    Button(audio.isPaused ? "Resume" : "Pause") {
                        if audio.isPaused {
                            studio.run { try await audio.resume(in: studio) }
                        } else {
                            do { try audio.pause(in: studio) } catch { studio.report(error) }
                        }
                    }
                }
                Button(audio.needsReview ? "Cancel" : audio.message == nil ? "Stop" : "Dismiss") {
                    audio.cancel()
                }
            }
            if let message = audio.message {
                Text(message)
            } else if let search = audio.search {
                if search.options.isEmpty {
                    Text("No exact, permitted recordings here. Try another folder or file.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(search.options) { option in
                                HStack {
                                    Text(verbatim: option.file.relative)
                                        .lineLimit(1).truncationMode(.middle).help(option.file.relative)
                                    Spacer()
                                    Button("Play") {
                                        audio.open(studio) { audio, studio in
                                            try await audio.select(option, in: studio)
                                        }
                                    }
                                    .accessibilityLabel("Play \(option.file.relative)")
                                    .disabled(audio.busy || !studio.canDispatch)
                                }
                            }
                        }.padding(.trailing, 6)
                    }.frame(height: min(120, CGFloat(search.options.count * 31)))
                }
                if search.limited { Text("Partial results. Choose a smaller folder.").font(.caption) }
            } else if audio.needsReview {
                Text(
                    "Choose one local WAV, AIFF, MP3 or M4A up to 32 MiB. Stop or end Live to release the file."
                )
                .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text(clock(audio.currentSeconds)).monospacedDigit()
                    ProgressView(value: audio.currentSeconds, total: audio.duration)
                        .accessibilityLabel("Playback position")
                    Text(clock(audio.duration)).monospacedDigit()
                }
            }
        }
        .font(.callout).controlSize(.small)
        .padding(11).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 11))
    }
}
