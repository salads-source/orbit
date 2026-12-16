import OrbitCapture
import OrbitCore
import SwiftUI

struct PrivacySettings: View {
    @Bindable var studio: Studio
    @State private var newOrigin = ""
    @State private var confirmRemote = false
    @State private var confirmImages = false
    @State private var categoryToDisable: String?
    @State private var disableCategory = false
    @State private var custom = ""
    var compact = false
    private let categories = [
        ("email", "Email addresses"), ("phone", "Telephone numbers"),
        ("government", "Government identifiers and Singapore NRIC"),
        ("card", "Payment cards"), ("financial", "Financial information"),
        ("password", "Password fields"), ("secret", "Authentication secrets"),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Toggle(
                "Local-only models",
                isOn: Binding(
                    get: { studio.preferences.localOnly },
                    set: {
                        if $0 {
                            studio.preferences.localOnly = true
                            studio.externalLabels = ["PUBLIC"]
                            for task in studio.snapshot.tasks where !task.state.isTerminal {
                                studio.control(.revoke, task.id)
                            }
                        } else {
                            confirmRemote = true
                        }
                    }))
            Text(
                "Local-only limits model inference. Websites you choose may still contact their own services."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(
                "Include sanitised images",
                isOn: Binding(
                    get: { studio.preferences.shareImage },
                    set: {
                        if $0 {
                            confirmImages = true
                        } else {
                            studio.preferences.shareImage = false
                            studio.updateLivePolicies()
                        }
                    }))
            Text(
                "Off by default. Enabling images applies to new tasks. Apple Vision checks readable text locally. Detection can miss sensitive data."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Caption("Automatic redaction")
            ForEach(categories, id: \.0) { code, label in
                Toggle(
                    label,
                    isOn: Binding(
                        get: { studio.preferences.categories.contains(code) },
                        set: {
                            if $0 {
                                studio.preferences.categories.insert(code)
                                studio.updateLivePolicies()
                            } else {
                                categoryToDisable = code
                                disableCategory = true
                            }
                        })
                ).disabled(["password", "secret"].contains(code))
            }
            if !compact {
                Text("Session-only regular expressions · one per line")
                    .font(.callout).foregroundStyle(.secondary)
                TextEditor(text: $custom).font(.callout.monospaced()).frame(height: 66)
                    .padding(4).background(Ink.content, in: RoundedRectangle(cornerRadius: 6))
                Button("Apply patterns") {
                    guard custom.split(separator: "\n").count <= 16,
                        custom.split(separator: "\n").allSatisfy({ $0.count <= 256 })
                    else { studio.problem = "Use up to 16 patterns of 256 characters each."; return }
                    studio.customPatterns = custom
                    studio.updateLivePolicies()
                    studio.notify("Patterns applied for this session.")
                }
                Divider()
                SavedMasks(studio: studio)
                Caption("Additional website allowlist")
                Text(
                    "When empty, an explicit tab assignment or starting website grants only that origin."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("https://example.org", text: $newOrigin).textFieldStyle(.roundedBorder)
                    Button("Add") {
                        guard let origin = Studio.webOrigin(newOrigin) else {
                            studio.problem = "Enter a valid HTTP or HTTPS origin."
                            return
                        }
                        studio.preferences.sites.insert(origin)
                        newOrigin = ""
                        revokeUnlisted()
                    }
                }
                ForEach(studio.preferences.sites.sorted(), id: \.self) { site in
                    HStack {
                        Text(site)
                        Spacer()
                        Button("Remove") {
                            studio.preferences.sites.remove(site)
                            revokeUnlisted()
                        }
                    }
                }
                Divider()
                Caption("Excluded applications")
                ForEach(studio.preferences.excludedApps.sorted(), id: \.self) { bundle in
                    HStack {
                        Text(bundle)
                        Spacer()
                        Button("Remove") { studio.preferences.excludedApps.remove(bundle) }
                    }
                }
                Button("Exclude application…") { studio.chooseApplication(exclude: true) }
                Button("Open preview and masks") { studio.open(.privacy) }
            }
        }
        .onAppear { custom = studio.customPatterns }
        .alert("Allow remote providers?", isPresented: $confirmRemote) {
            Button("Keep local", role: .cancel) {}
            Button("Allow") { studio.preferences.localOnly = false }
        } message: {
            Text("You’ll still approve the destination and review each remote task before sending data.")
        }
        .alert("Include images in future tasks?", isPresented: $confirmImages) {
            Button("Cancel", role: .cancel) {}
            Button("Include images") { studio.preferences.shareImage = true }
        } message: {
            Text(
                "Images can reveal details even after masking. Use a local dry run to review the preview first."
            )
        }
        .alert("Disable this automatic filter?", isPresented: $disableCategory) {
            Button("Keep filter", role: .cancel) {}
            Button("Disable", role: .destructive) {
                if let categoryToDisable { studio.preferences.categories.remove(categoryToDisable) }
                studio.updateLivePolicies()
            }
        } message: {
            Text("Additional information may become visible to the model.")
        }
    }

    private func revokeUnlisted() {
        let webHandlers = DisplaySafety.webHandlers
        for task in studio.snapshot.tasks where !task.state.isTerminal {
            if task.target.hasPrefix("native:"),
                DisplaySafety.isBrowser(String(task.target.dropFirst(7)), registered: webHandlers)
            {
                studio.control(.revoke, task.id)
                continue
            }
            guard let origin = studio.activeScopes[task.id], origin.hasPrefix("http"),
                !studio.preferences.sites.contains(origin)
            else { continue }
            studio.control(.revoke, task.id)
        }
    }
}
