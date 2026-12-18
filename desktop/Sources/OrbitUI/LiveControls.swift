import OrbitCore
import SwiftUI

/// Keep consent and the moving parts of a Live session on its own surface.
/// Present no screen text or window thumbnail until the user expands it.
struct LiveControls: View {
    @Bindable var studio: Studio
    @State private var listen = true
    @State private var observe = true
    @State private var image = false
    @State private var lookup = true
    @State private var findSong = false
    @State private var share = false
    @State private var remember = false
    @State private var expanded = false
    private var live: LiveSession { studio.live }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if live.reviewing {
                startup.onAppear {
                    if let saved = studio.preferences.liveStartup {
                        remember = true
                        listen = saved.listen
                        observe = saved.window
                        image = saved.image
                        lookup = saved.lookup
                    }
                    share = false
                    findSong = false
                }
            }
            if live.active {
                running
                if studio.documents.visible { DocumentOpeningPane().environment(studio) }
                if studio.reader.visible { PDFReaderPane().environment(studio) }
                if studio.liveFiles.visible { LiveFilesPane().environment(studio) }
                if studio.localAudio.showing { LocalAudioPane().environment(studio) }
                if studio.music.visible { MusicPlaybackPane().environment(studio) }
                if live.search != nil || !live.choices.isEmpty { results }
            }
        }
        .onGeometryChange(for: Int.self) {
            Int($0.size.height.rounded(.up))
        } action: { _ in
            studio.present(.resizeCommand)
        }
    }

    private var startup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Say what you’d like to do").font(.headline)
            Text(
                "Finish a phrase or type a request. While Ready, follow-ups stay with that window even if you switch apps. Websites open in a fresh browser. If you ask to play, Live can follow visible arrow cues for up to two minutes."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Keep listening on this Mac between requests", isOn: $listen)
                .accessibilityIdentifier("live.listen")
            Toggle("Read the front app’s window locally with Accessibility", isOn: $observe)
            if observe && !studio.isTesting && MacPermission.screen.granted {
                Toggle("Include filtered window images in the local preview", isOn: $image)
                    .padding(.leading, 20)
            }
            if live.canLookUp(studio) {
                Toggle("Look up public site and game names with Bing and GitHub", isOn: $lookup)
            }
            if !studio.preferences.readOnly,
                !studio.preferences.excludedApps.contains(MusicService.spotify.bundle)
            {
                Toggle("Open Spotify and find my next named song. Ask before playing.", isOn: $findSong)
                    .accessibilityIdentifier("live.spotify.search")
                    .help(
                        "Once this session, send only the song and artist you name to Spotify for search. This choice isn’t saved."
                    )
            }
            if live.canShare(studio) {
                Toggle(
                    "Allow requests with filtered public text to \(studio.remoteRecipients.joined(separator: ", ")) during Live",
                    isOn: $share
                )
                .fixedSize(horizontal: false, vertical: true)
                Text("Paid model calls may apply. With this off, each remote request needs approval.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Toggle("Start Live when I open \(Brand.name)", isOn: $remember)
                .help(
                    "Reopen the command bar with these local settings. Model sharing, folders and playback are approved separately each session."
                )
            HStack {
                Text("End Live or press Esc twice to stop.")
                    .foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("Cancel") { live.reviewing = false }
                Button(listen ? "Start Live" : "Start with text") {
                    live.start(
                        studio, listen: listen, window: observe, image: observe && image,
                        lookup: lookup, shareText: share, remember: remember)
                    if findSong && live.active { studio.music.allowNextSpotifySearch(in: studio) }
                    findSong = false
                }
                .buttonStyle(.borderedProminent).disabled(!studio.canDispatch)
                .setupControl("live.begin", studio: studio)
                .keyboardShortcut(.return, modifiers: [.command])
            }
        }
        .padding(13)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 13))
    }

    @ViewBuilder private var running: some View {
        let observation = live.observation
        HStack(spacing: 12) {
            if live.windowEnabled {
                Button {
                    expanded.toggle()
                } label: {
                    Label(
                        observation.status.isEmpty ? "Window access" : observation.status,
                        systemImage: expanded ? "eye.fill" : "eye"
                    )
                    .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain).help("Inspect the filtered local window")
                if !studio.isTesting && !observation.active {
                    Button(MacPermission.accessibility.granted ? "Retry window" : "Allow window access")
                    {
                        let session = live.id
                        Task {
                            if !MacPermission.accessibility.granted {
                                await MacPermission.accessibility.request()
                            }
                            if live.active, live.id == session { observation.start(studio) }
                        }
                    }
                }
            } else {
                Label(studio.automaticAppHint ?? "Window preview off", systemImage: "eye.slash")
                    .lineLimit(1).truncationMode(.tail)
                    .help("Window preview is off. Name an app to work in its window instead.")
            }
            Spacer(minLength: 0)
            if !live.sharing.isEmpty {
                Label(studio.preferences.provider.title, systemImage: "arrow.up.right.circle")
                    .help(live.sharing.joined(separator: ", "))
            } else if !studio.remoteRecipients.isEmpty {
                Label("Ask before sharing", systemImage: "hand.raised")
            }
            if !studio.listeningContinuously {
                Button("Turn on mic") { live.unmute(studio) }
            }
            LiveActivityButton(studio: studio).id(live.id)
        }
        .font(.callout).foregroundStyle(.secondary)
        if live.appWindow.engaged {
            HStack {
                Label(live.appWindow.message, systemImage: "macwindow")
                    .lineLimit(2).foregroundStyle(live.appWindow.ready ? Ink.accent : .secondary)
                Spacer()
                if live.appWindow.opening == nil {
                    Button("Release window") { live.appWindow.clear(studio) }
                        .controlSize(.small)
                        .disabled(studio.launching)
                }
            }.font(.callout)
        }
        if expanded && live.windowEnabled {
            if let preview = observation.preview {
                HStack(alignment: .top, spacing: 10) {
                    if let image = preview.image {
                        Thumbnail(image: image).id(preview.id).frame(width: 165, height: 90)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(preview.app) · Local only · \(preview.regions.count) masks").font(
                            .caption.bold())
                        ScrollView {
                            Text(
                                preview.elements.lazy.map(\.text).filter { !$0.isEmpty }.prefix(32)
                                    .joined(separator: "  ·  ")
                            )
                            .frame(maxWidth: .infinity, alignment: .leading).font(.callout)
                        }.frame(maxHeight: 84)
                    }
                }
                .padding(10).background(.quinary, in: RoundedRectangle(cornerRadius: 10))
            } else {
                Text("No window data is being held. Browser content uses separate tab permissions.")
                    .foregroundStyle(.secondary).font(.caption)
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let choice = live.choices.first, case .lookUp(let name, let play) = choice.action {
                Text(
                    live.offeringWebsiteInstead
                        ? "No installed app named “\(name)”. Look for a website?"
                        : play ? "Is “\(name)” a public game?" : "Is “\(name)” a public website?"
                )
                .fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Text(
                    live.offeringWebsiteInstead
                        ? "Send only this name to Bing and GitHub. You’ll choose the site before Orbit opens it."
                        : play
                            ? "Send this name to Bing and GitHub. Orbit can open an exact match and follow arrow cues."
                            : "Send this name to Bing and GitHub. Orbit can open an exact match in a fresh browser window."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Edit request") { live.cancelLookup(studio, clearDraft: false) }
                    Spacer()
                    Button("Cancel") { live.cancelLookup(studio) }
                    Button(play ? "Look up game" : "Look up site") {
                        live.choose(choice, in: studio)
                    }
                    .buttonStyle(.borderedProminent).tint(Ink.accent)
                    .accessibilityIdentifier("live.approveLookup")
                }.controlSize(.small)
            } else {
                HStack {
                    if let name = live.search {
                        Text("Looking up \(name)…")
                    } else {
                        Text(
                            live.offeringWebsiteInstead
                                ? "Choose a website for this request"
                                : "Which public site should I open?"
                        ).fontWeight(.medium)
                    }
                    Spacer()
                    Button("Cancel") { live.cancelLookup(studio) }
                }
                ForEach(live.choices) { choice in
                    if case .open(let site) = choice.action {
                        Button {
                            live.choose(choice, in: studio)
                        } label: {
                            Label(site.url, systemImage: "globe").lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(.link).help(site.url)
                    }
                }
            }
        }.padding(11).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 11))
    }
}
