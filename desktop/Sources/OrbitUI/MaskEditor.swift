import OrbitCore
import OrbitPrivacy
import SwiftUI

public struct MaskEditor: View {
    @Bindable var studio: Studio
    let scope: String
    let preview: RenderedPreview
    @State private var set: MaskSet
    @State private var selected: Int?
    @Environment(\.dismiss) private var dismiss
    private let baseline: MaskSet
    @State private var reviewRemoval = false

    public init(studio: Studio, scope: String, preview: RenderedPreview, displayLayout: String? = nil) {
        self.studio = studio
        self.scope = scope
        self.preview = preview
        let geometry = MaskGeometry(size: .init(width: preview.width, height: preview.height), scale: 1)
        var initial = geometry.suggested(studio.preferences.masks[scope] ?? MaskSet())
        if let displayLayout { initial.displayLayout = displayLayout }
        self.baseline = initial
        self._set = State(initialValue: initial)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Hide regions").font(.title3.weight(.semibold))
                Spacer()
                Text(scope).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(
                "Drag to draw. Move a region by dragging it and resize it using the lower-right corner. Only the AI-facing observation changes."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    MaskCanvas(preview: preview, masks: $set.rectangles, selected: $selected)
                    Text(
                        preview.image == nil
                            ? "Layout from exposed element bounds. No image is available."
                            : "Last filtered image. Existing redactions stay black in this preview."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    Caption("Regions · \(set.rectangles.count)")
                    List(selection: $selected) {
                        ForEach(set.rectangles.indices, id: \.self) { i in
                            let r = set.rectangles[i]
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Region \(i + 1)").fontWeight(.medium)
                                Text("\(Int(r.x)), \(Int(r.y))   ·   \(Int(r.width)) × \(Int(r.height))")
                                    .font(.caption.monospacedDigit())
                            }.tag(i).padding(.vertical, 3)
                        }
                    }.listStyle(.inset).frame(minHeight: 90)
                    HStack {
                        IconButton("Add centered region", "plus") {
                            set.rectangles.append(
                                Rect(
                                    x: floor(preview.width * 0.33),
                                    y: floor(preview.height * 0.4),
                                    width: ceil(preview.width * 0.34),
                                    height: ceil(preview.height * 0.2)))
                            selected = set.rectangles.count - 1
                        }.disabled(set.rectangles.count >= 128)
                        IconButton("Delete selected region", "minus") { delete() }
                            .disabled(selected == nil)
                    }
                    if let index = selected, set.rectangles.indices.contains(index) {
                        let mask = $set.rectangles[index]
                        field("Left", mask.x, max: preview.width - mask.wrappedValue.width)
                        field("Top", mask.y, max: preview.height - mask.wrappedValue.height)
                        field("Width", mask.width, min: 1, max: preview.width - mask.wrappedValue.x)
                        field("Height", mask.height, min: 1, max: preview.height - mask.wrappedValue.y)
                    }
                    Spacer(minLength: 0)
                }.frame(width: 200)
            }
            Divider()
            HStack {
                Text("Saving pauses active agents using this scope.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save regions") {
                    if baseline.rectangles.allSatisfy({ set.rectangles.contains($0) }) {
                        save()
                    } else {
                        reviewRemoval = true
                    }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 862, height: 574)
        .background(Ink.surface).tint(Ink.accent)
        .alert("Change existing protected regions?", isPresented: $reviewRemoval) {
            Button("Cancel", role: .cancel) {}
            Button("Apply changes") { save() }
        } message: {
            Text(
                "Moving, shrinking or deleting masks may make previously hidden content visible. Inspect a local preview before starting a remote task."
            )
        }
    }

    private func field(_ title: String, _ value: Binding<Double>, min: Double = 0, max: Double)
        -> some View
    {
        Stepper(
            "\(title)  \(Int(value.wrappedValue))", value: value,
            in: min...Swift.max(min, max), step: 1
        )
        .font(.callout.monospacedDigit())
    }

    private func delete() {
        guard let selected, set.rectangles.indices.contains(selected) else { return }
        set.rectangles.remove(at: selected)
        self.selected = nil
    }

    private func save() {
        set.enabled = true
        studio.savePrivacy(scope, maskSet: set)
        dismiss()
    }
}

struct MaskCanvas: View {
    let preview: RenderedPreview
    @Binding var masks: [Rect]
    @Binding var selected: Int?
    @State private var gesture: MaskGeometry.Gesture?
    @State private var previous: [Rect] = []

    var body: some View {
        GeometryReader { proxy in
            let size = CGSize(width: preview.width, height: preview.height)
            let scale = max(0.001, min(proxy.size.width / size.width, proxy.size.height / size.height))
            let bounds = CGSize(width: size.width * scale, height: size.height * scale)
            let geometry = MaskGeometry(size: size, scale: scale)
            ZStack(alignment: .topLeading) {
                if let image = preview.image {
                    Thumbnail(image: image).frame(width: bounds.width, height: bounds.height)
                } else {
                    Canvas { canvas, _ in
                        for element in preview.elements {
                            guard let rect = element.bounds?.cg else { continue }
                            let area = rect.applying(.init(scaleX: scale, y: scale))
                            canvas.stroke(Path(area), with: .color(.secondary), lineWidth: 0.6)
                            if area.height > 11, area.width > 28 {
                                canvas.draw(
                                    Text(String(element.text.prefix(18))).font(.caption2),
                                    in: area.insetBy(dx: 1, dy: 1))
                            }
                        }
                        for rect in preview.regions {
                            let area = rect.cg.applying(.init(scaleX: scale, y: scale))
                            canvas.fill(Path(area), with: .color(.black))
                        }
                    }.frame(width: bounds.width, height: bounds.height)
                }
                ForEach(masks.indices, id: \.self) { index in
                    let rect = masks[index].cg.applying(.init(scaleX: scale, y: scale))
                    Rectangle().fill(.black)
                        .overlay(
                            Rectangle().stroke(selected == index ? Color.cyan : .white, lineWidth: 1.5)
                        )
                        .overlay(alignment: .bottomTrailing) {
                            Circle().fill(Color.cyan).frame(width: 10, height: 10).offset(x: 5, y: 5)
                        }
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
            .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
            .background(Ink.content).clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    let begin = CGPoint(x: drag.startLocation.x / scale, y: drag.startLocation.y / scale)
                    let end = CGPoint(x: drag.location.x / scale, y: drag.location.y / scale)
                    if gesture == nil {
                        previous = masks
                        gesture = geometry.operation(at: begin, masks: masks)
                    }
                    guard let gesture else { return }
                    masks = geometry.modify(gesture, from: begin, to: end, original: previous)
                    switch gesture {
                    case .move(let i), .resize(let i): selected = i
                    case .draw: selected = masks.count > previous.count ? masks.count - 1 : nil
                    }
                }.onEnded { _ in
                    gesture = nil; previous = []
                }
            )
            .onDeleteCommand {
                guard let selected, masks.indices.contains(selected) else { return }
                masks.remove(at: selected)
                self.selected = nil
            }
            .position(x: proxy.size.width * 0.5, y: proxy.size.height * 0.5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.fill, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityLabel(
            "Mask editor. Use the regions list and position controls for keyboard editing.")
    }
}

struct SavedMasks: View {
    @Bindable var studio: Studio
    @State private var disable: String?
    @State private var removal: (String, String?)?
    var body: some View {
        if !studio.preferences.masks.isEmpty {
            Caption("Saved masks")
            ForEach(studio.preferences.masks.keys.sorted(), id: \.self) { scope in
                if let saved = studio.preferences.masks[scope] {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(scope).fontWeight(.medium).lineLimit(2)
                        HStack {
                            Text("\(saved.rectangles.count) regions · \(saved.hidden.count) elements")
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            if saved.enabled {
                                Button("Disable temporarily…") { disable = scope }
                            } else {
                                Button("Re-enable") { studio.setMasks(scope, enabled: true) }
                            }
                            Button("Delete all…") { removal = (scope, nil) }
                        }
                        ForEach(saved.hidden, id: \.self) { id in
                            HStack {
                                Text(id).font(.caption.monospaced()).lineLimit(1)
                                Spacer()
                                Button("Unhide…") { removal = (scope, id) }
                            }
                        }
                    }
                }
            }
            .alert(
                "Disable masks until Orbit restarts?",
                isPresented: Binding(
                    get: { disable != nil },
                    set: { if !$0 { disable = nil } }), presenting: disable
            ) { value in
                Button("Keep enabled", role: .cancel) {}
                Button("Disable", role: .destructive) { studio.setMasks(value, enabled: false) }
            } message: { value in
                Text("New observations of \(value) may expose protected content.")
            }
            .alert(
                "Remove protection?",
                isPresented: Binding(
                    get: { removal != nil },
                    set: { if !$0 { removal = nil } }), presenting: removal
            ) { item in
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    var saved = studio.preferences.masks[item.0] ?? MaskSet()
                    if let id = item.1 {
                        saved.hidden.removeAll(where: { $0 == id })
                    } else {
                        saved = MaskSet()
                    }
                    studio.savePrivacy(item.0, maskSet: saved)
                }
            } message: { item in
                Text("Protected content on \(item.0) may be visible in future observations.")
            }
        }
    }
}

extension Studio {
    func setMasks(_ scope: String, enabled: Bool) {
        guard var set = preferences.masks[scope] else { return }
        set.enabled = enabled
        savePrivacy(scope, maskSet: set)
    }
    func hide(_ id: String, scope: String) {
        var set = preferences.masks[scope] ?? MaskSet()
        guard set.hidden.count < 256, !set.hidden.contains(id) else { return }
        set.enabled = true
        set.hidden.append(id)
        savePrivacy(scope, maskSet: set)
    }
}
