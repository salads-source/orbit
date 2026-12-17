import OrbitCore
import SwiftUI

private extension View {
    @ViewBuilder func setupControl(_ name: String, studio: Studio) -> some View {
        if studio.isTesting {
            self.accessibilityIdentifier(name)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { bounds in
                    studio.setupBounds[name] = bounds
                }
        } else {
            self.accessibilityIdentifier(name)
        }
    }
}

public struct Onboarding: View {
    @Bindable var studio: Studio
    public init(_ studio: Studio) { self.studio = studio }
    private let pages = [
        "Welcome to " + Brand.name, "Choose how you work", "Select a planner",
        "Decide what leaves your Mac", "Choose system access", "Work in Chrome",
        "Set privacy preferences", "Try a safe demonstration",
    ]
    private var index: Int { studio.setupStep }
    var demo: Agent? { studio.snapshot.tasks.first { $0.id == studio.demoID } }

    public var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                OrbitMark().frame(width: 35, height: 35)
                Text(Brand.name).font(.system(size: 19, weight: .semibold, design: .rounded))
                Spacer()
                Text("\(index + 1) of \(pages.count)").font(.caption.monospacedDigit()).foregroundStyle(
                    .secondary)
            }
            ProgressView(value: Double(index + 1), total: Double(pages.count))
                .controlSize(.small).accessibilityLabel("Setup progress")
            Text(pages[index]).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            MessageBar(studio: studio)
            if index == 5 {
                BrowserSetup(studio: studio)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        content
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }.id(index)
            }
            Divider()
            HStack {
                if index > 0 {
                    Button("Back") { studio.setupStep -= 1 }.setupControl("setup.back", studio: studio)
                }
                if index < pages.count - 1 {
                    Button("Skip setup") { finish() }.buttonStyle(.borderless)
                        .setupControl("setup.skip", studio: studio)
                }
                Spacer()
                Button(index == pages.count - 1 ? "Open " + Brand.name : "Continue") {
                    if index == pages.count - 1 { finish() } else { studio.setupStep += 1 }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .setupControl("setup.continue", studio: studio)
            }
        }
        .padding(30)
        .frame(minWidth: 570, minHeight: 540)
        .background(Ink.content).tint(Ink.accent)
    }

    @ViewBuilder var content: some View {
        switch index {
        case 0:
            Text(
                "Start with a voice or text command. Name a website or app, or ask about the window you’re using."
            )
            .font(.system(size: 15)).lineSpacing(4)
            InstructionRow(
                "eye", "Preview first",
                "New tasks start in Dry run. You can inspect an action without executing it.")
            InstructionRow(
                "lock", "Local by default",
                "The offline mock runs without credentials. Remote providers require explicit approval.")
            InstructionRow(
                "stop.circle", "You stay in control",
                "Stop from the menu bar or press Escape twice inside Orbit. Global Escape needs Input Monitoring."
            )
        case 1:
            InstructionRow(
                Mode.guide.symbol, "Guide", "Ask questions or highlight a target without changing it.")
            InstructionRow(
                Mode.companion.symbol, "Companion",
                "Work with one chosen native app and pause when you take over.")
            InstructionRow(
                Mode.background.symbol, "Background",
                "Choose Automatic to start from a command. Keep using your Mac while Orbit works in its own browser, a fixed Chrome tab or a supported app."
            )
            InstructionRow(
                Mode.autonomous.symbol, "Autonomous",
                "Start a fresh browser context without copying cookies from your profile.")
        case 2: ModelEditor(studio: studio, includeDecision: false)
        case 3:
            InstructionRow(
                "hand.raised", "Local filtering",
                "Orbit filters visible text and optional images locally. Automatic detection can miss private information. Add masks before sharing sensitive views."
            )
            InstructionRow(
                "network", "Model requests",
                "If you choose a remote model, it can receive the instruction, filtered observations and recent context. Its terms and usage costs apply."
            )
            InstructionRow(
                "mic", "Voice input",
                "Speech stays on this Mac unless you separately allow Apple network recognition for the session. A sent transcript becomes a task instruction."
            )
            InstructionRow(
                "internaldrive", "Stored locally",
                "Credentials belong in Keychain. A local journal stores filtered action records. Remove them in Storage settings."
            )
            InstructionRow(
                "globe", "Browser traffic",
                "Local-only model settings do not block a chosen website from contacting its own servers."
            )
        case 4: PermissionList(studio: studio)
        case 6: PrivacySettings(studio: studio, compact: true)
        default:
            ConnectionBar(studio: studio)
            Text(
                "Search a synthetic page using the offline mock. Preview the first step or run the full interaction inside an isolated browser."
            )
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Preview first step") { studio.submit(demo: true) }
                    .setupControl("setup.preview", studio: studio)
                Button("Run offline demo", systemImage: "play.fill") {
                    studio.submit(demo: true, executeDemo: true)
                }.buttonStyle(.borderedProminent)
                    .setupControl("setup.run", studio: studio)
            }.disabled(!studio.canDispatch || demo?.active == true)
            if let demo {
                StatusLabel(state: demo.state)
                Text(demo.summary).textSelection(.enabled)
                ForEach(Array(demo.history.enumerated()), id: \.offset) { item in
                    ActionLabel(event: item.element)
                }
            }
        }
    }

    private func finish() {
        studio.preferences.onboarded = true
        if studio.preferences.showCommandOnLaunch {
            studio.newAgent()
        } else {
            studio.target = "automatic"
            studio.adjustMode()
            studio.open(.agents)
        }
    }
}
