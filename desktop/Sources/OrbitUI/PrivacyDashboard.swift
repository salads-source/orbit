import ImageIO
import OrbitCore
import SwiftUI

public struct RenderedPreview {
    let image: String?
    let source: String
    let categories: [String]
    let width: Double
    let height: Double
    public let elements: [Element]
    let regions: [Rect]
    let metadata: JSONValue
    let identity: String

    public init?(_ task: Agent) {
        guard case .object(var raw) = task.preview,
            let width = raw["width"]?.double, let height = raw["height"]?.double,
            width > 0, height > 0
        else { return nil }
        image = raw.removeValue(forKey: "image")?.string
        self.width = width
        self.height = height
        self.source =
            switch raw["source"]?.string {
            case "playwright": "Isolated browser"
            case "chrome", "cdp": "Assigned Chrome tab"
            case "native", "accessibility": "Mac application"
            case "display": "Selected display windows"
            default: raw["source"]?.string ?? "Unknown"
            }
        self.identity = raw["observation_id"]?.string ?? ""
        if case .array(let values) = raw["shared_categories"] {
            categories = values.compactMap(\.string).map { item in
                switch item {
                case "ui_text": "Visible text"
                case "screen_image": "Sanitised image"
                default: item
                }
            }
        } else {
            categories = []
        }
        if case .array(let items) = raw["elements"] {
            elements = items.compactMap { item in
                guard let id = item["id"]?.string, let role = item["role"]?.string else { return nil }
                func flag(_ key: String) -> Bool? {
                    guard case .bool(let value) = item[key] else { return nil }
                    return value
                }
                return Element(
                    id: id, role: role, text: item["text"]?.string ?? "",
                    bounds: Self.geometry(item["bounds"]), enabled: flag("enabled"),
                    selected: flag("selected"), expanded: flag("expanded"), focused: flag("focused"))
            }
        } else {
            elements = []
        }
        if case .array(let masks) = raw["masked_regions"] {
            regions = masks.compactMap(Self.geometry)
        } else {
            regions = []
        }
        metadata = .object(raw)
    }

    static func geometry(_ value: JSONValue?) -> Rect? {
        guard let x = value?["x"]?.double, let y = value?["y"]?.double,
            let w = value?["width"]?.double, let h = value?["height"]?.double
        else { return nil }
        let rect = Rect(x: x, y: y, width: w, height: h)
        return rect.valid ? rect : nil
    }
}

struct Thumbnail: View {
    let image: String
    @State private var result: CGImage?
    var body: some View {
        ZStack {
            if let result {
                Image(decorative: result, scale: 1)
                    .resizable().interpolation(.high).scaledToFit()
            }
        }
        .task(id: image.hashValue) {
            result = nil
            let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard image.count < 3_100_000, let data = Data(base64Encoded: image),
                    let source = CGImageSourceCreateWithData(data as CFData, nil)
                else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(
                    source, 0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1800,
                        kCGImageSourceShouldCacheImmediately: true,
                    ] as CFDictionary)
            }.value
            if !Task.isCancelled { result = decoded }
        }
    }
}

struct PrivacyDashboard: View {
    @Bindable var studio: Studio
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    Label(
                        studio.preferences.localOnly ? "Local only" : "Remote providers available",
                        systemImage: studio.preferences.localOnly ? "lock" : "network"
                    )
                    .fontWeight(.medium)
                    Spacer()
                    Button("Data transfers") {
                        studio.libraryTab = 1; studio.open(.library)
                    }
                    Button("Privacy settings") { studio.settings(.privacy) }
                }
                Divider()
                if let task = studio.inspected {
                    AgentPicker(studio: studio)
                    if task.livePreview == true && !task.state.isTerminal {
                        HStack(spacing: 10) {
                            Label(
                                task.state == .paused ? "Preview paused" : "Live on this Mac",
                                systemImage: task.state == .paused ? "pause.circle" : "eye"
                            ).fontWeight(.medium)
                            Text("No model calls or actions").foregroundStyle(.secondary)
                            Spacer()
                            TaskActions(studio: studio, task: task)
                        }
                        if task.state == .paused {
                            Text(task.summary).foregroundStyle(.secondary)
                        }
                        if task.requiresRestart == true {
                            NewTaskGuidance(studio: studio, task: task)
                        }
                    }
                    PreviewPanel(studio: studio, task: task)
                } else {
                    Text("What Orbit sees").font(.title3.weight(.semibold))
                    Text(
                        "No observation has been shared. Choose a target and run a dry run with the offline mock to inspect the filtered view."
                    )
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Preview offline demo") { studio.submit(demo: true) }
                        .disabled(!studio.canDispatch)
                }
            }
            .padding(Ink.margin).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct PreviewPanel: View {
    @Bindable var studio: Studio
    let task: Agent
    @State private var details = false
    @State private var appleDetails = false
    @State private var showMasks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("What Orbit sees").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let view = RenderedPreview(task) {
                Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 5) {
                    GridRow {
                        Caption("Source")
                        Text("\(view.source) · \(Int(view.width)) × \(Int(view.height))")
                    }
                    GridRow {
                        Caption("Target")
                        Text(studio.targetName(task.target, task: task)).lineLimit(2)
                    }
                    GridRow {
                        Caption("Provider")
                        Text(
                            task.directScroll != nil || task.isLocalExcerpt
                                ? "None · local command"
                                : task.livePreview == true
                                    ? "None · local preview"
                                    : studio.recipients[task.id]?.joined(separator: "\n")
                                        ?? ProviderKind(
                                            rawValue: task.provider)?.title ?? task.provider
                        )
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    GridRow {
                        Caption("Content")
                        Text(view.categories.isEmpty ? "None" : view.categories.joined(separator: ", "))
                    }
                    if let question = task.previousQuestion {
                        GridRow {
                            Caption("Previous question")
                            Text(question).textSelection(.enabled).fixedSize(
                                horizontal: false, vertical: true)
                        }
                    }
                    GridRow {
                        Caption("Masked areas")
                        Text("\(view.regions.count)")
                    }
                    if case .array(let labels) = view.metadata["labels"] {
                        GridRow {
                            Caption("Access categories")
                            Text(labels.compactMap(\.string).map(\.capitalized).joined(separator: ", "))
                        }
                    }
                }.font(.callout)
                if task.directScroll == nil
                    && (task.livePreview == true || task.provider == "apple"
                        || studio.recipients[task.id]?.contains(ProviderKind.apple.title) == true)
                {
                    DisclosureGroup(
                        task.livePreview == true
                            ? "Preview for Apple’s text model" : "Apple model observation",
                        isExpanded: $appleDetails
                    ) {
                        if appleDetails,
                            let text = try? LocalInput.observation(
                                view.elements, source: view.metadata["source"]?.string ?? "",
                                origin: view.metadata["origin"]?.string ?? "")
                        {
                            Text(text).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                if let scope = studio.maskScope(for: task) {
                    HStack {
                        Button("Edit masks…", systemImage: "rectangle.dashed") { showMasks = true }
                        Text("\(studio.preferences.masks[scope]?.count ?? 0) saved for this scope")
                            .font(.caption).foregroundStyle(.secondary)
                        if studio.preferences.masks[scope]?.enabled == false {
                            Text("Disabled").foregroundStyle(.orange).font(.caption)
                        }
                    }
                    .sheet(isPresented: $showMasks) {
                        MaskEditor(
                            studio: studio, scope: scope, preview: view,
                            displayLayout: studio.displayLayouts[task.id])
                    }
                }
                if let image = view.image {
                    Thumbnail(image: image)
                        .aspectRatio(view.width / view.height, contentMode: .fit)
                        .frame(maxHeight: 345)
                        .accessibilityLabel("Sanitised image with \(view.regions.count) protected areas")
                } else {
                    Label("No image in this observation", systemImage: "eye.slash")
                        .foregroundStyle(.secondary).font(.callout)
                }
                Divider()
                Caption("Exposed text · \(view.elements.count) elements")
                ForEach(view.elements, id: \.id) { element in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(element.role.capitalized).help(element.id)
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(2)
                            if !element.stateDescription.isEmpty {
                                Text(element.stateDescription).font(.caption).foregroundStyle(.secondary)
                            }
                            if !element.text.isEmpty { Text(element.text).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if let scope = studio.maskScope(for: task), element.bounds != nil,
                            !element.id.hasPrefix("volatile_")
                        {
                            let protected =
                                studio.preferences.masks[scope]?.hidden.contains(element.id) == true
                            IconButton(
                                protected
                                    ? "Protected for new observations"
                                    : "Always hide this element from AI",
                                protected ? "lock.fill" : "eye.slash"
                            ) {
                                studio.hide(element.id, scope: scope)
                            }.disabled(protected)
                        }
                    }
                }
                DisclosureGroup(
                    view.image == nil ? "Observation JSON" : "Observation JSON · image shown above",
                    isExpanded: $details
                ) {
                    if details {
                        Text(view.metadata.formatted).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                Text(
                    "No filtered observation is available. Pausing or revoking access clears active previews."
                )
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
