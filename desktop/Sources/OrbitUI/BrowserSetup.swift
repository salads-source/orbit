import OrbitCore
import OrbitIPC
import SwiftUI

private struct Unassign: Encodable, Sendable { let bindingId: String }

private enum ChromeHost {
    static var registered: Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/Google/Chrome/NativeMessagingHosts/org.orbit.tabs.json")
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func register(_ config: EngineConfiguration, remove: Bool) async throws {
        let ok = try await Task.detached {
            let command = Process()
            let script = config.projectRoot.appendingPathComponent("bridge/native_messaging/register.py")
            command.executableURL = config.python
            var arguments = ["-I", "-B", script.path]
            if remove {
                arguments.append("--remove")
            } else if config.bundled {
                arguments += [
                    "--export-extension", config.data.appendingPathComponent("Extension").path,
                ]
            }
            command.arguments = arguments
            command.standardInput = FileHandle.nullDevice
            command.standardOutput = FileHandle.nullDevice
            command.standardError = FileHandle.nullDevice
            try command.run()
            command.waitUntilExit()
            return command.terminationStatus == 0
        }.value
        if !ok {
            throw UserIssue(
                "Chrome registration failed. Check the registration instructions in the README.")
        }
    }
}

struct BrowserSetup: View {
    @Bindable var studio: Studio
    @State private var registered = false
    @State private var running = false
    @State private var remove = false
    private var folder: URL {
        studio.config.bundled
            ? studio.config.data.appendingPathComponent("Extension")
            : studio.config.projectRoot.appendingPathComponent("extension/dist")
    }
    private var built: Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("manifest.json").path)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 7) {
                    Circle().fill(studio.snapshot.browserConnected ? Ink.accent : .secondary)
                        .frame(width: 8, height: 8)
                    Text(
                        studio.snapshot.browserConnected
                            ? "Extension connected" : "Extension disconnected"
                    )
                    .fontWeight(.semibold)
                    Spacer()
                    Text(registered ? "Host registered" : "Host unregistered")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let status = studio.snapshot.browserStatus {
                    if status.profiles > 1 {
                        Label(
                            "Connect only one Chrome profile to use Automatic.", systemImage: "person.2"
                        )
                        .font(.callout).foregroundStyle(.secondary)
                    } else if let version = status.extensionVersion, let current = status.current,
                        let open = status.openSites
                    {
                        let wantsChrome =
                            studio.preferences.openSitesInChrome && !studio.preferences.readOnly
                        HStack(spacing: 15) {
                            Text("Version \(version)").monospacedDigit()
                            Label(
                                current ? "Current tab on" : "Current tab off",
                                systemImage: current ? "checkmark.circle" : "minus.circle")
                            Label(
                                wantsChrome
                                    ? (open ? "New sites in Chrome" : "New sites paused")
                                    : "New sites in private browser", systemImage: "globe")
                        }.font(.callout).foregroundStyle(.secondary)
                        if !open && wantsChrome {
                            Label(
                                "Turn on “Open sites in new tabs” in the extension to use Chrome. Retry the command after setup.",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.callout).foregroundStyle(.orange)
                        }
                    } else {
                        Label(
                            "Update registration and reload Orbit in chrome://extensions to enable Automatic.",
                            systemImage: "arrow.clockwise"
                        )
                        .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if !studio.snapshot.bindings.isEmpty {
                    Caption("Assigned tabs")
                    ForEach(studio.snapshot.bindings) { binding in
                        let usage = studio.tabUsage(binding)
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(binding.origin).lineLimit(1).truncationMode(.middle)
                                HStack(spacing: 5) {
                                    Text(usage.label).fontWeight(.semibold).fixedSize()
                                    Text("·  Window \(binding.windowId)  ·  Tab \(binding.tabId)")
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }.font(.caption)
                            }
                            Spacer()
                            if case .occupied = usage {
                                Button("Inspect") { studio.inspectOwner(binding) }
                                    .help("View the task using this tab")
                                    .accessibilityLabel("Inspect task on tab \(binding.tabId)")
                            } else {
                                Button("Use tab") { studio.newAgent(for: binding) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(usage.issue != nil || !studio.canDispatch)
                                    .help(usage.issue ?? "Open an empty task on this tab")
                            }
                            Button("Release") {
                                studio.run {
                                    _ = try await studio.client.call(
                                        "unassign",
                                        Unassign(bindingId: binding.id), as: Empty.self)
                                }
                            }
                        }
                    }
                }
                Divider()
                InstructionRow(
                    "1.circle", "Register the local bridge",
                    studio.config.bundled
                        ? "Registration connects Chrome for this user and exports the unpacked extension to Orbit’s Application Support folder."
                        : "Let Chrome connect to this copy of Orbit. Registration is for your macOS account only."
                )
                HStack {
                    Button(registered ? "Update registration" : "Register bridge") { setHost(false) }
                    if registered { Button("Remove…") { remove = true } }
                    if running { ProgressView().controlSize(.small) }
                }
                .disabled(running || studio.isTesting)
                .confirmationDialog("Remove Orbit’s Chrome registration?", isPresented: $remove) {
                    Button("Remove registration", role: .destructive) { setHost(true) }
                }
                InstructionRow(
                    "2.circle", "Load the extension",
                    "Open chrome://extensions in Chrome. Turn on Developer mode, choose Load unpacked and select the folder revealed below."
                )
                if built {
                    Button("Reveal extension folder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                } else {
                    Text(
                        studio.config.bundled
                            ? "Register the bridge first to export the extension."
                            : "Run make build to create extension/dist."
                    ).font(.callout).foregroundStyle(
                        .secondary)
                }
                InstructionRow(
                    "3.circle", "Start from the command bar",
                    "Enable “Use current tab” in the extension once. With Chrome in front, open the bar and give an Automatic command. You can switch apps after Orbit pins the tab. To choose a different tab explicitly, assign it in the extension and use it here."
                )
                Toggle(
                    "Open named websites in new Chrome tabs", isOn: $studio.preferences.openSitesInChrome
                )
                Text(
                    "Enable “Open sites in new tabs” in the extension too. Background commands will open an inactive tab using this profile’s sign-ins. Leave this off for a fresh, isolated browser."
                ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(
                    "To pause instead of releasing the tab when you interact with it, turn on “Keep assigned when I use this page” in the extension. Inspect the task before resuming."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(
                    "Closing the tab, dismissing Chrome’s debugger notice or interrupting a change or recording can end the assignment."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Keep isolated Playwright windows headless", isOn: $studio.preferences.headless)
                Toggle(
                    "Keep new websites ready for follow-ups", isOn: $studio.preferences.keepWebsiteReady)
                Text(
                    "After a verified Automatic command, the private browser stays open for up to two minutes. Give the next instruction in the bar or choose Done. A fixed text check ends the task immediately."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle(
                    "Accept a first redirect to www for a bare website name",
                    isOn: $studio.preferences.allowWwwRedirect
                )
                .help(
                    "For example, example.org can initially open at www.example.org. Explicit URLs, protected sites and later navigation stay on one exact origin."
                )
            }.padding(Ink.margin).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { registered = !studio.isTesting && ChromeHost.registered }
    }

    private func setHost(_ remove: Bool) {
        guard !studio.isTesting else { return }
        running = true
        studio.run {
            defer { running = false }
            try await ChromeHost.register(studio.config, remove: remove)
            registered = ChromeHost.registered
            studio.notify(remove ? "Registration removed." : "Orbit’s Chrome bridge is registered.")
        }
    }
}
