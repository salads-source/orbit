import AppKit
import Foundation
import Observation
import OrbitAccessibility
import OrbitAudio
import OrbitCapture
import OrbitCore
import OrbitIPC
import OrbitKeychain

public enum Destination: String, CaseIterable, Identifiable {
    case agents = "Agents", privacy = "Privacy", browser = "Chrome", library = "Library", diagnostics =
        "Diagnostics"
    public var id: Self { self }
    public var icon: String {
        switch self {
        case .agents: "square.stack.3d.up"
        case .privacy: "hand.raised"
        case .browser: "rectangle.on.rectangle"
        case .library: "books.vertical"
        case .diagnostics: "waveform.path.ecg"
        }
    }
}

public enum Setting: String, CaseIterable, Identifiable {
    case general = "General", models = "Models", voice = "Voice", browser = "Browser"
    case privacy = "Privacy", permissions = "Permissions", agents = "Agents"
    case workflows = "Workflows", shortcuts = "Shortcuts", storage = "Storage"
    case advanced = "Advanced", about = "About"
    public var id: Self { self }
    public var symbol: String {
        switch self {
        case .general: "gearshape"
        case .models: "cpu"
        case .voice: "mic"
        case .browser: "rectangle.on.rectangle"
        case .privacy: "hand.raised"
        case .permissions: "lock"
        case .agents: "square.stack.3d.up"
        case .workflows: "point.3.connected.trianglepath.dotted"
        case .shortcuts: "keyboard"
        case .storage: "internaldrive"
        case .advanced: "slider.horizontal.3"
        case .about: "info.circle"
        }
    }
}

public enum Presentation {
    case workspace, command, dismissCommand, onboarding, settings, confirmation, dismissConfirmation
    case appearanceChanged, shortcutsChanged, resizeCommand
}

public enum Connection: String {
    case offline = "Offline", connecting = "Connecting", online = "Connected"
}

@MainActor @Observable
public final class Studio {
    let voice = VoiceController()
    let cloudVoice = CloudVoiceSession()
    let listening = ListeningSession()
    let live = LiveSession()
    let documents = DocumentOpening()
    let liveFiles = LiveFiles()
    let music = MusicPlayback()
    let localAudio = LocalAudio()
    let reader = PDFReaderSession()
    var liveFileReview: Bool {
        documents.needsReview || liveFiles.needsReview || localAudio.needsReview || reader.needsReview
    }

    var liveToolReview: Bool { music.needsReview || liveFileReview }
    @ObservationIgnored var arrows = ArrowControls()
    var fileVoice: FileCommandDraft?
    let speaker = Speaker()
    // A lock also retires launches whose task ID hasn't arrived yet. Only
    // registering a command during a new submission can restore its speech.
    struct SpeechAfterLock {
        var acceptingLaunch = false
        var command: String?
    }
    @ObservationIgnored private(set) var speechAfterLock: SpeechAfterLock?
    public var appleSpeechNetwork = false {
        didSet { if appleSpeechNetwork != oldValue { live.stop(self); arrows.stop(self) } }
    }
    public var voiceTranscript = ""
    public var lastVoiceMS: Double?
    public var labels: [String] = ["PUBLIC"] {
        didSet {
            if oldValue != labels {
                live.stop(self)
                arrows.stop(self)
                closeInquiry()
                endDestinations("Data permissions changed. Later steps were cleared.", cancelChild: true)
            }
        }
    }
    public var externalLabels: [String] = ["PUBLIC"] {
        didSet {
            if oldValue != externalLabels {
                live.stop(self)
                arrows.stop(self)
                closeInquiry()
                endDestinations(
                    "Sharing permissions changed. Later steps were cleared.", cancelChild: true)
            }
        }
    }
    static let preferencesKey = "orbit.preferences.v1"
    var damagedPreferences = false
    public var preferences: Preferences {
        didSet {
            if oldValue != preferences { live.stop(self); arrows.stop(self); closeInquiry() }
            if oldValue != preferences && (selectingTab != nil || provisionalTab != nil) {
                declineRemote()
            }
            if oldValue.provider != preferences.provider
                || oldValue.decision != preferences.decision || oldValue.profiles != preferences.profiles
                || oldValue.localOnly != preferences.localOnly
            {
                credentials.forget()
            }
            if !damagedPreferences, let defaults {
                do {
                    defaults.set(try PreferencesArchive.encode(preferences), forKey: Self.preferencesKey)
                } catch {
                    damagedPreferences = true
                    emergencyStop()
                }
            }
            if oldValue.localOnly != preferences.localOnly && preferences.localOnly {
                cancelVoice()
                cloudVoice.disable()
                appleSpeechNetwork = false
                externalLabels = ["PUBLIC"]
            }
            if oldValue.transcriptionModel != preferences.transcriptionModel {
                cancelVoice()
                cloudVoice.disable()
            }
            if oldValue.speakResponses && !preferences.speakResponses { speaker.stop() }
            enforceRestrictions(previous: oldValue)
            if oldValue.appearance != preferences.appearance { present(.appearanceChanged) }
            if oldValue.commandShortcut != preferences.commandShortcut
                || oldValue.voiceShortcut != preferences.voiceShortcut
            {
                present(.shortcutsChanged)
            }
        }
    }
    public var libraryTab = 0
    var inquiry: LocalInquiry?
    var destinations: DestinationRun?
    var librarySession = UUID()
    public func closedWorkspace() {
        if fileVoice != nil { cancelVoice() }
        // AppKit keeps this window alive for reopening from the menu bar.
        // Retire any folder selection and ephemeral sharing or workflow inputs.
        librarySession = UUID()
        if page == .library { page = .agents }
    }
    var diagnosticsTab = 0
    public var page = Destination.agents
    @ObservationIgnored private var reissues: [String: UUID] = [:]
    public var setting = Setting.general
    public var draft = "" {
        didSet {
            if oldValue != draft {
                if draft.isEmpty {
                    draftForeground = nil
                } else if oldValue.isEmpty, target == "automatic", followup == nil {
                    draftForeground = foregroundRevision
                }
                arrows.editing(self)
                closeInquiry()
                routePreview = nil
                if selectingTab != nil { cancelTabSelection() }
            }
        }
    }
    public var finishOnMatch = false
    public var verifyText = "" {
        didSet {
            if verifyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finishOnMatch = false
            }
        }
    }
    var offersEarlyCompletion: Bool {
        mode != .dryRun && mode != .guide && !preferences.readOnly && followup == nil
    }
    public var showVerification = false
    public var confirmRemote = false
    var pendingRemote: CommandScope?
    var commandSession = UUID()
    var foregroundRevision = UUID()
    var draftForeground: UUID?
    var commandBarVisible = false
    @ObservationIgnored var selectingTab: String?
    @ObservationIgnored var provisionalTab: TabBinding?
    @ObservationIgnored var environment: CommandEnvironment
    public internal(set) var routePreview: String?
    var previewingWebsite = false
    @ObservationIgnored var automaticTasks: [String: ContinuationAuthority] = [:]
    public var listeningReview = false
    public var policyRevision = 0 {
        didSet { if policyRevision != oldValue { live.stop(self); arrows.stop(self) } }
    }
    var cancellationGeneration = UUID()
    public var target = "demo" {
        didSet {
            if oldValue != target {
                live.stop(self, restore: false)
                arrows.stop(self)
                closeInquiry()
            }
        }
    }
    public var mode: Mode {
        didSet {
            if oldValue != mode {
                live.stop(self, restore: false)
                arrows.stop(self)
                closeInquiry()
                routePreview = nil
                if selectingTab != nil { cancelTabSelection() }
            }
        }
    }
    public var address = "" {
        didSet { if oldValue != address { arrows.stop(self) } }
    }
    public var customPatterns = "" {
        didSet { if oldValue != customPatterns { closeInquiry(); updateLivePolicies() } }
    }
    public var selected: String? {
        didSet { if oldValue != selected && selected != activeCommand { arrows.stop(self) } }
    }
    public var commandExpanded = false
    public var reviewId: String?
    public var followup: String? {
        didSet { if oldValue != followup { arrows.stop(self) } }
    }
    public var status: String?
    public var problem: String?
    public var shortcutIssue: String?
    public var installedHotkeys = false
    // Keep a routing fence after idle expiry. An ongoing dictation for a
    // private page must never fall through to a different foreground app.
    var readyWorkspace: String?
    public var activeCommand: String? {
        didSet {
            // Follow-ups register the same ID again after submission.
            if speechAfterLock?.acceptingLaunch == true { speechAfterLock?.command = activeCommand }
            if oldValue != activeCommand {
                arrows.stop(self)
                readyWorkspace = commandAgent?.awaitingInstruction == true ? activeCommand : nil
            }
        }
    }
    public var snapshot = Snapshot()
    public var connection = Connection.offline {
        didSet { if connection != .online { live.stop(self) } }
    }
    public var emergency = false
    public private(set) var awaitingStop = false
    public var launching = false {
        didSet {
            if oldValue != launching { speechAfterLock?.acceptingLaunch = launching }
        }
    }
    @ObservationIgnored public internal(set) var setupBounds = [String: CGRect]()
    public var setupStep = 0
    public var demoID: String?
    @ObservationIgnored let native = NativeCoordinator()
    public var windows: [WindowChoice] = []
    public var pickingDisplays = false
    var displaySelection: DisplaySelection?
    @ObservationIgnored var displayLayouts: [String: String] = [:]
    @ObservationIgnored var displayTitles: [String: String] = [:]
    @ObservationIgnored var nativeTitles: [String: String] = [:]
    public var nativeWindowId: UUID?
    public var applicationURL: URL?
    public var nativeApp: String?
    public var nativeName: String?
    public var isTesting: Bool { defaults == nil }
    public var canDispatch: Bool {
        connection == .online && !emergency && !launching && !damagedPreferences
    }
    public var active: [Agent] { snapshot.tasks.filter(\.active) }
    public var inspected: Agent? {
        snapshot.tasks.first { $0.id == selected } ?? snapshot.tasks.first
    }
    public var commandAgent: Agent? { snapshot.tasks.first { $0.id == activeCommand } }
    public var review: Agent? {
        snapshot.tasks.first { $0.id == reviewId && $0.canContinue && $0.confirmation != nil }
    }
    public var config: EngineConfiguration
    @ObservationIgnored public var present: (Presentation) -> Void = { _ in }
    @ObservationIgnored let credentials: CredentialSession
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored public lazy var client = EngineClient { [weak self] event in self?.receive(event)
    }
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var restarting = false
    @ObservationIgnored private var intentionalShutdown = false
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var dismissed = Set<String>()
    @ObservationIgnored var withdrawnReviews = Set<String>()
    @ObservationIgnored var runProviders: [String: Set<ProviderKind>] = [:]
    @ObservationIgnored var localRoles: [String: Set<LocalInput.Role>] = [:]
    @ObservationIgnored var remoteEndpoints: [String: [String]] = [:]
    @ObservationIgnored var recipients: [String: [String]] = [:]
    @ObservationIgnored var activeScopes: [String: String] = [:]
    @ObservationIgnored var pendingLandings: [String: [String]] = [:]
    @ObservationIgnored var runPolicy: [String: Policy] = [:]
    // Start replies and coalesced state events travel independently. A snapshot
    // from just before a new grant must not discard that grant's policy.
    @ObservationIgnored var awaitingSnapshot = Set<String>()
    @ObservationIgnored var unpublishedScrolls = Set<String>()
    @ObservationIgnored var quickScrollEpoch = UUID()
    @ObservationIgnored var taskTabs: [String: TabBinding] = [:]
    @ObservationIgnored var statusTask: Task<Void, Never>?

    public init(testDirectory: URL? = nil, credentials: CredentialSession = CredentialSession()) {
        self.credentials = credentials
        let defaults: UserDefaults? = testDirectory == nil ? .standard : nil
        self.defaults = defaults
        var prefs = Preferences()
        var damaged = false
        if let archive = defaults?.object(forKey: Self.preferencesKey) {
            if let data = archive as? Data, let decoded = try? PreferencesArchive.decode(data) {
                prefs = decoded
            } else {
                damaged = true
                // Route to Storage from the main workspace. Do not replace the old policy.
                prefs.onboarded = true
            }
        }
        self.preferences = prefs
        self.mode = prefs.startMode
        self.environment = testDirectory == nil ? .live : .unavailable
        self.target = prefs.onboarded ? "automatic" : "demo"
        self.config = .local(testDirectory: testDirectory)
        self.damagedPreferences = damaged
        adjustMode()
    }

    public func open(_ destination: Destination) {
        page = destination
        present(.workspace)
    }
    public func settings(_ section: Setting) {
        setting = section
        present(.settings)
    }
    public func newAgent(for tab: TabBinding? = nil) {
        guard orderedRun == nil else {
            notify("Finish or stop this command before starting a new one.")
            present(.command)
            return
        }
        destinations = nil
        if let tab {
            guard !launching else {
                problem = "Wait for the current task to start."
                return
            }
            if let reason = tabUsage(tab).issue {
                problem = reason
                return
            }
        }
        endCommandEntry()
        draft = ""
        showVerification = false
        verifyText = ""
        activeCommand = nil
        followup = nil
        commandExpanded = false
        mode = preferences.startMode
        target = tab?.target ?? (preferences.onboarded ? "automatic" : "demo")
        adjustMode()
        present(.command)
    }
    /// Inspecting a result should not implicitly dismiss the remaining
    /// review. Leave the command bar visible alongside the workspace.
    public var keepReviewVisible: Bool {
        live.active || inquiry != nil || orderedRun?.nextReview != nil || orderedRun?.phase == .consent
    }

    public func endCommandEntry(keepVisible: Bool = false) {
        if !keepVisible { commandBarVisible = false }
        live.stop(self)
        arrows.stop(self)
        closeInquiry()
        if let batch = orderedRun, batch.nextReview != nil {
            batch.nextReview = nil
            batch.reviewStatus = .cleared
        }
        if orderedRun?.phase == .consent {
            endDestinations("Destination review closed. Later steps will not run.")
        }
        cancelVoice()
        cancelTabSelection()
        listeningReview = false
        commandSession = UUID()
        routePreview = nil
        pendingRemote = nil
        confirmRemote = false
    }
    public func toggleVoiceSession() {
        if cloudVoice.enabled {
            notify("Continuous listening requires Apple Speech or local Whisper.")
            return
        }
        if listeningContinuously {
            cancelVoice()
        } else if canDispatch && !microphoneActive {
            if canListenBetweenTurns {
                toggleContinuousListening()
            } else {
                present(.command)
                listeningReview = true
            }
        }
    }
    public func beginCommandEntry() {
        commandBarVisible = true
    }
    public func foregroundChanged() {
        // Deliberately ignore notification.userInfo. No identities, window
        // titles or app switching history needed to invalidate a phrase.
        arrows.stop(self)
        foregroundRevision = UUID()
    }
    public func notify(_ message: String) {
        statusTask?.cancel()
        status = message
        statusTask = Task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            status = nil
        }
    }
    func run(_ job: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await job() } catch is CancellationError { return } catch { report(error) }
        }
    }

    func report(_ error: Error) {
        problem = (error as? LocalizedError)?.errorDescription ?? "The local operation failed."
    }

    public func connect() async {
        guard connection == .offline else { return }
        intentionalShutdown = false
        problem = nil
        connection = .connecting
        session = UUID()
        let current = session
        do {
            let first = try await client.start(config)
            guard session == current else { return }
            connection = .online
            if emergency { try await client.control(.stop) }
            apply(first)
            try await client.configure(limit: preferences.maxTasks, retention: preferences.retentionDays)
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(6)) } catch { break }
                    guard let self, self.session == current else { return }
                    do { try await self.client.health() } catch is CancellationError {
                        // A priority stop invalidates unsent health checks.
                        if Task.isCancelled { return }
                        continue
                    } catch {
                        if self.session == current && !Task.isCancelled {
                            self.lost()
                            await self.client.shutdown()
                        }
                        return
                    }
                }
            }
            restarting = false
        } catch {
            if current == session {
                await client.shutdown()
                connection = .offline
                retireSession()
                report(error)
            }
        }
    }

    func apply(_ next: Snapshot) {
        speakCompleted(next)
        snapshot = next
        live.appWindow.reconcile(self)
        arrows.reconcile(self)
        if let review = inquiry,
            review.directSource.map({ reviewedResult($0) == nil }) == true
                || review.sources.contains(where: {
                    review.included.contains($0.id) && reviewedResult($0) == nil
                })
        {
            closeInquiry()
            problem = "A selected result changed. The draft review was cleared."
        }
        if commandAgent?.awaitingInstruction == true { readyWorkspace = activeCommand }
        if let approval = pendingRemote {
            let withdrawn =
                approval.followup.map { !canContinueTask($0) }
                ?? approval.tab.map { tabUsage($0).issue != nil } ?? false
            let staleTurn = !readyTurnStillCurrent(approval.route)
            if withdrawn || staleTurn {
                declineRemote()
                if staleTurn {
                    problem = "The workspace changed. Check the task before sending this follow-up."
                }
            }
        }
        for task in next.tasks {
            if !task.canContinue {
                native.halt(task.id, revoke: true, finishAnnotation: task.state == .completed)
            } else if task.state == .paused {
                native.halt(task.id)
            }
        }
        if next.stopped && !emergency {
            emergency = true
            interrupt()
        }
        let published = Set(next.tasks.map(\.id))
        awaitingSnapshot.subtract(published)
        unpublishedScrolls.formIntersection(awaitingSnapshot)
        let running = Set(next.tasks.filter { !$0.state.isTerminal }.map(\.id)).union(awaitingSnapshot)
        runPolicy = runPolicy.filter { running.contains($0.key) }
        let known = published.union(awaitingSnapshot)
        automaticTasks = automaticTasks.filter { known.contains($0.key) }
        taskTabs = taskTabs.filter { known.contains($0.key) }
        for task in next.tasks where task.target.hasPrefix("chrome:") && taskTabs[task.id] == nil {
            taskTabs[task.id] = assignedTab(task.target)
        }
        activeScopes = activeScopes.filter { known.contains($0.key) }
        pendingLandings = pendingLandings.filter { known.contains($0.key) }
        for task in next.tasks where pendingLandings[task.id] != nil {
            pinLanding(task)
        }
        displayLayouts = displayLayouts.filter { known.contains($0.key) }
        displayTitles = displayTitles.filter { known.contains($0.key) }
        nativeTitles = nativeTitles.filter { known.contains($0.key) }
        runProviders = runProviders.filter { running.contains($0.key) }
        localRoles = localRoles.filter { running.contains($0.key) }
        remoteEndpoints = remoteEndpoints.filter { running.contains($0.key) }
        recipients = recipients.filter { known.contains($0.key) }
        let shown = Set(next.tasks.compactMap(\.confirmation?.nonce))
        dismissed.formIntersection(shown)
        withdrawnReviews.formIntersection(shown)
        if review == nil {
            reviewId = nil
            present(.dismissConfirmation)
            if let candidate = next.tasks.first(where: { task in
                task.canContinue
                    && (task.confirmation.map {
                        !dismissed.contains($0.nonce) && !withdrawnReviews.contains($0.nonce)
                    } ?? false)
            }), !emergency {
                reviewId = candidate.id
                present(.confirmation)
            }
        }
        checkDestinations()
    }

    private func receive(_ event: Incoming) {
        switch event {
        case .snapshot(let snapshot): apply(snapshot)
        case .native(let request):
            native.accept(request, studio: self)
        case .cancelNative(let id, let willResume):
            native.halt(id)
            let userRequested = reissues.removeValue(forKey: id) != nil
            if willResume && userRequested && !emergency && connection == .online {
                native.resume(id)
            }
        case .disconnected:
            if !intentionalShutdown { lost() }
        }
    }

    private func lost() {
        guard connection != .offline else { return }
        emergency = true
        interrupt()
        monitor?.cancel()
        session = UUID()
        connection = .offline
        retireSession()
        problem = IPCError.offline.localizedDescription
        if preferences.autoRestart && !restarting {
            restarting = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                if !intentionalShutdown { await connect() }
            }
        }
    }

    private func interrupt() {
        live.stop(self, cancelWork: false)
        arrows.stop(self, pausePending: false)
        closeInquiry()
        endDestinations(emergency ? "Emergency stop." : "Paused all. Later steps were cleared.")
        cancelTabSelection()
        cancelVoice()
        reissues.removeAll()
        native.haltAll(revoke: emergency)
        if emergency {
            lockCredentials()
            pickingDisplays = false
            displaySelection = nil
            if target.hasPrefix("display:") { selectTarget("demo") }
        }
        cancellationGeneration = UUID()
        confirmRemote = false
        pendingRemote = nil
        reviewId = nil
        present(.dismissConfirmation)
    }

    public func lockCredentials() {
        live.stop(self)
        arrows.stop(self)
        speechAfterLock = SpeechAfterLock()
        closeInquiry()
        endDestinations("Credentials locked. Later steps were cleared.", cancelChild: true)
        cancelTabSelection()
        cancelVoice()
        cloudVoice.disable()
        appleSpeechNetwork = false
        credentials.lock()
        pendingRemote = nil
        confirmRemote = false
    }

    private func retireSession() {
        closedWorkspace()
        destinations = nil
        awaitingSnapshot.removeAll()
        unpublishedScrolls.removeAll()
        apply(.init())
        selected = nil
        activeCommand = nil
        followup = nil
    }

    public func shutdown() async {
        intentionalShutdown = true
        emergency = true
        interrupt()
        session = UUID()
        monitor?.cancel()
        await client.shutdown()
        connection = .offline
        retireSession()
    }

    public func emergencyStop() {
        emergency = true
        interrupt()
        if connection == .online, !awaitingStop {
            awaitingStop = true
            Task(priority: .high) { [self] in
                defer { awaitingStop = false }
                do {
                    try await client.control(.stop)
                } catch {
                    problem =
                        "The engine did not acknowledge the stop. Check the target before restarting."
                }
            }
        }
        open(.agents)
    }

    public func resetStop() {
        guard !awaitingStop, emergency, connection == .online else { return }
        let attempt = cancellationGeneration
        run { [self] in
            guard attempt == cancellationGeneration else { return }
            try await client.control(.resetStop)
            let fresh = try await client.snapshot()
            guard attempt == cancellationGeneration else { return }
            emergency = fresh.stopped
            apply(fresh)
        }
    }

    public func pauseAll() {
        interrupt()
        run { [self] in try await client.control(.pauseAll) }
    }

    func prepareReissue(_ id: String) -> UUID {
        let token = UUID()
        if !emergency && connection == .online { reissues[id] = token }
        return token
    }

    func finishReissue(_ id: String, token: UUID) {
        if reissues[id] == token { reissues[id] = nil }
    }

    public func control(_ action: TaskControl, _ id: String) {
        if id == activeCommand { arrows.stop(self, pausePending: false) }
        if let batch = orderedRun, batch.child == id {
            if action == .pause { batch.phase = .paused }
            if action == .resume && batch.phase == .paused { batch.phase = .running }
        }
        if orderedRun?.child == id,
            action == .cancel || action == .revoke || action == .intervene
        {
            endDestinations("This step was interrupted. Later steps were cleared.")
        }
        if action == .finishWorkspace {
            guard snapshot.tasks.contains(where: { $0.id == id && $0.awaitingInstruction == true })
            else { return }
        }
        reissues[id] = nil
        if action == .resume {
            guard !emergency else { return }
            if let task = snapshot.tasks.first(where: { $0.id == id }), task.requiresRestart == true {
                problem = restartGuidance(for: task)
                return
            }
            native.resume(id)
        } else {
            native.halt(id, revoke: action == .cancel || action == .revoke)
        }
        run { [self] in
            do {
                try await client.control(action, id: id)
                if action == .finishWorkspace, readyWorkspace == id {
                    readyWorkspace = nil
                    if followup == id { followup = nil }
                }
            } catch { native.halt(id); throw error }
        }
    }

    public func dismissReview() {
        if let nonce = review?.confirmation?.nonce { dismissed.insert(nonce) }
        reviewId = nil
        present(.dismissConfirmation)
    }

    public func decide(_ task: Agent, allow: Bool, routineNavigation: Bool = false) {
        guard let confirmation = task.confirmation, canDispatch,
            !withdrawnReviews.contains(confirmation.nonce),
            snapshot.tasks.first(where: { $0.id == task.id && $0.canContinue })?.confirmation?.nonce
                == confirmation.nonce
        else { return }
        if !allow && orderedRun?.child == task.id {
            endDestinations("Action declined. Later steps were cleared.")
        }
        if task.id == reviewId { dismissReview() }
        if allow {
            guard confirmation.expiresAt > Date().timeIntervalSince1970 else {
                control(.pause, task.id)
                notify("Approval expired. Resume for a new proposal.")
                return
            }
            native.permit(task.id, confirmation)
        }
        run { [self] in
            do {
                try await client.approve(
                    id: task.id, nonce: confirmation.nonce, allow: allow,
                    routineNavigation: allow && confirmation.routineNavigation != nil
                        && routineNavigation)
            } catch {
                native.halt(task.id); throw error
            }
        }
    }
}
