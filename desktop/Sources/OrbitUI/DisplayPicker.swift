import OrbitCapture
import OrbitCore
import SwiftUI

extension Studio {
    func releaseDisplays() {
        for task in snapshot.tasks where task.target.hasPrefix("display:") && !task.state.isTerminal {
            control(.revoke, task.id)
        }
        displaySelection = nil
        selectTarget("demo")
    }
}

struct DisplayPicker: View {
    @Bindable var studio: Studio
    @State private var catalog = DisplayCatalog()
    @State private var scope = ""
    @State private var chosen = Set<String>()
    @State private var problem: String?
    @State private var refresh = UUID()
    @State private var loading = true
    @Environment(\.dismiss) private var dismiss

    private var applications: [DisplayApplication] {
        catalog.applications(scope).filter { !studio.preferences.excludedApps.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Choose a read-only view", systemImage: "display")
                .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(
                "Select apps to include in this session. Visible windows are pinned now. Covered parts of those windows may appear in the capture."
            )
            .fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView("Checking available displays…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !catalog.screens.isEmpty {
                Picker("Area", selection: $scope) {
                    ForEach(catalog.screens) { screen in
                        Text(screen.title).tag(screen.target)
                    }
                    Text("All displays").tag("display:all")
                }.onChange(of: scope) { _, _ in
                    chosen.removeAll(); problem = nil
                }
                if applications.isEmpty {
                    Text("No eligible windows. Open an app, then refresh.")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(applications) { app in
                        Toggle(
                            isOn: Binding(
                                get: { chosen.contains(app.id) },
                                set: { checked in
                                    if checked { chosen.insert(app.id) } else { chosen.remove(app.id) }
                                    problem = nil
                                })
                        ) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name).lineLimit(1)
                                    Text(app.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(app.count == 1 ? "1 window" : "\(app.count) windows")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }.toggleStyle(.checkbox).padding(.vertical, 3)
                    }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            if let problem {
                Text(problem).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if catalog.screens.isEmpty {
                    Button("Open Permissions…") {
                        dismiss(); studio.settings(.permissions)
                    }
                    Spacer()
                }
            }
            Text(
                "Local Guide or Dry run only. Apple Vision reads selected windows locally. Orbit, known browsers, excluded apps, desktop icons and the menu bar stay out. Choose individual apps for Accessibility actions."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("Refresh") { refresh = UUID() }.disabled(loading)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Include selected windows") {
                    do {
                        let grant = try catalog.select(
                            scope, applications: chosen, preferences: studio.preferences)
                        studio.displaySelection = grant
                        studio.mode = .dryRun
                        studio.selectTarget(grant.target)
                        dismiss()
                    } catch {
                        problem = error.localizedDescription
                    }
                }.disabled(loading || chosen.isEmpty).buttonStyle(.borderedProminent)
            }
        }
        .frame(width: 488, height: 445).padding(22).background(Ink.surface).tint(Ink.accent)
        .task(id: refresh) {
            loading = true
            problem = nil
            chosen.removeAll()
            catalog = DisplayCatalog()
            defer { loading = false }
            guard !studio.isTesting else {
                problem = "Screen Recording is unavailable during fixture checks."
                return
            }
            do {
                let available = try await DisplayCapture.available()
                try Task.checkCancellation()
                catalog = available
                scope = available.screens.first?.target ?? ""
                if available.screens.isEmpty { problem = "No displays available." }
            } catch is CancellationError {
                return
            } catch {
                problem = "Allow Screen Recording in Permissions and refresh this list."
            }
        }
    }
}
