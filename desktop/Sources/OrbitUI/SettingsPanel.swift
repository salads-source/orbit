import OrbitCore
import OrbitIPC
import OrbitWhisper
import SwiftUI

public struct SettingsPanel: View {
    @Bindable var studio: Studio
    public init(_ studio: Studio) { self.studio = studio }

    public var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Setting.allCases) { section in
                        let selected = section == studio.setting
                        Button {
                            studio.setting = section
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: section.symbol).frame(width: 16)
                                Text(section.rawValue)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).frame(height: 31)
                            .foregroundStyle(selected ? Ink.accent : .primary)
                            .background(
                                selected ? Ink.accent.opacity(0.115) : .clear,
                                in: RoundedRectangle(cornerRadius: 7)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }.padding(11)
            }.frame(width: 192).background(.thinMaterial)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text(studio.setting.rawValue).font(.title3.weight(.semibold)).padding(.top, Ink.margin)
                    .padding(.horizontal, Ink.margin)
                    .accessibilityAddTraits(.isHeader)
                MessageBar(studio: studio).padding(.horizontal, Ink.margin)
                if studio.setting == .browser {
                    BrowserSetup(studio: studio)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 15) {
                            panel
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(Ink.margin)
                    }.id(studio.setting)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 720, minHeight: 524).background(Ink.surface).tint(Ink.accent)
    }

    @ViewBuilder private var panel: some View {
        switch studio.setting {
        case .general:
            Picker("Appearance", selection: $studio.preferences.appearance) {
                ForEach(Preferences.Appearance.allCases, id: \.self) { appearance in
                    Text(appearance.rawValue.capitalized).tag(appearance)
                }
            }.pickerStyle(.segmented)
            Toggle("Start with floating command bar", isOn: $studio.preferences.showCommandOnLaunch)
                .disabled(studio.preferences.liveStartup != nil)
            if let saved = studio.preferences.liveStartup {
                HStack {
                    Label(
                        saved.listen ? "Live with microphone on launch" : "Live with text on launch",
                        systemImage: saved.listen ? "mic.fill" : "keyboard")
                    Spacer()
                    Button("Turn off automatic Live") { studio.preferences.liveStartup = nil }
                }
            } else {
                Text(
                    "To talk across apps, open the command bar and choose Live. You can also have it start when you open \(Brand.name)."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Show companion annotations", isOn: $studio.preferences.companionOverlay)
            Picker("New agent mode", selection: $studio.preferences.startMode) {
                ForEach([Mode.dryRun, .guide, .autonomous, .background]) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Text(
                "New agents use Automatic. In Background, name a website or app, or ask about the window you’re using. Dry run previews changes. You can still choose a specific target."
            )
            .font(.callout).foregroundStyle(.secondary)
            Divider()
            Button("Show onboarding again") {
                studio.setupStep = 0
                studio.present(.onboarding)
            }
        case .models: ModelEditor(studio: studio)
        case .privacy: PrivacySettings(studio: studio)
        case .permissions:
            BrowserScrollSettings(studio: studio)
            Divider()
            PermissionList(studio: studio)
            Divider()
            Toggle("Allow visual input in Companion", isOn: $studio.preferences.allowVisualInput)
            Text(
                "Visual input can move your pointer. It only runs in the assigned foreground window after your approval. Background agents never use it."
            )
            .font(.callout).foregroundStyle(.secondary)
            Toggle("Make new tasks read-only", isOn: $studio.preferences.readOnly)
            Stepper(
                "Permission expiry · \(studio.preferences.ttlMinutes) min",
                value: $studio.preferences.ttlMinutes, in: 1...1440)
            Text(
                "Orbit asks before consequential actions. Revoke an active grant from that agent’s options."
            )
            .font(.callout).foregroundStyle(.secondary)
        case .agents:
            Toggle(
                "Plan open-ended requests before using the front window",
                isOn: $studio.preferences.planOpenRequests)
            Text(
                "In Automatic, the selected planner can propose a sequence of tools for an unfamiliar request. You review the plan before any window is read. Remote planning needs approval and may incur a charge."
            )
            .font(.callout).foregroundStyle(.secondary)
            Stepper(
                "Concurrent agents · \(studio.preferences.maxTasks)",
                value: $studio.preferences.maxTasks, in: 1...8
            )
            .onChange(of: studio.preferences.maxTasks) { _, _ in studio.configure() }
            Stepper(
                "Maximum steps · \(studio.preferences.maxSteps)",
                value: $studio.preferences.maxSteps, in: 1...100)
            Stepper(
                "Retries · \(studio.preferences.maxRetries)",
                value: $studio.preferences.maxRetries, in: 0...5)
            Stepper(
                "Token budget · \(studio.preferences.maxTokens.formatted())",
                value: $studio.preferences.maxTokens, in: 1000...2_000_000, step: 1000)
            Text(
                "Budgets and permission limits apply to new tasks. Lowering concurrency allows running tasks to finish."
            )
            .font(.callout).foregroundStyle(.secondary)
        case .shortcuts:
            shortcuts(
                "Floating command bar", $studio.preferences.commandShortcut,
                except: studio.preferences.voiceShortcut)
            shortcuts(
                "Push to talk", $studio.preferences.voiceShortcut,
                except: studio.preferences.commandShortcut)
            Divider()
            LabeledContent("Emergency stop", value: "Esc twice")
            Text(
                "Escape works inside Orbit. Allow Input Monitoring in Permissions to listen for the emergency shortcut while other apps are active."
            )
            .font(.callout).foregroundStyle(.secondary)
            if let issue = studio.shortcutIssue { Text(issue).foregroundStyle(.orange) }
        case .storage: StoragePanel(studio: studio)
        case .advanced:
            Toggle("Attempt one restart after engine loss", isOn: $studio.preferences.autoRestart)
            Text(
                "Reconnecting never restarts prior tasks. Emergency stop stays on until you allow new tasks."
            )
            .font(.callout).foregroundStyle(.secondary)
            Divider()
            LabeledContent("Local engine", value: studio.connection.rawValue)
            LabeledContent("IPC protocol", value: "JSON-RPC 2.0 · v\(Brand.protocolVersion)")
            Button("Open local diagnostics") { studio.open(.diagnostics) }
        case .about:
            OrbitMark().frame(width: 56, height: 56)
            Text(Brand.name).font(.title2.weight(.semibold))
            Text("Version " + Brand.version).foregroundStyle(.secondary)
            Text("A local computer-use assistant for macOS. No third-party analytics.")
            Button("Read the local documentation") {
                NSWorkspace.shared.open(studio.config.projectRoot.appendingPathComponent("README.md"))
            }
            Button("Show license") {
                NSWorkspace.shared.open(studio.config.projectRoot.appendingPathComponent("LICENSE"))
            }
        case .browser: BrowserSetup(studio: studio)
        case .voice:
            VoiceSettings(studio: studio)
        case .workflows:
            Text("Review saved workflows and the data access granted to each agent.")
            Button("Open Library") { studio.open(.library) }
        }
    }

    private func shortcuts(
        _ label: String, _ value: Binding<Preferences.Shortcut>,
        except other: Preferences.Shortcut
    ) -> some View {
        Picker(label, selection: value) {
            ForEach(Preferences.Shortcut.allCases, id: \.self) { choice in
                Text(choice.title).tag(choice).disabled(choice == other && choice != .disabled)
            }
        }
    }
}

private struct StoragePanel: View {
    @Bindable var studio: Studio
    @State private var clearHistory = false
    @State private var clearKeys = false
    @State private var reset = false
    @State private var clearWorkflows = false
    var body: some View {
        Stepper(
            "Retain task history · \(studio.preferences.retentionDays) days",
            value: $studio.preferences.retentionDays, in: 1...365
        )
        .onChange(of: studio.preferences.retentionDays) { _, _ in studio.configure() }
        Text(
            "The local engine purges expired history on startup. Images and microphone input are never saved to task history."
        )
        .foregroundStyle(.secondary).font(.callout)
        Divider()
        if let notice = studio.snapshot.recoveryNotice, !notice.isEmpty {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        Button("Delete completed task history…") { clearHistory = true }
            .disabled(studio.connection != .online)
            .confirmationDialog(
                "Delete completed task history and recovery copies? Undo will be unavailable. Items in Orbit Trash will remain.",
                isPresented: $clearHistory, titleVisibility: .visible
            ) {
                Button("Delete history", role: .destructive) {
                    studio.run {
                        try await studio.client.control(.clearHistory)
                        studio.notify("History cleared.")
                    }
                }
            }
        Button("Remove all provider credentials…") { clearKeys = true }.disabled(studio.isTesting)
            .confirmationDialog(
                "Remove all provider credentials from Keychain?", isPresented: $clearKeys
            ) {
                Button("Remove credentials", role: .destructive) {
                    studio.lockCredentials()
                    studio.run {
                        try await studio.credentials.remove()
                        for task in studio.snapshot.tasks where !task.state.isTerminal {
                            studio.control(.revoke, task.id)
                        }
                        studio.notify("Credentials removed and active grants revoked.")
                    }
                }
            }
        Button("Clear saved workflows…") { clearWorkflows = true }
            .disabled(studio.connection != .online)
            .confirmationDialog("Remove all saved workflows?", isPresented: $clearWorkflows) {
                Button("Remove workflows", role: .destructive) {
                    studio.run {
                        _ = try await studio.client.call("clear_workflows", Empty(), as: Empty.self)
                        studio.notify("Workflows removed.")
                    }
                }
            }
        Button("Reset local data…") { reset = true }
            .disabled(
                studio.isTesting || studio.connection != .online
                    || studio.snapshot.tasks.contains(where: { !$0.state.isTerminal })
            )
            .alert("Reset all local data?", isPresented: $reset) {
                Button("Cancel", role: .cancel) {}
                Button("Reset", role: .destructive) {
                    studio.lockCredentials()
                    studio.run {
                        studio.cancelVoice()
                        studio.appleSpeechNetwork = false
                        _ = try await studio.client.call("reset_data", Empty(), as: Empty.self)
                        try await studio.credentials.remove()
                        try await Whisper.removeAllModels()
                        studio.damagedPreferences = false
                        studio.preferences = Preferences()
                        studio.mode = .dryRun
                        studio.target = "demo"
                        studio.address = ""
                        studio.draft = ""
                        studio.verifyText = ""
                        studio.showVerification = false
                        studio.followup = nil
                        studio.activeCommand = nil
                        studio.selected = nil
                        studio.pendingRemote = nil
                        studio.confirmRemote = false
                        studio.labels = ["PUBLIC"]
                        studio.externalLabels = ["PUBLIC"]
                        studio.customPatterns = ""
                        studio.displaySelection = nil
                        studio.displayLayouts.removeAll()
                        studio.displayTitles.removeAll()
                        studio.applicationURL = nil
                        studio.nativeApp = nil
                        studio.nativeName = nil
                        studio.nativeWindowId = nil
                        studio.windows.removeAll()
                        studio.activeScopes.removeAll()
                        studio.pendingLandings.removeAll()
                        studio.runPolicy.removeAll()
                        studio.setupStep = 0
                        studio.configure()
                        studio.present(.onboarding)
                    }
                }
            } message: {
                Text(
                    "This deletes history, credentials, settings, masks, downloaded Whisper models, workflows and recovery snapshots. You will lose the ability to undo recorded file operations. Finish or cancel all agents first."
                )
            }
        Button("Reveal local data folder") {
            NSWorkspace.shared.activateFileViewerSelecting([studio.config.data])
        }
        Button("Export diagnostics…") { studio.open(.diagnostics) }
    }
}

extension Studio {
    func configure() {
        guard connection == .online else { return }
        run { [self] in
            try await client.configure(limit: preferences.maxTasks, retention: preferences.retentionDays)
        }
    }
}
