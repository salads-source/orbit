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
                if !studio.snapshot.bindings.isEmpty {
                    Caption("Assigned tabs")
                    ForEach(studio.snapshot.bindings) { binding in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(binding.origin).lineLimit(1).truncationMode(.middle)
                                Text("Window \(binding.windowId)  ·  Tab \(binding.tabId)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Use tab") {
                                studio.newAgent()
                                studio.selectTarget(binding.target)
                                studio.mode = .background
                            }.buttonStyle(.borderedProminent)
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
                    "3.circle", "Choose a tab",
                    "Open the Orbit extension on a permitted website and assign the tab. The assignment stays with that tab and origin when you switch windows."
                )
                Text(
                    "Chrome shows its own debugger notice. Closing the tab or detaching the debugger stops access. Assign a new target explicitly to continue."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Keep isolated Playwright windows headless", isOn: $studio.preferences.headless)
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
