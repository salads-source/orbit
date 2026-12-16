import OrbitCore
import SwiftUI

/// Keep editable strings outside preferences until every field passes validation.
struct ModelDraft: Equatable {
    enum Thinking: String, CaseIterable {
        case automatic = "Default", enabled = "On", disabled = "Off", named = "Named level"
    }

    var level = ""
    var route: VendorOptionsPayload.Routing?
    var hosts = ""
    var context = ""
    var seed = ""
    var thinking = Thinking.automatic
    var namedLevel = ""
    var usage = false
    var limit = ""
    var input = ""
    var output = ""
    var cost = ""

    init(_ profile: Profile = Profile(), cost: Double? = nil) {
        let options = profile.options
        level = options?.effort ?? options?.thinkingLevel ?? ""
        route = options?.sort
        hosts = options?.only?.joined(separator: ", ") ?? ""
        context = options?.numCtx.map(String.init) ?? ""
        seed = options?.seed.map(String.init) ?? ""
        switch options?.think {
        case .enabled(let flag): thinking = flag ? .enabled : .disabled
        case .level(let name): thinking = .named; namedLevel = name
        case nil: break
        }
        usage = options?.includeUsage ?? false
        limit = options?.maxCompletionTokens.map(String.init) ?? ""
        input = profile.inputUsdPerMillion.map { String($0) } ?? ""
        output = profile.outputUsdPerMillion.map { String($0) } ?? ""
        self.cost = cost.map { String($0) } ?? ""
    }

    func checkedCost() throws -> Double? {
        if cost.isEmpty { return nil }
        guard let amount = Double(cost) else {
            throw UserIssue("Use a decimal point for the task estimate, for example 0.50.")
        }
        try Start.validateCostLimit(amount)
        return amount
    }

    func applied(to profile: Profile, kind: ProviderKind) throws -> Profile {
        func whole(_ text: String) throws -> Int? {
            if text.isEmpty { return nil }
            guard let number = Int(text) else {
                throw UserIssue("Enter a whole number or leave the field blank.")
            }
            return number
        }
        func price(_ text: String) throws -> Double? {
            if text.isEmpty { return nil }
            guard let number = Double(text), number.isFinite else {
                throw UserIssue("Use a decimal point for each price, for example 0.25.")
            }
            return number
        }
        var value = VendorOptionsPayload(kind: kind)
        switch kind {
        case .openai, .anthropic: value.effort = level.isEmpty ? nil : level
        case .gemini: value.thinkingLevel = level.isEmpty ? nil : level
        case .openrouter:
            value.sort = route
            if !hosts.trimmingCharacters(in: .whitespaces).isEmpty {
                value.only = hosts.components(separatedBy: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
            }
        case .ollama:
            value.numCtx = try whole(context)
            value.seed = try whole(seed)
            switch thinking {
            case .enabled, .disabled: value.think = .enabled(thinking == .enabled)
            case .automatic: break
            case .named: value.think = .level(namedLevel)
            }
        case .compatible:
            value.includeUsage = usage ? true : nil
            value.maxCompletionTokens = try whole(limit)
        case .mock, .apple: break
        }
        var updated = profile
        try updated.applyVendorOptions(
            for: kind, options: value, inputPrice: price(input), outputPrice: price(output))
        return updated
    }
}

struct VendorOptions: View {
    @Bindable var studio: Studio
    @State private var draft = ModelDraft()
    @State private var warning: String?
    @State private var expanded: Bool
    @State private var editing: ProviderKind

    init(studio: Studio, expanded: Bool = false) {
        self.studio = studio
        _expanded = State(initialValue: expanded)
        _editing = State(initialValue: studio.preferences.provider)
    }

    private var kind: ProviderKind { studio.preferences.provider }
    private var profile: Profile { studio.preferences.activeProfile }
    private var saved: ModelDraft { ModelDraft(profile, cost: studio.preferences.maxCostUsd) }

    var body: some View {
        DisclosureGroup("Provider options and pricing", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                controls
                Divider()
                Text("Cost estimates · USD per million tokens").font(.callout.weight(.medium))
                HStack(spacing: 18) {
                    LabeledContent("Input") { field("Input price", $draft.input) }
                    LabeledContent("Output") { field("Output price", $draft.output) }
                }
                hint(
                    "Enter both rates for each model to estimate cost from reported usage. Leave both blank to disable estimates."
                )
                LabeledContent("Stop after estimated cost (USD)") {
                    field("USD per task", $draft.cost).frame(maxWidth: 125)
                }
                hint(
                    "Applies to new tasks across providers. Checks run after each call, so costs can exceed this amount. This setting cannot cap provider bills. Leave blank to disable."
                )
                if let issue = warning ?? profile.vendorProblem(kind: kind) {
                    Text(issue).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Apply options") { commit(draft) }
                        .disabled(draft == saved)
                    Button("Reset options") { commit(ModelDraft(cost: studio.preferences.maxCostUsd)) }
                        .disabled(
                            draft == ModelDraft(cost: studio.preferences.maxCostUsd)
                                && profile.options == nil
                                && profile.inputUsdPerMillion == nil
                                && profile.outputUsdPerMillion == nil)
                    Spacer()
                    if draft != saved {
                        Text("Unsaved changes").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            .padding(.vertical, 8)
        }
        .onChange(of: kind, initial: true) { _, _ in reload() }
        .onChange(of: saved) { _, _ in reload() }
    }

    private func field(_ label: String, _ text: Binding<String>) -> some View {
        TextField(label, text: text).accessibilityLabel(label)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
    }

    @ViewBuilder private var controls: some View {
        switch kind {
        case .openai, .anthropic, .gemini:
            Picker(kind == .gemini ? "Thinking level" : "Reasoning effort", selection: $draft.level) {
                Text("Model default").tag("")
                ForEach(VendorOptionsPayload.levels(kind), id: \.self) { level in
                    Text(level == "xhigh" ? "Extra high" : level.capitalized).tag(level)
                }
            }
            hint(
                "Support depends on the selected model. An unsupported level can cause a request to fail."
            )
        case .openrouter:
            LabeledContent("Allowed hosts") { field("Provider IDs, separated by commas", $draft.hosts) }
            Picker("Route by", selection: $draft.route) {
                Text("Default").tag(VendorOptionsPayload.Routing?.none)
                ForEach(VendorOptionsPayload.Routing.allCases, id: \.self) { route in
                    Text(route.rawValue.capitalized).tag(Optional(route))
                }
            }
            hint(
                "A blank list allows any eligible host. \(Brand.name) requests zero data retention and disables fallback. Changing routing revokes active OpenRouter tasks and requires destination approval again."
            )
        case .ollama:
            HStack(spacing: 18) {
                LabeledContent("Context") { field("Context size", $draft.context) }
                LabeledContent("Seed") { field("Seed", $draft.seed) }
            }
            Picker("Thinking", selection: $draft.thinking) {
                ForEach(ModelDraft.Thinking.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode)
                }
            }
            if draft.thinking == .named { field("Level advertised by the model", $draft.namedLevel) }
            hint(
                "Leave fields blank for model defaults. \(Brand.name) checks thinking support with your Ollama server before sending the observation."
            )
        case .compatible:
            LabeledContent("Completion limit") { field("Maximum tokens", $draft.limit) }
            Toggle("Request usage in streams", isOn: $draft.usage).disabled(!profile.stream)
            hint("Usage reporting requires a compatible server and streaming.")
        case .mock, .apple: EmptyView()
        }
    }

    private func reload() {
        draft = saved
        editing = kind
        warning = nil
    }

    private func commit(_ changes: ModelDraft) {
        do {
            try studio.applyVendorDraft(changes, for: editing)
            reload()
        } catch {
            warning = error.localizedDescription
        }
    }
}

extension Studio {
    func applyVendorDraft(_ draft: ModelDraft, for kind: ProviderKind) throws {
        guard preferences.provider == kind else { throw UserIssue("Select the provider again.") }
        let profile = preferences.activeProfile
        let updated = try draft.applied(to: profile, kind: kind)
        var settings = preferences
        settings.maxCostUsd = try draft.checkedCost()
        settings.activeProfile = updated
        if kind == .openrouter && updated.options != profile.options { revokeProvider(kind) }
        preferences = settings
    }
}
