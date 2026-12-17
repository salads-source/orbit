import OrbitCore
import OrbitKeychain
import SwiftUI

struct ModelEditor: View {
    @Bindable var studio: Studio
    var includeDecision = true
    @State private var key = ""
    @State private var editingEndpoint = ""
    @State private var remove = false
    @State private var reviewedAccount: String?
    @State private var reviewedProfile: Profile?
    @State private var feedback: String?
    @State private var reviewConsent = false
    private var kind: ProviderKind { studio.preferences.provider }
    private var profile: Profile { studio.preferences.activeProfile }
    private var destination: String { profile.destination(kind) }
    private var account: String { profile.account(kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Picker("Planner", selection: $studio.preferences.provider) {
                ForEach(ProviderKind.allCases) { kind in Text(kind.title).tag(kind) }
            }
            if kind == .mock {
                InstructionRow(
                    "bolt.horizontal", "Offline mock",
                    "Run the search demo or try an exact command such as “Scroll down”. The mock does not use AI or a network provider."
                )
            } else if kind == .apple {
                let issue = OnDeviceModel.unavailable
                InstructionRow(
                    issue == nil ? "cpu" : "exclamationmark.triangle",
                    issue == nil ? "Ready on this Mac" : "On-device model unavailable",
                    issue
                        ?? "Uses Apple’s system language model with filtered text and a short history. No API key or network endpoint. Turn off images in Privacy before starting."
                )
                if studio.preferences.shareImage {
                    Button("Turn off images and pause active tasks") {
                        studio.preferences.shareImage = false
                    }
                }
            } else {
                TextField("Model identifier", text: $studio.preferences.activeProfile.model)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Base URL", text: $editingEndpoint).textFieldStyle(.roundedBorder)
                        .onSubmit { saveEndpoint() }
                    Button("Apply") { saveEndpoint() }.disabled(editingEndpoint == profile.endpoint)
                }
                Text(
                    destination.isEmpty
                        ? "Apply a base URL to continue." : "Destination  ·  " + destination
                )
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                HStack(spacing: 9) {
                    SecureField("Credential in Keychain", text: $key)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("New provider credential")
                    Button("Save") { save() }
                        .disabled(
                            key.isEmpty || destination.isEmpty || editingEndpoint != profile.endpoint
                                || studio.isTesting || studio.credentials.changing)
                    Button("Remove…") {
                        reviewedAccount = account; remove = true
                    }.disabled(studio.isTesting || studio.credentials.changing)
                }
                if let feedback { Text(feedback).font(.callout).foregroundStyle(.secondary) }
                if includeDecision { CredentialReuse(studio: studio) }
                Toggle("Model accepts images", isOn: $studio.preferences.activeProfile.vision)
                Toggle("Stream responses", isOn: $studio.preferences.activeProfile.stream)
                Toggle(
                    "Use provider structured output", isOn: $studio.preferences.activeProfile.structured)
                if kind == .openai && profile.structured {
                    Text(
                        "OpenAI can stream read-only answers and decisions. When a task can make changes, Orbit requests each planned action in one complete reply."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                VendorOptions(studio: studio)
                if !profile.isLocal(kind), !destination.isEmpty {
                    if profile.approvedEndpoint == destination {
                        HStack {
                            Label("Destination approved", systemImage: "checkmark.circle")
                            Spacer()
                            Button("Revoke") {
                                studio.preferences.activeProfile.approvedEndpoint = nil
                                studio.revokeProvider(kind)
                            }
                        }
                    } else {
                        Button("Review destination…") {
                            reviewedAccount = account; reviewedProfile = profile; reviewConsent = true
                        }
                    }
                    if studio.preferences.localOnly {
                        Text(
                            "Local-only mode still blocks remote requests. Change it in Privacy when ready."
                        )
                        .font(.callout).foregroundStyle(.secondary).fixedSize(
                            horizontal: false, vertical: true)
                    }
                }
            }
            if includeDecision {
                if kind == .apple || kind == .mock { CredentialReuse(studio: studio) }
                Divider()
                Picker("Decision model", selection: $studio.preferences.decision) {
                    Text("Off · single model").tag(ProviderKind?.none)
                    ForEach(ProviderKind.allCases) { kind in Text(kind.title).tag(Optional(kind)) }
                }
                Text(
                    "An optional reviewer checks risk and stale observations before each model-planned step. It uses that provider’s saved profile and can add time and cost. It cannot grant permissions."
                )
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { resetDraft() }
        .onChange(of: kind) { _, _ in resetDraft() }
        .onChange(of: studio.credentials.revision) { _, _ in key = "" }
        .onDisappear { key = "" }
        .confirmationDialog("Remove this credential from Keychain?", isPresented: $remove) {
            Button("Remove credential", role: .destructive) {
                guard reviewedAccount == account else {
                    feedback = "The destination changed. Review the credential again."
                    return
                }
                let name = account
                let provider = kind
                studio.credentials.forget()
                studio.run {
                    try await studio.credentials.remove(account: name)
                    studio.revokeProvider(provider)
                    feedback = "Credential removed."
                }
            }
        }
        .alert("Approve this provider destination?", isPresented: $reviewConsent) {
            Button("Cancel", role: .cancel) {}
            Button("Approve") {
                guard reviewedAccount == account, reviewedProfile == profile else {
                    feedback = "The destination changed. Review the new destination."
                    return
                }
                studio.preferences.activeProfile.approvedEndpoint = destination
            }
        } message: {
            Text(
                "\(destination) will receive the selected model, credential, filtered task context and any enabled images when you explicitly start a remote task. Provider charges may apply."
            )
        }
    }

    private func resetDraft() {
        key = ""
        editingEndpoint = profile.endpoint
        feedback = nil
    }
    private func saveEndpoint() {
        var cleaned = editingEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        guard cleaned.isEmpty || Profile.validEndpoint(cleaned) else {
            feedback = "Use HTTPS or a loopback address without credentials, query or fragment."
            return
        }
        if profile.endpoint != cleaned { studio.revokeProvider(kind) }
        studio.preferences.activeProfile.endpoint = cleaned
        studio.preferences.activeProfile.approvedEndpoint = nil
        resetDraft()
    }
    private func save() {
        let credential = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = account
        key = ""
        studio.credentials.forget()
        studio.run {
            try await studio.credentials.save(credential, account: name)
            feedback = "Credential saved in Keychain for this destination."
        }
    }
}

struct CredentialReuse: View {
    let studio: Studio

    var body: some View {
        @Bindable var session = studio.credentials
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Reuse credentials for 10 minutes", isOn: $session.reuseEnabled)
                    .disabled(studio.emergency || session.changing)
                Spacer()
                Button("Forget now") {
                    studio.lockCredentials()
                    studio.notify("Credential reuse is off. Running tasks keep their existing grants.")
                }
                .help("Clear the in-memory copies and turn off reuse. Keep Keychain items.")
            }
            Text(
                "Reuse each key only for its provider and address. In-memory copies expire 10 minutes after the first lookup. Off at launch."
            )
            if session.retainedCount > 0 {
                Label(
                    session.retainedCount == 1 ? "1 credential in memory" : "2 credentials in memory",
                    systemImage: "clock")
            }
            DisclosureGroup("Why does macOS ask again?") {
                Text(
                    "Allow Once covers one read. Always Allow lets this app read the item again. Use it only if you trust this copy of \(Brand.name) and expect \(Brand.bundleIdentifier).providers. Never grant access to all apps. Forget now leaves Keychain permissions and running tasks unchanged."
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(Ink.fill, in: RoundedRectangle(cornerRadius: 9))
    }
}

extension Studio {
    func revokeProvider(_ kind: ProviderKind) {
        for task in snapshot.tasks where !task.state.isTerminal {
            if task.provider == kind.rawValue || runProviders[task.id]?.contains(kind) == true {
                control(.revoke, task.id)
            }
        }
    }
}
