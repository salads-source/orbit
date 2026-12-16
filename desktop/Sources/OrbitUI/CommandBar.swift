import AppKit
import OrbitCore
import SwiftUI

public struct CommandBar: View {
    @Bindable var studio: Studio
    @FocusState private var focused: Bool
    public init(_ studio: Studio) { self.studio = studio }
    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                OrbitMark().frame(width: 20, height: 20)
                Text(Brand.name).fontWeight(.semibold)
                DragZone().frame(height: 20)
                if studio.preferences.localOnly {
                    Label("Local only", systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
                IconButton("Open workspace", "square.grid.2x2") { studio.open(.agents) }
                IconButton("Close command bar", "xmark") { studio.present(.dismissCommand) }
                    .keyboardShortcut(.cancelAction)
            }
            ConnectionBar(studio: studio)
            MessageBar(studio: studio)
            if studio.microphoneActive { VoiceStatus(studio: studio) }
            HStack(spacing: 12) {
                TextField(
                    studio.followup == nil
                        ? "What would you like to do?"
                        : studio.followupUnavailable
                            ? "Follow-up unavailable" : "Give a follow-up instruction",
                    text: $studio.draft
                )
                .textFieldStyle(.plain)
                .font(.system(size: 18, weight: .regular))
                .accessibilityLabel("Instruction")
                .disabled(studio.followupUnavailable)
                .focused($focused)
                .onAppear { focused = true }
                .onSubmit { if !studio.microphoneActive { studio.submit() } }
                if studio.speaker.active {
                    IconButton("Interrupt speech", "speaker.slash.fill") { studio.speaker.stop() }
                }
                IconButton(
                    studio.microphoneActive ? "Finish dictation" : "Start voice interaction",
                    studio.microphoneActive ? "stop.circle.fill" : "mic.fill",
                    color: studio.microphoneActive ? .red : Ink.accent
                ) { studio.talk() }
                .disabled(
                    studio.emergency || studio.launching
                        || (studio.followupUnavailable && !studio.microphoneActive))

                if studio.launching {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        studio.submit()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 27)).foregroundStyle(Ink.accent)
                    }
                    .disabled(
                        !studio.canDispatch || studio.microphoneActive || studio.followupUnavailable
                            || studio.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .buttonStyle(.plain).accessibilityLabel("Send instruction").help(
                        "Send instruction · Return")
                }
            }
            .padding(.vertical, 3)
            if studio.followup == nil {
                if studio.target.hasPrefix("native:") {
                    HStack {
                        Picker("Window", selection: $studio.nativeWindowId) {
                            Text("Pin current window at start").tag(UUID?.none)
                            ForEach(studio.windows) { window in
                                Text(window.title).lineLimit(1).tag(Optional(window.id))
                            }
                        }
                        IconButton("Refresh windows", "arrow.clockwise") { studio.refreshWindows() }
                    }
                }
                if studio.target.hasPrefix("display:") {
                    HStack {
                        Label("Local observation only", systemImage: "lock")
                        Spacer()
                        Button("Review displays…") { studio.pickingDisplays = true }
                        Button("Release") { studio.releaseDisplays() }
                    }.font(.callout)
                }
                if studio.target == "web" {
                    TextField("Starting URL, e.g. https://example.org", text: $studio.address)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("Starting URL")
                }
                if studio.showVerification {
                    HStack {
                        TextField("Check for text in the final view", text: $studio.verifyText)
                            .textFieldStyle(.roundedBorder)
                            .help("Orbit checks the filtered final view locally. Up to 256 characters.")
                        if studio.offersEarlyCompletion {
                            Toggle("Finish early", isOn: $studio.finishOnMatch)
                                .toggleStyle(.checkbox).fixedSize()
                                .disabled(
                                    studio.verifyText.trimmingCharacters(in: .whitespacesAndNewlines)
                                        .isEmpty
                                )
                                .help(
                                    "End the task without another model call if this text appears after a verified change and stays visible on a fresh check."
                                )
                        }
                        IconButton("Remove text check", "xmark.circle") {
                            studio.verifyText = ""
                            studio.showVerification = false
                        }
                    }
                }
                Divider()
                selectors
            } else {
                HStack {
                    Text(studio.commandAgent?.goal ?? "Follow-up").lineLimit(1).foregroundStyle(
                        .secondary)
                    Spacer()
                    if studio.commandAgent?.requiresRestart != true {
                        Button("New task") { studio.newAgent() }.buttonStyle(.borderless)
                    }
                }
            }
            if let task = studio.commandAgent {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        StatusLabel(state: task.state)
                        Text(task.summary).lineLimit(1).foregroundStyle(.secondary).font(.callout)
                        Spacer(minLength: 0)
                        TaskActions(studio: studio, task: task)
                        IconButton(
                            studio.commandExpanded ? "Collapse history" : "Expand history",
                            studio.commandExpanded ? "chevron.up" : "chevron.down"
                        ) {
                            studio.commandExpanded.toggle()
                        }
                    }
                    if task.requiresRestart == true {
                        NewTaskGuidance(studio: studio, task: task)
                    }
                    if studio.commandExpanded {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(task.goal).fontWeight(.medium)
                                ForEach(Array(task.history.enumerated()), id: \.offset) { item in
                                    Text(item.element).font(.callout)
                                }
                                Text(task.summary).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 145)
                        HStack {
                            if task.canFollowUp {
                                Button("Follow up") { studio.beginFollowup(task) }
                            }
                            Button("Inspect agent") {
                                studio.selected = task.id
                                studio.open(.agents)
                            }
                        }
                    }
                }
                .padding(10).background(Ink.fill, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(width: 646)
        .fixedSize(horizontal: true, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(Ink.border))
        .tint(Ink.accent)
        .sheet(isPresented: $studio.pickingDisplays) { DisplayPicker(studio: studio) }
        .onChange(of: studio.commandExpanded) { _, _ in studio.present(.resizeCommand) }
        .alert("Send this task to a remote model?", isPresented: $studio.confirmRemote) {
            Button("Cancel", role: .cancel) { studio.pendingRemote = nil }
            Button("Allow this task") { studio.submit(allowRemote: true) }
        } message: {
            Text(
                "The instruction, filtered observations and task history for \(studio.remoteTarget) will go to \(studio.remoteRecipients.joined(separator: " and ")). \(studio.remoteImages ? "Sanitised images are enabled." : "Images are off.") Provider charges may apply."
            )
        }
    }

    private var selectors: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(studio.supportedModes) { mode in
                    Button(mode.title, systemImage: mode.symbol) { studio.mode = mode }
                }
            } label: {
                Label(studio.mode.title, systemImage: studio.mode.symbol)
            }.fixedSize().accessibilityLabel("Execution mode")
            Menu {
                Button("Offline demo", systemImage: "play.rectangle") { studio.selectTarget("demo") }
                Button("Isolated browser", systemImage: "globe") { studio.selectTarget("web") }
                Button("Choose application…", systemImage: "macwindow") { studio.chooseApplication() }
                Button("Choose displays…", systemImage: "display") { studio.pickingDisplays = true }
                if let display = studio.displaySelection {
                    Button(display.title) { studio.selectTarget(display.target) }
                }
                if let bundle = studio.nativeApp {
                    Button(studio.nativeName ?? bundle) { studio.selectTarget("native:" + bundle) }
                }
                Divider()
                ForEach(studio.snapshot.bindings) { binding in
                    Button(studio.targetName(binding.target)) { studio.selectTarget(binding.target) }
                }
                Button("Connect Chrome…", systemImage: "rectangle.on.rectangle") {
                    studio.open(.browser)
                }
            } label: {
                Label(studio.targetName(studio.target), systemImage: "scope")
                    .lineLimit(1).truncationMode(.middle)
            }.accessibilityLabel("Target")
            Spacer(minLength: 0)
            Menu {
                Picker("Model provider", selection: $studio.preferences.provider) {
                    ForEach(ProviderKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                Divider()
                Button("Configure models…") { studio.settings(.models) }
            } label: {
                Label(studio.preferences.provider.title, systemImage: "cpu")
            }.fixedSize().accessibilityLabel("Model provider")
            IconButton(
                "Check for text",
                studio.verifyText.isEmpty ? "text.magnifyingglass" : "checkmark.circle.fill"
            ) {
                studio.showVerification = true
            }
            Menu {
                Button("Preview target with offline mock") { studio.submit(localPreview: true) }
                    .disabled(!studio.canDispatch)
                Button("Start live local preview") { studio.submit(livePreview: true) }
                    .disabled(!studio.canDispatch)
                Button("What Orbit sees") { studio.open(.privacy) }
                Button("Privacy settings") { studio.settings(.privacy) }
            } label: {
                Image(systemName: "hand.raised")
            }.fixedSize().accessibilityLabel("Privacy controls")
        }
        .disabled(studio.microphoneActive)
        .menuStyle(.borderlessButton)
        .font(.callout)
    }
}

private struct DragZone: NSViewRepresentable {
    final class Handle: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> NSView { Handle() }
    func updateNSView(_ view: NSView, context: Context) {}
}
