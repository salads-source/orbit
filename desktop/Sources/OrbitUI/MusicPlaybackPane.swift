import SwiftUI

struct MusicPlaybackPane: View {
    @Environment(Studio.self) private var studio
    @State private var artistIssue: String?
    var singleUse = false

    private func resolveArtist() {
        let music = studio.music
        guard let id = music.artistPromptID, !music.artistDraft.isEmpty else { return }
        let name = music.artistDraft
        Task {
            guard music.artistPromptID == id, music.needsArtist, music.artistDraft == name else {
                return
            }
            do { try await music.specifyArtist(name, studio: studio) } catch {
                guard studio.live.active else { return }
                if music.artistPromptID == id {
                    artistIssue = "Enter just one artist name, or cancel to change the request."
                } else if music.artistPromptID == nil {
                    studio.notify("The command or permission changed. Request the song again.")
                }
            }
        }
    }

    var body: some View {
        @Bindable var music = studio.music
        if let prompt = music.askingAbout {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Label("Who performs “\(prompt.title)”?", systemImage: "music.note")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Text(prompt.service.rawValue).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Artist name", text: $music.artistDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(resolveArtist)
                        .onChange(of: music.artistDraft) { artistIssue = nil }
                    Button("Cancel") { music.cancel() }
                    Button(music.canRevoke ? "Find & play" : "Continue", action: resolveArtist)
                        .buttonStyle(.borderedProminent).tint(Ink.accent)
                        .disabled(music.artistDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .controlSize(.small)
                Text(artistIssue ?? "Type the artist, or say “by” and the artist’s name when listening.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .onChange(of: music.artistPromptID) { artistIssue = nil }
        } else if let choice = music.request {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: music.verified ? "checkmark.circle.fill" : "music.note")
                        .foregroundStyle(Ink.accent)
                    Text(choice.title + " • " + (music.outputReview?.artists ?? choice.artist))
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Text(choice.service.rawValue).font(.caption).foregroundStyle(.secondary)
                }
                if let review = music.outputReview {
                    if let release = review.release {
                        Label(
                            (release.alternatives == 0 ? "Release · " : "Top matching release · ")
                                + release.name,
                            systemImage: "opticaldisc"
                        ).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(
                        "Check Spotify’s device menu. Choose “This computer” to listen here. Orbit can’t see or change the speaker."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Label("Waiting for you", systemImage: "speaker.wave.2")
                            .foregroundStyle(.secondary).font(.caption)
                        Spacer()
                        Button("Cancel") { music.cancel() }
                        Button("Play on selected device") {
                            music.confirmOutput(review.id, in: studio)
                        }
                        .buttonStyle(.borderedProminent).tint(Ink.accent)
                        .accessibilityHint("Confirm this song and the device you checked in Spotify.")
                    }.controlSize(.small)
                } else if let reviewID = music.searchReviewID {
                    let publicCatalog =
                        choice.service == .spotify && !music.remember
                        && RecordingLookup.eligible(in: studio)
                    Text(
                        publicCatalog
                            ? "Open Spotify and look up this title and artist on open.spotify.com in a separate signed-out browser. Check the release and device before playback."
                            : choice.service == .spotify
                                ? "Open Spotify in the background and search for this song and artist using your signed-in account. Check the device before playback."
                                : "Open Music in the background, search your library and play one exact recording. Music can stream the song to its selected speaker."
                    )
                    .font(.caption).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                    if !singleUse && !publicCatalog {
                        Toggle(
                            "Allow named songs in this app for this Live session (up to \(max(1, min(10, studio.preferences.ttlMinutes))) min)",
                            isOn: $music.remember
                        )
                        .toggleStyle(.checkbox).font(.caption)
                    }
                    HStack {
                        Spacer()
                        Button("Cancel") { music.cancel() }
                        Button(choice.service == .spotify ? "Find song" : "Find & play") {
                            music.approveSearch(reviewID, in: studio, publicCatalog: publicCatalog)
                        }
                        .buttonStyle(.borderedProminent).tint(Ink.accent)
                    }.controlSize(.small)
                } else {
                    HStack {
                        if music.busy { ProgressView().controlSize(.small) }
                        Text(music.message).font(.caption).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(music.busy ? "Cancel" : music.canRevoke ? "Revoke access" : "Dismiss") {
                            music.cancel()
                        }.controlSize(.small)
                            .help(
                                "Stop further music control. Playback already started can continue in the player."
                            )
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }
}
