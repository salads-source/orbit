import OrbitCore
import OrbitIPC
import SwiftUI

public struct Workspace: View {
    @Bindable var studio: Studio
    public init(_ studio: Studio) { self.studio = studio }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                toolbar
                Divider()
                VStack(spacing: 8) {
                    ConnectionBar(studio: studio)
                    MessageBar(studio: studio)
                    if let run = studio.destinations {
                        DestinationProgress(studio: studio, run: run)
                    }
                }
                .padding(.horizontal, Ink.margin)
                .padding(.top, showBanners ? 12 : 0)
                switch studio.page {
                case .agents:
                    Agents(studio: studio)
                case .privacy:
                    PrivacyDashboard(studio: studio)
                case .browser:
                    BrowserSetup(studio: studio)
                case .library: LibraryPane(studio: studio).id(studio.librarySession)
                case .diagnostics:
                    Diagnostics(studio: studio)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Ink.content)
        }
        .frame(minWidth: 946, minHeight: 590)
        .tint(Ink.accent)
    }

    private var showBanners: Bool {
        studio.destinations != nil || studio.connection != .online || studio.emergency
            || studio.status != nil || studio.problem != nil
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                OrbitMark().frame(width: 30, height: 30)
                Text(Brand.name).font(.system(size: 19, weight: .semibold, design: .rounded))
            }.padding(.horizontal, 9).padding(.top, 9)
            VStack(spacing: 3) {
                ForEach(Destination.allCases) { destination in
                    let selected = destination == studio.page
                    Button {
                        studio.page = destination
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: destination.icon).frame(width: 16)
                            Text(destination.rawValue)
                            Spacer()
                            if destination == .agents, !studio.active.isEmpty {
                                Text("\(studio.active.count)").font(.caption.monospacedDigit())
                            } else if destination == .browser, studio.snapshot.browserConnected {
                                Circle().fill(Ink.accent).frame(width: 6, height: 6)
                            }
                        }
                        .fontWeight(selected ? .medium : .regular)
                        .padding(.horizontal, 11)
                        .frame(height: 33)
                        .background(
                            selected ? Ink.accent.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selected ? Ink.accent : .primary)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 9) {
                if studio.installedHotkeys && studio.preferences.commandShortcut != .disabled {
                    HStack {
                        Text("Command")
                        Spacer()
                        Text(studio.preferences.commandShortcut.title)
                            .fontWeight(.medium).padding(.horizontal, 5).padding(.vertical, 3)
                            .background(Ink.fill, in: RoundedRectangle(cornerRadius: 5))
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    studio.settings(.general)
                } label: {
                    Label("Settings", systemImage: "gearshape").frame(
                        maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
                Divider()
                HStack(spacing: 7) {
                    Circle().fill(studio.connection == .online ? Ink.accent : .orange).frame(
                        width: 7, height: 7)
                    Text(studio.connection.rawValue)
                    Spacer()
                    if studio.preferences.localOnly {
                        Image(systemName: "lock.fill").help("Local-only mode")
                            .accessibilityLabel("Local only")
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(10)
        }
        .padding(12).frame(width: 178)
        .background(.thinMaterial)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Text(studio.page.rawValue)
                .font(.system(size: 18, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !studio.active.isEmpty {
                Button("Pause all", systemImage: "pause") { studio.pauseAll() }.buttonStyle(.borderless)
            }
            IconButton("Emergency stop · Esc twice", "stop.circle.fill", color: .red) {
                studio.emergencyStop()
            }
            Divider().frame(height: 18)
            Button("New agent", systemImage: "plus") { studio.newAgent() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, Ink.margin).frame(height: 57)
    }
}

private struct Agents: View {
    @Bindable var studio: Studio
    @State private var query = ""

    private var rows: [Agent] {
        studio.snapshot.tasks.filter {
            query.isEmpty || $0.goal.localizedCaseInsensitiveContains(query)
                || $0.summary.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        if studio.snapshot.tasks.isEmpty {
            EmptyWorkspace(studio: studio)
        } else {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find an agent", text: $query).textFieldStyle(.plain)
                            .accessibilityLabel("Find an agent")
                        if !query.isEmpty {
                            IconButton("Clear search", "xmark.circle.fill") { query = "" }
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(Ink.fill, in: RoundedRectangle(cornerRadius: 8))
                    .padding([.horizontal, .top], 14).padding(.bottom, 8)
                    if rows.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        List(selection: $studio.selected) {
                            ForEach(rows) { task in
                                AgentRow(studio: studio, task: task).tag(task.id)
                                    .listRowSeparator(.hidden)
                            }
                        }.listStyle(.inset).scrollContentBackground(.hidden).id(rows.first?.id)
                    }
                }.frame(minWidth: 276, idealWidth: 296, maxWidth: 325)
                Divider()
                if let task = studio.inspected {
                    AgentInspector(studio: studio, task: task).id(task.id)
                }
            }
            .onAppear { if studio.selected == nil { studio.selected = rows.first?.id } }
        }
    }
}

private struct EmptyWorkspace: View {
    @Bindable var studio: Studio
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Start with a small task").font(.title2.weight(.semibold))
                Text("Choose where to work and review what the agent can see.")
                    .foregroundStyle(.secondary)
            }
            Button {
                studio.newAgent()
            } label: {
                HStack(spacing: 10) {
                    OrbitMark().frame(width: 23, height: 23)
                    Text("What would you like to do?").foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "arrow.up.circle.fill").font(.title2).foregroundStyle(Ink.accent)
                }
                .padding(14)
                .background(Ink.surface, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Ink.border))
            }.buttonStyle(.plain).accessibilityLabel("Create an agent")
            Divider()
            InstructionRow(
                "play.rectangle", "Test an isolated browser",
                "Search a local fixture with the offline mock. No account or API key needed.")
            HStack {
                Button("Run offline demo") { studio.submit(demo: true, executeDemo: true) }
                    .buttonStyle(.borderedProminent).disabled(!studio.canDispatch)
                Button("Connect Chrome") { studio.open(.browser) }
            }
        }
        .frame(maxWidth: 430).padding(26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct AgentRow: View {
    @Bindable var studio: Studio
    let task: Agent
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 9) {
                if let image = task.preview?["image"]?.string {
                    Thumbnail(image: image).frame(width: 42, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: task.mode.symbol)
                        .frame(width: 24, height: 27)
                        .background(Ink.fill, in: RoundedRectangle(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.goal).fontWeight(.medium).lineLimit(1)
                    Text(studio.targetName(task.target, task: task))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 2)
                IconButton("Inspect task", "chevron.right") { studio.selected = task.id }
            }
            Text(task.summary).font(.callout).lineLimit(2)
            HStack(spacing: 6) {
                StatusLabel(
                    state: task.state, ready: task.awaitingInstruction == true,
                    following: task.followingCues == true)
                Elapsed(agent: task)
                Spacer(minLength: 2)
                TaskActions(studio: studio, task: task)
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

struct TaskActions: View {
    @Bindable var studio: Studio
    let task: Agent
    var body: some View {
        if task.canContinue {
            if task.awaitingInstruction == true {
                Button("Done") { studio.control(.finishWorkspace, task.id) }
                    .help("Finish this verified task and release its workspace")
                    .disabled(!studio.canDispatch)
            } else if task.needsInstruction == true {
                IconButton("Give a new instruction", "arrow.turn.up.left") {
                    studio.beginFollowup(task)
                }
                .disabled(!studio.canDispatch)
            } else if task.rechecking == true && (task.state == .paused || task.state == .waitingForUser)
            {
                IconButton("Recheck required text", "arrow.clockwise") {
                    studio.control(.resume, task.id)
                }
                .disabled(!studio.canDispatch)
            } else if task.state == .paused {
                IconButton("Resume agent", "play.fill") { studio.control(.resume, task.id) }
                    .disabled(!studio.canDispatch)
            } else {
                IconButton("Pause agent", "pause.fill") { studio.control(.pause, task.id) }
            }
        }
        if !task.state.isTerminal && task.awaitingInstruction != true {
            IconButton("Cancel agent", "stop.fill") { studio.control(.cancel, task.id) }
        }
    }
}
