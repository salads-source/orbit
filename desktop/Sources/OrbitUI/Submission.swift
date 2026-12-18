import AppKit
import OrbitAccessibility
import OrbitCapture
import OrbitCore
import OrbitIPC
import UniformTypeIdentifiers

enum TabUsage {
    case ready, starting, unavailable, restricted
    case occupied(Agent)

    var label: String {
        switch self {
        case .ready: return "Ready"
        case .starting: return "Starting"
        case .unavailable: return "Unavailable"
        case .restricted: return "Restricted"
        case .occupied(let task):
            if task.state == .paused || task.requiresRestart == true { return "Paused" }
            if task.confirmation != nil { return "Needs approval" }
            return task.state == .waitingForUser ? "Needs review" : "In use"
        }
    }

    var issue: String? {
        switch self {
        case .ready: nil
        case .occupied, .starting: "This tab is in use. Choose “Inspect” in Orbit’s Chrome pane."
        case .restricted: "Check Chrome and website restrictions in Privacy."
        case .unavailable: "This Chrome assignment changed. Check the assigned tabs and choose again."
        }
    }
}

extension Studio {
    func assignedTab(_ target: String) -> TabBinding? {
        guard snapshot.browserConnected, target.hasPrefix("chrome:") else { return nil }
        let matches = snapshot.bindings.filter { $0.target == target }
        return matches.count == 1 ? matches.first : nil
    }

    func tabUsage(_ tab: TabBinding) -> TabUsage {
        guard assignedTab(tab.target) == tab else { return .unavailable }
        // Paused agents and pending approvals still own their tab. Do not use
        // the dashboard's active count to decide whether a tab can be reused.
        if let owner = snapshot.tasks.first(where: { $0.target == tab.target && !$0.state.isTerminal }) {
            return .occupied(owner)
        }
        if awaitingSnapshot.contains(where: { taskTabs[$0]?.target == tab.target }) {
            return .starting
        }
        if preferences.excludesChrome
            || (!preferences.sites.isEmpty && !preferences.sites.contains(tab.origin))
        {
            return .restricted
        }
        return .ready
    }

    func currentTab(for task: Agent) -> TabBinding? {
        guard let tab = taskTabs[task.id], assignedTab(task.target) == tab else { return nil }
        return tab
    }

    func reusableTab(for task: Agent) -> TabBinding? {
        guard task.state.isTerminal, let tab = currentTab(for: task),
            case .ready = tabUsage(tab)
        else { return nil }
        return tab
    }

    func inspectOwner(_ tab: TabBinding) {
        guard case .occupied(let task) = tabUsage(tab) else { return }
        selected = task.id
        open(.agents)
    }

    public var supportedModes: [Mode] {
        if target == "automatic" { return [.dryRun, .guide, .background, .companion, .autonomous] }
        if target.hasPrefix("display:") { return [.dryRun, .guide] }
        if target.hasPrefix("native:") { return [.dryRun, .guide, .background, .companion] }
        if target.hasPrefix("chrome:") { return [.dryRun, .guide, .background] }
        return [.dryRun, .guide, .autonomous]
    }

    func adjustMode() {
        if !supportedModes.contains(mode) { mode = .dryRun }
    }

    func selectTarget(_ value: String) {
        if target != value { endCommandEntry(keepVisible: true) }
        target = value
        adjustMode()
        present(.resizeCommand)
    }

    public func chooseApplication(exclude: Bool = false) {
        guard !isTesting else { return }
        let picker = NSOpenPanel()
        picker.title = exclude ? "Exclude application" : "Choose an application"
        picker.prompt = exclude ? "Exclude" : "Choose"
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.begin { [weak self] result in
            guard let self, result == .OK, let url = picker.url,
                let bundle = Bundle(url: url)?.bundleIdentifier
            else { return }
            if exclude {
                self.preferences.excludedApps.insert(bundle)
            } else if bundle != Brand.bundleIdentifier && !self.preferences.excludedApps.contains(bundle)
            {
                self.applicationURL = url
                self.nativeWindowId = nil
                self.windows = []
                self.nativeApp = bundle
                self.refreshWindows()
                self.nativeName = url.deletingPathExtension().lastPathComponent
                self.selectTarget("native:" + bundle)
                self.present(.command)
            } else {
                self.problem = "This application is excluded from observation."
            }
        }
    }

    func targetName(_ id: String, task: Agent? = nil) -> String {
        if id == "automatic" { return "Automatic" }
        if id == "demo" { return "Offline demo" }
        if id.hasPrefix("display:") {
            if let task { return displayTitles[task.id] ?? id }
            return displaySelection?.title ?? "Choose displays"
        }
        if id == "web" {
            if let task {
                return task.preview?["origin"]?.string ?? activeScopes[task.id] ?? "Isolated browser"
            }
            return Self.webOrigin(address) ?? "Isolated browser"
        }
        if id == "chrome" || id.hasPrefix("chrome:") {
            if let binding = snapshot.bindings.first(where: { $0.target == id }) {
                return "\(binding.origin) · Tab \(binding.tabId)"
            }
            return task?.state.isTerminal == true ? "Chrome tab" : "Chrome · Assignment ended"
        }
        if let task, task.target == id, let name = nativeTitles[task.id] {
            return name + " · " + String(id.dropFirst("native:".count))
        }
        if id == nativeApp.map({ "native:" + $0 }), let nativeName { return nativeName }
        return String(id.dropFirst(id.hasPrefix("native:") ? 7 : 0))
    }

    func restartGuidance(for task: Agent) -> String {
        guard task.target.hasPrefix("chrome:") else {
            return "Check what changed before starting a new task. Request only the remaining work."
        }
        if currentTab(for: task) != nil {
            return
                "Check the tab, then cancel this task. Start a new task for any remaining work. You don’t need to assign the tab again."
        }
        return
            "Check the intended tab. Use Automatic for a fresh command there, or assign it in the extension. Ask only for the remaining steps."
    }

    static func webOrigin(_ url: String) -> String? {
        guard let parts = URLComponents(string: url),
            parts.scheme == "https" || parts.scheme == "http",
            let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
            parts.fragment == nil, parts.query == nil, !url.contains("\\"),
            url.utf8.allSatisfy({ (33...126).contains($0) })
        else { return nil }
        var result = URLComponents()
        result.scheme = parts.scheme
        result.host = host.lowercased()
        let defaultPort = parts.scheme == "https" ? 443 : 80
        if parts.port != defaultPort { result.port = parts.port }
        return result.string
    }

    func scope(_ target: String, route: ResolvedCommand? = nil) throws -> String {
        guard !damagedPreferences else {
            throw UserIssue("Restore privacy settings in Storage before granting new access.")
        }
        if target == "demo" { return target }
        if target.hasPrefix("display:") {
            guard let selection = displaySelection, selection.target == target else {
                throw UserIssue("Choose displays and included applications first.")
            }
            try selection.validate(preferences)
            return target
        }
        let origin: String
        if target.hasPrefix("chrome:") {
            guard !preferences.excludesChrome else {
                throw UserIssue("Chrome is excluded in Privacy. Assigned tabs cannot be observed.")
            }
            guard let binding = assignedTab(target) else {
                throw UserIssue("This Chrome tab is no longer assigned. Assign it again in Chrome.")
            }
            if let reason = tabUsage(binding).issue { throw UserIssue(reason) }
            origin = binding.origin
        } else if target.hasPrefix("native:") {
            guard let bundle = route?.native?.bundle ?? nativeApp, "native:" + bundle == target,
                !preferences.excludedApps.contains(bundle), bundle != Brand.bundleIdentifier
            else { throw UserIssue("Choose a permitted application.") }
            if preferences.masks.contains(where: { key, value in
                key.hasPrefix("display:") && value.enabled && value.count > 0
            }) {
                throw UserIssue(
                    "A display mask cannot be projected onto a single window. Use the protected display scope."
                )
            }
            if (!preferences.sites.isEmpty
                || preferences.masks.contains(where: { key, value in
                    key.hasPrefix("http") && value.enabled && value.count > 0
                })),
                DisplaySafety.isBrowser(bundle, registered: DisplaySafety.webHandlers)
            {
                throw UserIssue("Use an assigned Chrome tab to preserve your website restrictions.")
            }
            return target
        } else if target == "web", let site = Self.webOrigin(route?.url ?? address) {
            origin = site
        } else {
            throw UserIssue("Enter an HTTP or HTTPS URL without credentials, a query or a fragment.")
        }
        guard preferences.sites.isEmpty || preferences.sites.contains(origin)
        else { throw UserIssue("The website is outside your allowlist.") }
        return origin
    }

    func policy(target: String, scope: String) -> Policy {
        let saved = preferences.masks[scope] ?? MaskSet()
        let patterns = customPatterns.split(separator: "\n").map(String.init)
        var policy = Policy(
            masks: saved.enabled ? saved.rectangles : [],
            hiddenIds: saved.enabled ? saved.hidden : [], patterns: patterns,
            categories: preferences.categories.sorted(), shareImage: preferences.shareImage)
        if !policy.masks.isEmpty {
            policy.maskWidth = saved.referenceWidth
            policy.maskHeight = saved.referenceHeight
        }
        policy.allowedTargets = [target]
        if scope.hasPrefix("http") { policy.allowedOrigins = [scope] }
        policy.excludedTargets = preferences.excludedApps.sorted().map { "native:" + $0 }
        return policy
    }

    var remoteTarget: String {
        if let route = pendingRemote?.route { return route.title }
        if let followup, let assigned = snapshot.tasks.first(where: { $0.id == followup }) {
            return targetName(assigned.target, task: assigned)
        }
        return targetName(target)
    }

    var remoteImages: Bool {
        if let id = pendingRemote?.followup ?? followup { return runPolicy[id]?.shareImage == true }
        return preferences.shareImage
    }

    var remoteRecipients: [String] {
        pendingRemote?.endpoints ?? recipients(for: followup)
    }

    func recipients(for followup: String?) -> [String] {
        if let followup { return remoteEndpoints[followup] ?? [] }
        let selected = [preferences.provider, preferences.decision].compactMap { $0 }
        return selected.compactMap { kind -> String? in
            let profile = preferences.profiles[kind] ?? Profile()
            if profile.isLocal(kind) { return nil }
            return profile.destination(kind)
        }
    }

    public func savePrivacy(_ scope: String, maskSet: MaskSet) {
        preferences.masks[scope] = maskSet.count > 0 ? maskSet : nil
        notify(
            "Protection updated. Run a fresh local preview. Information already sent to other apps or providers cannot be recalled."
        )
        updateLivePolicies(scope: scope)
    }

    func updateLivePolicies(scope: String? = nil) {
        endDestinations(
            "Privacy settings changed. Review the remaining destinations.", cancelChild: true)
        policyRevision += 1
        if connection == .online {
            revokeUnpublished(scope: scope)
            run { [self] in _ = try await client.call("end_learning", Empty(), as: Empty.self) }
        }
        struct RefreshPolicy: Encodable, Sendable { let id: String; let policy: Policy }
        struct Forget: Encodable, Sendable { let id: String }
        for task in snapshot.tasks {
            guard let saved = activeScopes[task.id] else { continue }
            if let origins = runPolicy[task.id]?.allowedOrigins, origins.count > 1,
                scope == nil || scope.map(origins.contains) == true
            {
                // Avoid silently applying a mask for one candidate to another.
                control(.revoke, task.id)
                continue
            }
            let matching = scope == nil || saved == scope
            let differentProjection =
                !matching
                && (task.target.hasPrefix("display:")
                    || (scope?.hasPrefix("display:") == true && task.target.hasPrefix("native:"))
                    || (scope?.hasPrefix("http") == true && task.target.hasPrefix("native:")))
            guard matching || differentProjection else { continue }
            if task.state.isTerminal {
                let reference = Forget(id: task.id)
                run { [self] in
                    _ = try await client.call("forget_context", reference, as: Empty.self)
                }
                continue
            }
            if differentProjection {
                control(.revoke, task.id)
                continue
            }
            native.halt(task.id)
            var updated = policy(target: task.target, scope: saved)
            // A new image permission requires a fresh start and destination review.
            updated.shareImage = updated.shareImage && runPolicy[task.id]?.shareImage == true
            runPolicy[task.id] = updated
            let change = RefreshPolicy(id: task.id, policy: updated)
            run { [self] in
                do {
                    _ = try await client.call("update_policy", change, as: Empty.self)
                } catch {
                    try await client.control(.revoke, id: task.id)
                    throw UserIssue("Revoked this task because its privacy policy could not be updated.")
                }
            }
        }
    }

    private func checkFixtureProvider(_ kind: ProviderKind) throws {
        guard isTesting, kind != .mock else { return }
        if kind == .apple {
            #if !ORBIT_APPLE_MODEL_TEST
                if !(target == "demo" && CommandLine.arguments.contains("--ui-check")
                    && CommandLine.arguments.contains("--check-local-planner"))
                {
                    throw UserIssue("Local model inference is disabled for fixture checks.")
                }
            #endif
            return
        }
        throw UserIssue("Only the offline mock is available to the test harness.")
    }

    func controlPhrase(_ phrase: String) -> Bool {
        guard let command = CommandIntent.control(phrase) else { return false }
        switch command {
        case "stop listening", "cancel dictation": arrows.stop(self); cancelVoice()
        case "finish workspace", "finish this workspace":
            if live.appWindow.engaged && live.appWindow.opening == nil {
                live.appWindow.clear(self)
            } else if let task = commandAgent, task.awaitingInstruction == true {
                control(.finishWorkspace, task.id)
            } else {
                notify("There’s no verified workspace waiting for a follow-up.")
            }
        case "stop", "stop all", "emergency stop": emergencyStop()
        case "pause all": pauseAll()
        case "pause", "continue", "resume", "cancel":
            if command == "cancel", inquiry != nil {
                closeInquiry()
                return true
            }
            if command == "cancel", orderedRun != nil {
                endDestinations("Command cancelled.", cancelChild: true)
                return true
            }
            if let batch = orderedRun, batch.child == nil {
                if command == "pause" {
                    endDestinations("Stopped before the next destination opened.")
                } else {
                    notify("There is no paused step to resume.")
                }
                return true
            }
            let task = commandAgent ?? inspected
            guard let task, !task.state.isTerminal else {
                notify("There’s no active task to \(command).")
                return true
            }
            control(command == "pause" ? .pause : command == "cancel" ? .cancel : .resume, task.id)
        default: return false
        }
        return true
    }

    public func submit(
        allowRemote: Bool = false, demo: Bool = false, executeDemo: Bool = false,
        localPreview: Bool = false, livePreview: Bool = false
    ) {
        submit(
            spokenFocus: nil, allowRemote: allowRemote, demo: demo, executeDemo: executeDemo,
            localPreview: localPreview, livePreview: livePreview)
    }

    func submit(
        spokenFocus: SpokenFocus?, allowRemote: Bool = false, demo: Bool = false,
        executeDemo: Bool = false, localPreview: Bool = false, livePreview: Bool = false
    ) {
        let local = demo || localPreview || livePreview
        let originalGoal =
            livePreview
            ? "Live preview"
            : localPreview
                ? "Read"
                : demo ? "Search for Orbit" : draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = live.active && !local ? LiveRequest.normalized(originalGoal) : originalGoal
        if !local, live.active,
            ["end live", "stop live", "end live session", "stop listening"].contains(goal.lowercased())
        {
            live.stop(self)
            draft = ""
            return
        }
        if !local && controlPhrase(goal) { draft = ""; return }
        if live.reviewing
            || (live.active
                && (liveToolReview || !live.choices.isEmpty))
        {
            return
        }
        if arrows.turn != nil {
            if !local && !allowRemote && arrows.grant != nil && !arrows.busy {
                arrows.send(draft, in: self)
            }
            return
        }
        if !local, !allowRemote, let task = commandAgent, task.target == "web",
            task.awaitingInstruction == true, task.mode == .autonomous,
            followup == task.id || (target == "automatic" && readyWorkspace == task.id),
            DirectArrow.recognizes(goal)
        {
            // Clear the unapproved command. Opening the menu must never
            // queue it for later, and activation needs an empty input.
            draft = ""
            if live.owns(task.id), arrows.canRequest(self),
                let direction = DirectArrow(id: task.id, goal: goal, readyAt: task.updatedAt)
            {
                live.send(direction, in: self)
                return
            }
            notify(
                arrows.canRequest(self)
                    ? "Enable arrow controls in the hand menu, then give the direction again."
                    : "Arrow controls need a writable, unmasked Ready page and local voice settings.")
            return
        }
        if let batch = orderedRun {
            if allowRemote, batch.phase == .consent, let route = pendingRemote?.route, canDispatch {
                prepareDestination(route, in: batch, consent: true)
            } else {
                notify("Finish or stop this command before sending another.")
            }
            return
        }
        guard canDispatch, !goal.isEmpty else { return }
        routePreview = nil
        problem = nil
        guard goal.unicodeScalars.count <= 4096 else {
            problem = "Use up to 4,096 characters for the instruction."
            return
        }
        if !local && followup == nil && !supportedModes.contains(mode) {
            problem = "Choose a mode supported by this target."
            return
        }
        if !local && followupUnavailable {
            problem = "This task can’t accept a follow-up. Check the target before starting a new task."
            return
        }
        if !allowRemote && pendingRemote != nil { return }
        if inquiry != nil {
            notify("Review the proposed steps or edit your instruction.")
            return
        }
        let send: @MainActor (ResolvedCommand?) -> Void = { [self] route in
            submitPrepared(
                route: route, goal: local ? goal : route?.goal ?? goal,
                allowRemote: allowRemote, demo: demo, executeDemo: executeDemo,
                localPreview: localPreview, livePreview: livePreview)
        }
        if target == "automatic", !demo, followup == nil, !allowRemote {
            destinations = nil
            let request = local ? draft : goal
            let proceed: @MainActor () -> Void = { [self] in
                if consultTools(request, preview: local) { return }
                if beginDestinations(request, preview: local) { return }
                if !local, mode == .background, let app = CommandIntent.appGoal(request) {
                    switch app {
                    case .explicit(let instruction):
                        guard CommandIntent.AppGoal.usable(instruction) else {
                            problem = "Give the app a task. Approvals belong in the review panel."
                            return
                        }
                    case .prefixes(let parts):
                        prepareNamedGoal(parts, send: send)
                        return
                    }
                }
                prepareAutomatic(
                    goal: goal, localPreview: localPreview, livePreview: livePreview,
                    spokenFocus: spokenFocus, send: send)
            }
            let ordinary: @MainActor () -> Void = { [self] in
                if let candidates = CommandIntent.comparisonCandidates(request) {
                    reviewComparison(request, candidates: candidates, preview: local, fallback: proceed)
                } else {
                    proceed()
                }
            }
            if live.active, !local {
                live.route(request, in: self, fallback: ordinary)
            } else {
                ordinary()
            }
        } else if !local, !allowRemote, let followup, let task = commandAgent,
            task.id == followup, task.target.hasPrefix("native:"), task.awaitingInstruction == true
        {
            // The inspector's Follow up button needs the same one-turn
            // timestamp as an implicit question in the command bar.
            guard pinnedAutomaticWorkspace?.id == task.id,
                automaticTasks[task.id] == ContinuationAuthority(CommandScope(self))
            else {
                problem = "The original window or permissions changed. Start a new task."
                return
            }
            send(
                ResolvedCommand(
                    target: task.target, title: targetName(task.target, task: task), mode: task.mode,
                    goal: CommandIntent.followupBody(goal), continuation: task.id,
                    readyAt: task.updatedAt, readyOrigin: task.target))
        } else {
            send(allowRemote ? pendingRemote?.route : nil)
            if !launching && pendingRemote == nil { cancelTabSelection() }
        }
    }

    func submitPrepared(
        route: ResolvedCommand?, goal: String, allowRemote: Bool, demo: Bool,
        executeDemo: Bool, localPreview: Bool, livePreview: Bool, batch: DestinationRun? = nil
    ) {
        let local = demo || localPreview || livePreview
        let offlineDemo = route?.target == "demo"
        let cues = live.active && !local && route?.followCues == true
        let localAppLaunch = live.active && route?.launchIfNeeded == true && goal == "Open application"
        let localLaunch =
            localAppLaunch
            || (live.active && route?.openOnly == true
                && route?.target == "web" && (!cues || preferences.provider == .mock))
        let selectedTarget = demo ? "demo" : route?.target ?? target
        let context = CommandScope(self, route: route)
        // An older task can point at exactly the same provider but retain
        // a broader data grant. Live consent is bound to this session's jobs.
        if !local, let followup = context.followup, live.active, !live.owns(followup) {
            problem = "End Live before continuing an agent from another session."
            return
        }
        let previousTask = snapshot.tasks.first { $0.id == context.followup }
        let destination = previousTask?.target ?? selectedTarget
        let browser = destination == "web" || destination.hasPrefix("chrome:")
        // This exact source step uses an engine read of filtered semantics.
        // No credential, image or decision model is needed for collection.
        let excerptOnly =
            batch != nil && (browser || batch?.comparisonApps.isEmpty == false)
            && goal == "Read the visible text" && !local
        let scrollGoal = !local && browser ? CommandIntent.browserScroll(goal) : nil
        let directScroll: ScrollReview? =
            scrollGoal == nil ? nil : (preferences.quickScroll ? .immediate : .review)
        let instruction =
            scrollGoal ?? (route == nil && followup != nil ? CommandIntent.followupBody(goal) : goal)
        let scrollEpoch = quickScrollEpoch
        let actionMode = previousTask?.mode ?? route?.mode ?? mode
        let plannerScroll =
            !local && browser && directScroll == nil && route?.openOnly != true && !excerptOnly
            && preferences.quickScroll && preferences.plannerScroll && !preferences.readOnly
            && (actionMode == .background || actionMode == .autonomous)
        let usesScrollPermission = directScroll == .immediate || plannerScroll
        if directScroll != nil && (preferences.readOnly || actionMode == .guide) {
            problem = "Scrolling needs a writable browser task. Guide and read-only tasks cannot scroll."
            return
        }
        if !demo && (local || context.followup == nil) && selectedTarget.hasPrefix("chrome:") {
            guard let tab = assignedTab(selectedTarget), route == nil || route?.binding == tab else {
                problem = "This Chrome tab is no longer assigned. Assign it again in Chrome."
                return
            }
            if let reason = tabUsage(tab).issue {
                problem = reason
                return
            }
        }
        if !local && followup == nil && target.hasPrefix("display:") && !remoteRecipients.isEmpty {
            problem = "Display observation requires a local planner and local decision model."
            return
        }
        if allowRemote {
            let approved = pendingRemote
            pendingRemote = nil
            confirmRemote = false
            guard !local, approved == context, readyTurnStillCurrent(route) else {
                problem = "The task changed. Review the instruction and destination again."
                return
            }
            do { try validateOpenApp(route) } catch { report(error); return }
        } else if !local && !offlineDemo && !excerptOnly && directScroll == nil
            && !localLaunch
            && (route?.openApp != nil
                // Dictation may have omitted the boundary of a longer name.
                // Check the chosen recipient before sharing any window data.
                || (!context.endpoints.isEmpty
                    && (route?.inferredAppBoundary == true || !live.allows(self, scope: context))))
        {
            guard context.endpoints.isEmpty || !preferences.localOnly else {
                problem = "Local-only mode is on. Choose a local provider in Models."
                return
            }
            pendingRemote = context
            confirmRemote = true
            return
        }
        if let id = context.followup, !local {
            launching = true
            run { [self] in
                defer { launching = false }
                guard context == CommandScope(self, route: route), !emergency, canContinueTask(id),
                    readyTurnStillCurrent(route)
                else {
                    throw CancellationError()
                }
                let token = prepareReissue(id)
                defer { finishReissue(id, token: token) }
                try await client.followup(
                    id: id, goal: instruction, directScroll: directScroll, plannerScroll: plannerScroll,
                    readyAt: route?.readyAt)
                guard context.liveID == live.id else {
                    try? await client.control(.cancel, id: id)
                    return
                }
                if usesScrollPermission && scrollEpoch != quickScrollEpoch {
                    try? await client.control(.pause, id: id)
                    return
                }
                activeCommand = id
                if followup == id { self.followup = nil }
                if draft == context.draft { draft = "" }
            }
            return
        }
        let budget = batch?.budget ?? route?.remainingBudget
        let settings = budget?.limits ?? preferences
        let target = selectedTarget
        let mode =
            livePreview
            ? Mode.guide : local ? (executeDemo ? Mode.autonomous : .dryRun) : route?.mode ?? mode
        let url = target == "web" ? route?.url ?? address : nil
        let expected =
            batch.map { $0.last ? $0.finalCheck : "" }
            ?? verifyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !local && expected.unicodeScalars.count > 256 {
            problem = "Use up to 256 characters for the final text check."
            return
        }
        let chosen = route?.native ?? nativeSelection
        let display = target.hasPrefix("display:") ? displaySelection : nil
        let previous = cancellationGeneration
        let revision = policyRevision
        launching = true
        runForDestination(batch) { [self] in
            defer {
                if batch == nil || orderedRun === batch {
                    launching = false
                    if route != nil { cancelTabSelection() }
                }
            }
            if let batch, !batch.authorized(self) { throw CancellationError() }
            if target.hasPrefix("native:") {
                guard let chosen, target == "native:" + chosen.bundle else {
                    throw UserIssue("The application selection changed. Check the target and try again.")
                }
                guard AXIsProcessTrusted() else {
                    throw UserIssue(
                        "Check Accessibility for this copy of \(Brand.name) in Settings → Permissions.")
                }
                if (mode == .background || livePreview)
                    && DisplaySafety.isBrowser(
                        chosen.bundle, registered: DisplaySafety.webHandlers)
                {
                    throw UserIssue(
                        "Assign a Chrome tab for live previews and background work. A browser window can switch tabs."
                    )
                }
            }
            if target.hasPrefix("display:") {
                guard let display, display.target == target, display == displaySelection,
                    mode == .guide || mode == .dryRun
                else {
                    throw UserIssue("Display capture supports Guide and Dry run only.")
                }
            }
            var scope = try scope(target, route: route)
            var policy = policy(target: target, scope: scope)
            if let alternate = route?.wwwAlias {
                guard let url, permittedAlias(url) == alternate else { throw CancellationError() }
                policy.allowedOrigins.append(alternate)
            }
            guard (url?.unicodeScalars.count ?? 0) <= 2048 else {
                throw UserIssue("Use up to 2,048 characters for the starting URL.")
            }
            if !local && !offlineDemo && !excerptOnly && directScroll == nil && !localAppLaunch {
                try checkFixtureProvider(settings.provider)
                if let decision = settings.decision { try checkFixtureProvider(decision) }
            }
            var request = Start(
                goal: instruction, mode: mode, target: target, url: url,
                headless: context.liveID != nil && !isTesting ? false : settings.headless,
                policy: policy,
                readOnly: livePreview || display != nil || (!demo && settings.readOnly),
                ttlSeconds: settings.ttlMinutes * 60)
            request.livePreview = livePreview
            request.directScroll = directScroll
            request.plannerScroll = plannerScroll
            if directScroll != nil || excerptOnly || cues { request.policy.shareImage = false }
            request.openOnly = route?.openOnly == true && !local
            request.followCues = cues
            if batch == nil, !local, expected.isEmpty, let route {
                let retainBrowser =
                    (settings.keepWebsiteReady || context.liveID != nil)
                    && route.target == "web" && directScroll == nil
                    && mode == .autonomous && !route.openInChrome
                request.keepReady =
                    retainBrowser || route.canHoldWindow(request, liveID: context.liveID)
            }
            request.allowWwwRedirect = route?.wwwAlias != nil && route?.openInChrome != true
            request.launchIfNeeded = route?.launchIfNeeded == true && !local
            request.selectionId = route?.selectionID
            if !local {
                if !expected.isEmpty {
                    request.verifyText = expected
                    request.finishOnMatch = !excerptOnly && (batch?.finishEarly ?? context.finishOnMatch)
                }
                if display == nil {
                    request.labels = labels
                    request.externalLabels = externalLabels
                }
            }
            request.maxSteps = settings.maxSteps
            request.allowVisualInput =
                target.hasPrefix("native:") && settings.allowVisualInput && !excerptOnly
                && (mode == .dryRun || mode == .companion)
            request.maxTokens = settings.maxTokens
            request.maxRetries = cues ? 0 : settings.maxRetries
            request = try await ProviderAccess.configure(
                request, settings: settings,
                offline: local || offlineDemo || excerptOnly || directScroll != nil || localAppLaunch,
                credentials: credentials
            ) {
                !emergency && previous == cancellationGeneration && revision == policyRevision
                    && connection == .online
                    && (batch?.authorized(self) ?? true)
                    && ((local && route == nil) || context == CommandScope(self, route: route))
            }
            // A Keychain prompt can outlive an application or its process.
            try validateOpenApp(route)
            let selected = request.provider
            var binding = context.tab
            if route?.openInChrome == true {
                // A new signed-in tab has a real network effect. Create it
                // exactly once, after validating the provider and consent.
                guard let url, !local, mode == .background, !request.readOnly,
                    !preferences.excludesChrome,
                    preferences.openSitesInChrome, try permittedSite(url) == scope,
                    context == CommandScope(self, route: route)
                else { throw CancellationError() }
                guard batch?.authorized(self) ?? true else { throw CancellationError() }
                // The RPC can create a real tab. Drain its reply even on
                // cancellation so that we can retire a late attachment.
                batch?.preparation = nil
                let (tab, pin) = try await bindChrome(allowed: policy.allowedOrigins, opening: url)
                request.selectionId = pin
                guard policy.allowedOrigins.contains(tab.origin) else {
                    throw UserIssue("The new tab left the requested website.")
                }
                scope = tab.origin
                request.target = tab.target
                request.policy.allowedTargets = [tab.target]
                request.policy.allowedOrigins = [scope]
                request.url = nil
                binding = tab
            }
            if request.target.hasPrefix("chrome:") {
                guard let tab = binding, tab.target == request.target, case .ready = tabUsage(tab) else {
                    throw UserIssue("This tab is no longer available. Check the assignment in Chrome.")
                }
            }
            guard !emergency, previous == cancellationGeneration, revision == policyRevision,
                connection == .online,
                live.appWindow.valid(route, in: self),
                batch?.authorized(self) ?? true,
                local && route == nil || context == CommandScope(self, route: route),
                !preferences.localOnly
                    || (!selected.allowRemote && request.decision?.allowRemote != true)
            else {
                throw CancellationError()
            }
            if let budget { request.ttlSeconds = try budget.remainingSeconds() }
            if excerptOnly { request.readOnly = true }
            // Losing the create reply could strand an unowned child. Once
            // dispatched we cancel using the returned ID instead.
            batch?.preparation = nil
            let id = try await client.create(request)
            if (batch == nil || orderedRun === batch), provisionalTab?.target == request.target {
                provisionalTab = nil
            }
            if previous != cancellationGeneration || revision != policyRevision
                || context.liveID != live.id
                || !live.appWindow.valid(route, in: self)
                || batch?.authorized(self) == false
                || (usesScrollPermission && scrollEpoch != quickScrollEpoch)
                || preferences.localOnly
                    && (selected.allowRemote || request.decision?.allowRemote == true)
            {
                try? await client.control(.cancel, id: id)
                if batch != nil { throw CancellationError() }
                return
            }
            if target.hasPrefix("native:"), let chosen {
                native.install(
                    id, assignment: chosen, request: request, preferences: settings, client: client)
                nativeTitles[id] = chosen.application.deletingPathExtension().lastPathComponent
            }
            if let display {
                native.installDisplay(id, assignment: display, request: request, client: client)
                displayLayouts[id] = display.layout
                displayTitles[id] = display.title
            }
            live.track(id, session: context.liveID)
            live.appWindow.clear(self)
            registerWorkspace(id, scope: scope, request: request)
            if localAppLaunch, batch == nil, !local, let route {
                live.appWindow.remember(route, task: id, in: self)
            }
            if let batch { destinationStarted(id, in: batch) }
            if route != nil && !local && !offlineDemo {
                automaticTasks[id] = ContinuationAuthority(context)
            }
            if localPreview || livePreview {
                open(.privacy)
            } else if demo {
                demoID = id
            } else {
                if draft == context.draft { draft = "" }
                if verifyText == context.check {
                    verifyText = ""
                    showVerification = false
                }
            }
        }
    }

    func registerWorkspace(_ id: String, scope: String, request: Start) {
        let published = snapshot.tasks.first { $0.id == id }
        if published == nil { awaitingSnapshot.insert(id) }
        if (request.directScroll == .immediate || request.plannerScroll) && published == nil {
            unpublishedScrolls.insert(id)
        }
        if taskTabs[id] == nil { taskTabs[id] = assignedTab(request.target) }
        selected = id
        activeCommand = id
        activeScopes[id] = scope
        if request.allowWwwRedirect {
            pendingLandings[id] = request.policy.allowedOrigins
            if let published { pinLanding(published) }
        }
        recipients[id] = [request.provider, request.decision].compactMap { config in
            guard let config else { return nil }
            if config.kind == .mock || config.kind == .apple { return config.kind.title }
            let destination = config.endpoint ?? Profile().destination(config.kind)
            return "\(config.model ?? config.kind.title) · \(destination)"
        }
        guard published?.state.isTerminal != true else { return }
        runProviders[id] = Set([request.provider.kind, request.decision?.kind].compactMap { $0 })
        var roles = Set<LocalInput.Role>()
        if request.provider.kind == .apple { roles.insert(.planner) }
        if request.decision?.kind == .apple { roles.insert(.decision) }
        localRoles[id] = roles.isEmpty ? nil : roles
        remoteEndpoints[id] = [request.provider, request.decision].compactMap { config in
            guard let config, config.allowRemote else { return nil }
            return config.endpoint ?? Profile().destination(config.kind)
        }
        runPolicy[id] = request.policy
    }

    // Preserve an open draft if a grant ends. It must never silently become a new task.
    var followupUnavailable: Bool {
        guard let followup else { return false }
        return !canContinueTask(followup)
    }

    func canContinueTask(_ id: String) -> Bool {
        (!live.active || live.owns(id))
            && snapshot.tasks.first(where: { $0.id == id })?.canFollowUp == true
    }

    func beginFollowup(_ task: Agent) {
        guard !live.active || live.owns(task.id) else {
            notify("End Live before continuing an agent from another session.")
            return
        }
        guard orderedRun == nil else {
            notify("Finish or stop this command before giving a follow-up.")
            return
        }
        guard snapshot.tasks.first(where: { $0.id == task.id })?.canFollowUp == true else { return }
        followup = task.id
        activeCommand = task.id
        draft = ""
        present(.command)
    }
}
