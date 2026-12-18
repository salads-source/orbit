import AppKit
import OrbitCore
import SwiftUI

public struct CommandBar: View {
    @Bindable var studio: Studio
    var fieldEditor: () -> NSTextView? = {
        (NSApp.currentEvent?.window ?? NSApp.keyWindow)?.firstResponder as? NSTextView
    }
    @FocusState private var focused: Bool
    @State private var composingReturn = false
    private var listening: Bool { studio.listeningContinuously }
    private var prompt: String {
        if studio.live.active { return "Ask about this window, open a document or start a task…" }
        if studio.arrows.busy { return "Waiting for the page…" }
        if studio.arrows.grant != nil { return "One direction at a time · Left, right, up or down" }
        if studio.orderedRun != nil { return "Pause, resume or cancel this command…" }
        if studio.followup != nil {
            return studio.followupUnavailable ? "Follow-up unavailable" : "Give a follow-up instruction"
        }
        if studio.target == "automatic" {
            return studio.commandAgent?.awaitingInstruction == true
                ? "Give the next instruction or name another destination…"
                : "Ask about this window, open an app or find a file…"
        }
        return "What would you like to do?"
    }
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
                if studio.live.active {
                    Button {
                        studio.toggleLive()
                    } label: {
                        Label("End Live", systemImage: "stop.circle.fill")
                    }.tint(.red).buttonStyle(.bordered).setupControl("live.end", studio: studio)
                } else if !studio.live.reviewing {
                    Button {
                        studio.toggleLive()
                    } label: {
                        Label("Live", systemImage: "waveform.circle.fill")
                    }.buttonStyle(.borderedProminent).disabled(!studio.canDispatch)
                        .accessibilityLabel("Start Live").setupControl("live.offer", studio: studio)
                        .help("Talk or type across apps and websites")
                }
                if !studio.live.active && !studio.live.reviewing && studio.target == "automatic"
                    && studio.followup == nil && studio.orderedRun == nil
                {
                    Menu {
                        if studio.preferences.provider != .mock && studio.preferences.provider != .apple
                        {
                            Button("Plan with \(studio.preferences.provider.title)…") {
                                studio.suggestOutline()
                            }
                        }
                        Button("Plan on this Mac") { studio.suggestOutline(onDevice: true) }
                    } label: {
                        Label("Plan", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .menuStyle(.borderlessButton).fixedSize().font(.callout)
                    .help(
                        "Review a suggested sequence of files, apps and websites. Use Background mode for multi-app work."
                    )
                    .disabled(
                        !studio.canDispatch || studio.draft.isEmpty || studio.mode == .dryRun
                            || studio.inquiry != nil || studio.microphoneActive
                            || studio.arrows.turn != nil)
                }
                IconButton("Open workspace", "square.grid.2x2") { studio.open(.agents) }
                IconButton("Close command bar", "xmark") { studio.present(.dismissCommand) }
                    .keyboardShortcut(.cancelAction)
            }
            ConnectionBar(studio: studio)
            MessageBar(studio: studio)
            if studio.live.active || studio.live.reviewing { LiveControls(studio: studio) }
            ArrowBar(studio: studio)
            if studio.microphoneActive || listening { VoiceStatus(studio: studio) }
            HStack(spacing: 12) {
                TextField("", text: $studio.draft, axis: .vertical)
                    .lineLimit(1...3)
                    .textFieldStyle(.plain)
                    .overlay(alignment: .leading) {
                        if studio.draft.isEmpty {
                            Text(prompt)
                                .foregroundStyle(.primary.opacity(0.82))
                                .lineLimit(1)
                                .padding(.leading, 2)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .font(.system(size: 18, weight: .regular))
                    .accessibilityLabel("Instruction")
                    .accessibilityHint(prompt)
                    .help(
                        studio.inquiry == nil
                            ? "Return to send · Shift-Return for a new line"
                            : "Close the review to edit this instruction."
                    )
                    .disabled(
                        studio.followupUnavailable || studio.inquiry != nil || studio.live.reviewing
                            || studio.liveToolReview || !studio.live.choices.isEmpty
                            || studio.arrows.review != nil
                    )
                    .focused($focused)
                    .onAppear { focused = true }
                    .onKeyPress(.return, phases: [.down, .repeat]) { key in
                        // AppKit can finish an input method's marked text and
                        // call onSubmit in the same event. Let it commit only.
                        let editor = fieldEditor()
                        composingReturn = editor?.hasMarkedText() == true
                        guard !composingReturn else { return .ignored }
                        guard key.modifiers.subtracting(.capsLock) == .shift else {
                            return key.phase == .repeat ? .handled : .ignored
                        }
                        guard let editor, editor.isFieldEditor else { return .handled }
                        editor.insertNewlineIgnoringFieldEditor(nil)
                        return .handled
                    }
                    .onSubmit {
                        guard !composingReturn, !studio.microphoneActive || listening else { return }
                        studio.submit()
                    }
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { _ in
                        studio.present(.resizeCommand)
                    }
                if studio.speaker.active {
                    IconButton("Interrupt speech", "speaker.slash.fill") { studio.speaker.stop() }
                }
                if studio.live.active {
                    IconButton(
                        listening ? "Mute microphone" : "Listen between requests",
                        listening ? "mic.fill" : "mic.slash"
                    ) { studio.talk() }
                } else if !studio.live.reviewing {
                    voiceControls
                }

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
                        !studio.canDispatch || (studio.microphoneActive && !listening)
                            || studio.live.reviewing
                            || studio.liveToolReview || !studio.live.choices.isEmpty
                            || studio.inquiry != nil
                            || studio.arrows.busy || studio.arrows.review != nil
                            || studio.followupUnavailable
                            || studio.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .buttonStyle(.plain).accessibilityLabel("Send instruction").help(
                        "Send instruction · Return")
                }
            }
            .padding(.vertical, 3)
            if let run = studio.destinations {
                DestinationProgress(studio: studio, run: run)
            }
            if !studio.live.active && !studio.live.reviewing && studio.orderedRun == nil
                && studio.followup == nil
            {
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
            } else if studio.followup != nil {
                HStack {
                    Text(studio.commandAgent?.goal ?? "Follow-up").lineLimit(1).foregroundStyle(
                        .secondary)
                    Spacer()
                    if studio.arrows.turn == nil && studio.commandAgent?.target == "web" {
                        enableArrows
                    }
                    if studio.commandAgent?.requiresRestart != true {
                        Button("New task") { studio.newAgent() }.buttonStyle(.borderless)
                    }
                }
            }
            if let review = studio.inquiry {
                InquiryPane(studio: studio, review: review)
            } else if let preview = studio.routePreview {
                HStack(alignment: .top) {
                    Image(systemName: "eye").foregroundStyle(Ink.accent)
                    VStack(alignment: .leading, spacing: 7) {
                        Text(preview).font(.callout).lineLimit(5).fixedSize(
                            horizontal: false, vertical: true)
                        if studio.canShowRunningApplication {
                            Button("Show app", systemImage: "macwindow") {
                                studio.showRunningApplication()
                            }
                        }
                        if studio.previewingWebsite && studio.mode == .dryRun {
                            Button("Run in Background", systemImage: "play.fill") {
                                studio.mode = .background
                                studio.submit()
                            }.disabled(!studio.canDispatch || studio.microphoneActive)
                                .help(
                                    "Use this command in Background mode and review any requested access"
                                )
                        }
                    }
                    Spacer(minLength: 0)
                    IconButton("Dismiss preview", "xmark") { studio.routePreview = nil }
                }.padding(10).background(Ink.fill, in: RoundedRectangle(cornerRadius: 10))
            } else if let task = studio.commandAgent {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        if task.followingCues == true {
                            Label("Following arrows", systemImage: "arrowkeys").foregroundStyle(
                                Ink.accent)
                        } else {
                            StatusLabel(state: task.state, ready: task.awaitingInstruction == true)
                        }
                        Text(task.summary).lineLimit(1).foregroundStyle(.secondary).font(.callout)
                        Spacer(minLength: 0)
                        if studio.orderedRun == nil { TaskActions(studio: studio, task: task) }
                        IconButton(
                            studio.commandExpanded ? "Collapse history" : "Expand history",
                            studio.commandExpanded ? "chevron.up" : "chevron.down"
                        ) {
                            studio.commandExpanded.toggle()
                        }
                    }
                    if studio.target == "automatic" {
                        HStack(spacing: 6) {
                            let ready = task.awaitingInstruction == true
                            let name = studio.targetName(task.target, task: task)
                            Label(
                                ready ? "Next instruction stays on \(name)" : name,
                                systemImage: task.mode.symbol
                            )
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(
                                .middle)
                            Spacer(minLength: 0)
                            if ready && studio.followup == nil && studio.arrows.turn == nil
                                && task.arrowEligible == true
                            {
                                Button("Arrows…", systemImage: "arrowkeys") {
                                    studio.arrows.request(studio)
                                }
                                .disabled(!studio.arrows.canRequest(studio))
                                .accessibilityLabel("Enable arrow controls")
                                .help("Send directions to this page by typing or speaking.")
                            }
                            if studio.readyWorkspace == task.id && task.state.isTerminal {
                                Button("New task") { studio.newAgent() }.buttonStyle(.borderless)
                            }
                        }
                    }
                    if task.requiresRestart == true {
                        NewTaskGuidance(studio: studio, task: task)
                    }
                    if studio.commandExpanded {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(task.goal).fontWeight(.medium)
                                ForEach(task.activityRows) { row in
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(row.event).font(.callout)
                                        if let source = row.source {
                                            Spacer(minLength: 0)
                                            Text(source.title).font(.caption).foregroundStyle(.secondary)
                                                .multilineTextAlignment(.trailing)
                                                .fixedSize(horizontal: true, vertical: false)
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                                Text(task.summary).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 145)
                        HStack {
                            if task.canFollowUp, studio.orderedRun == nil {
                                Button("Follow up") { studio.beginFollowup(task) }
                            }
                            Button("Inspect agent") {
                                studio.selected = task.id
                                studio.open(.agents)
                            }
                            if studio.target == "automatic", studio.eligibleResult(task.id) != nil,
                                studio.orderedRun == nil, studio.draft.isEmpty
                            {
                                Button("Draft from result…") {
                                    studio.offerDraftFromResult(
                                        task.id,
                                        request: "Write an unsent email using the reviewed result.")
                                }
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
        .onChange(of: studio.live.active) { _, _ in
            studio.present(.resizeCommand); focused = true
        }
        .onChange(of: studio.live.reviewing) { _, _ in studio.present(.resizeCommand) }
        .onChange(of: studio.arrows.review != nil) { _, showing in
            studio.present(.resizeCommand)
            if !showing { focused = true }
        }
        .onChange(of: studio.arrows.grant != nil) { _, _ in studio.present(.resizeCommand) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
            studio.arrows.stop(studio)
        }
        .onDisappear { studio.arrows.stop(studio) }
        .onChange(of: studio.inquiry != nil) { _, _ in studio.present(.resizeCommand) }
        .onChange(of: studio.destinations?.phase) { _, _ in studio.present(.resizeCommand) }
        .onChange(of: studio.destinations?.index) { _, _ in studio.present(.resizeCommand) }
        .alert(studio.targetReviewTitle, isPresented: $studio.confirmRemote) {
            Button("Cancel", role: .cancel) { studio.declineRemote() }
            Button("Allow this task") { studio.submit(allowRemote: true) }
        } message: {
            Text(studio.targetReviewMessage)
        }
    }

    private var voiceControls: some View {
        HStack(spacing: 5) {
            if !listening {
                IconButton(
                    studio.cloudVoice.awaitingSend
                        ? "Cancel dictation"
                        : studio.microphoneActive
                            ? "Finish dictation"
                            : studio.cloudVoice.enabled
                                ? "Record for OpenAI" : "Start voice interaction",
                    studio.microphoneActive ? "stop.circle.fill" : "mic.fill",
                    color: studio.microphoneActive ? .red : Ink.accent
                ) { studio.talk() }
                .disabled(
                    studio.emergency || studio.launching || studio.arrows.busy
                        || studio.arrows.review != nil
                        || (studio.followupUnavailable && !studio.microphoneActive))
            }
            IconButton(
                listening ? "End continuous voice session" : "Listen continuously",
                listening ? "stop.circle.fill" : "waveform.circle",
                color: listening ? .red : Ink.accent
            ) {
                studio.toggleVoiceSession()
            }
            .disabled(
                !listening
                    && (!studio.canDispatch || studio.microphoneActive || studio.followupUnavailable
                        || studio.cloudVoice.enabled || studio.arrows.review != nil
                        || (studio.arrows.grant != nil && !studio.canListenBetweenTurns))
            )
            .alert("Keep listening between commands?", isPresented: $studio.listeningReview) {
                Button("Cancel", role: .cancel) {}
                Button("Allow and start") {
                    studio.preferences.continuousVoice = true
                    studio.toggleContinuousListening()
                }
            } message: {
                Text(
                    "The microphone can pick up other people. Clear final phrases can start tasks when automatic sending is enabled. Say “stop listening” or close the bar to stop. Review prompts still need a click. Change this preference in Voice settings."
                )
            }
        }
    }

    private var enableArrows: some View {
        Button("Enable arrow controls…", systemImage: "arrowkeys") { studio.arrows.request(studio) }
            .disabled(!studio.arrows.canRequest(studio))
            .help(
                "Clear the draft on a writable, unmasked isolated Ready page. Use local voice or type.")
    }

    private var selectors: some View {
        let automaticHint = studio.automaticAppHint
        return HStack(spacing: 10) {
            Group {
                Menu {
                    ForEach(studio.supportedModes) { mode in
                        Button(mode.title, systemImage: mode.symbol) { studio.mode = mode }
                    }
                } label: {
                    Label(studio.mode.title, systemImage: studio.mode.symbol)
                }.fixedSize().accessibilityLabel("Execution mode")
                Menu {
                    Button("Automatic", systemImage: "wand.and.stars") {
                        studio.selectTarget("automatic")
                    }
                    Toggle(
                        "Show new isolated browser windows",
                        isOn: Binding(
                            get: { !studio.preferences.headless },
                            set: { studio.preferences.headless = !$0 })
                    )
                    .help(
                        "Applies to newly opened isolated sites. Existing workspaces stay as they are.")
                    Divider()
                    Button("Offline demo", systemImage: "play.rectangle") { studio.selectTarget("demo") }
                    Button("Isolated browser", systemImage: "globe") { studio.selectTarget("web") }
                    Button("Choose application…", systemImage: "macwindow") {
                        studio.chooseApplication()
                    }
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
                    if let hint = automaticHint {
                        // macOS menu labels can discard sibling Text views.
                        Label("Automatic · \(hint)", systemImage: "wand.and.stars")
                            .lineLimit(1).truncationMode(.tail)
                            .help("Unnamed commands use the front app. Name an app to work elsewhere.")
                    } else {
                        Label(
                            studio.targetName(studio.target),
                            systemImage: studio.target == "automatic" ? "wand.and.stars" : "scope"
                        )
                        .lineLimit(1).truncationMode(.middle)
                    }
                }.accessibilityLabel("Target")
                    .accessibilityValue(automaticHint ?? studio.targetName(studio.target))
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
            }.disabled(studio.microphoneActive || studio.arrows.turn != nil)
            Menu {
                if studio.arrows.turn == nil {
                    enableArrows
                } else {
                    Button("Turn off arrow controls") { studio.arrows.stop(studio) }
                }
                Divider()
                Group {
                    Button("Preview target with offline mock") { studio.submit(localPreview: true) }
                        .disabled(!studio.canDispatch)
                    Button("Start live local preview") { studio.submit(livePreview: true) }
                        .disabled(!studio.canDispatch)
                    Button("What Orbit sees") { studio.open(.privacy) }
                    Button("Scroll permissions…") { studio.settings(.permissions) }
                    Button("Privacy settings") { studio.settings(.privacy) }
                }.disabled(studio.microphoneActive || studio.arrows.turn != nil)
            } label: {
                Image(systemName: "hand.raised")
            }.fixedSize().accessibilityLabel("Privacy controls").help(
                "Arrow controls, previews and privacy")
        }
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
