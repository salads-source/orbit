import AppKit
import OrbitAccessibility
import OrbitCapture
import OrbitCore
import OrbitIPC

/// A spoken "this window" must refer to the same document at dispatch.
/// Only a timestamp is passed to the browser worker. An AX handle never
/// crosses an IPC boundary or becomes visible to a model.
struct SpokenFocus {
    let startedMs: Int64
    let window: WindowChoice?

    @MainActor static func begin(_ studio: Studio) -> Self? {
        guard studio.live.active, studio.target == "automatic", studio.followup == nil else {
            return nil
        }
        return Self(
            startedMs: Int64(Date().timeIntervalSince1970 * 1000),
            window: studio.live.observation.speechWindow)
    }

    static let changed = UserIssue(
        "I couldn’t confirm the same window throughout that request. Check the target and press Return to use the current view."
    )
}

/// Private, short-lived result of one user command. It travels with the
/// destination review instead of overwriting the user's chosen input mode.
struct ResolvedCommand: Equatable, Sendable {
    private let id = UUID()
    let target: String
    let title: String
    let mode: Mode
    let goal: String
    var url: String?
    var wwwAlias: String?
    var openInChrome = false
    var binding: TabBinding?
    var selectionID: String?
    var continuation: String?
    var readyAt: Double?
    var readyOrigin: String?
    var native: NativeTarget?
    var launchReference: UUID?
    var openOnly = false
    var followCues = false
    var launchIfNeeded = false
    var alreadyRunning: CommandApp?
    var openApp: RunningAppChoice?
    var inferredAppBoundary = false
    var remainingBudget: SequenceBudget?

    /// Only a Live instruction in a single, text-only background window can
    /// retain that grant. A launch by itself does not authorise reading it.
    func canHoldWindow(_ request: Start, liveID: UUID?) -> Bool {
        guard let native, liveID != nil, target == request.target,
            target == "native:" + native.bundle, mode == .background, request.mode == mode,
            goal != "Open application", request.goal == goal,
            !request.policy.shareImage, request.policy.allowedTargets == [target],
            request.policy.allowedOrigins.isEmpty, !request.policy.excludedTargets.contains(target),
            !request.livePreview, !request.openOnly, !request.followCues,
            request.directScroll == nil, !request.plannerScroll, !request.allowVisualInput,
            request.verifyText == nil, binding == nil, continuation == nil,
            remainingBudget == nil
        else { return false }
        return true
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

extension Studio {
    /// The visible Ready card is the only implicit conversation target.
    /// The caller must still check the original mode and permission snapshot.
    var pinnedAutomaticWorkspace: Agent? {
        canDispatch ? readyAutomaticWorkspace : nil
    }

    var pinnedAutomaticWebsite: Agent? {
        guard let task = pinnedAutomaticWorkspace,
            task.target == "web" || task.target.hasPrefix("chrome:")
        else { return nil }
        return task
    }

    /// Dispatch itself sets launching, so the final recheck must also work
    /// while the engine request is in flight.
    private var readyAutomaticWorkspace: Agent? {
        guard target == "automatic", connection == .online,
            !emergency, !damagedPreferences, !snapshot.stopped,
            let task = commandAgent, task.id == readyWorkspace, automaticTasks[task.id] != nil,
            task.state == .waitingForUser, task.awaitingInstruction == true,
            task.canFollowUp, task.confirmation == nil
        else { return nil }
        if task.target.hasPrefix("native:") {
            let bundle = String(task.target.dropFirst("native:".count))
            guard live.active, live.owns(task.id), followup == nil || followup == task.id,
                mode == .background, task.mode == mode, verifyText.isEmpty,
                activeScopes[task.id] == task.target,
                !preferences.shareImage, !preferences.excludedApps.contains(bundle),
                bundle != Brand.bundleIdentifier,
                let grant = runPolicy[task.id], !grant.shareImage,
                grant.allowedTargets == [task.target], grant.allowedOrigins.isEmpty,
                grant == policy(target: task.target, scope: task.target),
                native.ownsWindow(task.id, target: task.target)
            else { return nil }
            return task
        }
        guard followup == nil, task.target == "web" || task.target.hasPrefix("chrome:")
        else { return nil }
        // An initial www redirect must have settled before a follow-up.
        guard let origin = maskScope(for: task), task.preview?["origin"]?.string == origin,
            preferences.sites.isEmpty || preferences.sites.contains(origin)
        else { return nil }
        if task.target != "web" {
            guard !preferences.excludesChrome, currentTab(for: task)?.origin == origin else {
                return nil
            }
        }
        return task
    }

    func readyTurnStillCurrent(_ route: ResolvedCommand?) -> Bool {
        guard live.appWindow.valid(route, in: self) else { return false }
        guard let route, let expected = route.readyAt else { return true }
        guard let task = readyAutomaticWorkspace, task.id == route.continuation,
            task.target == route.target, task.updatedAt == expected,
            activeScopes[task.id] == route.readyOrigin, currentTab(for: task) == route.binding,
            automaticTasks[task.id] == ContinuationAuthority(CommandScope(self))
        else { return false }
        return true
    }

    /// For the original, single-destination request only. Resolve all literal
    /// candidates before touching a window. A failed or ambiguous boundary
    /// never becomes a foreground command, website lookup or inferred launch.
    func prepareNamedGoal(
        _ parts: [CommandIntent.AppGoal.Part],
        send: @escaping @MainActor (ResolvedCommand?) -> Void
    ) {
        guard target == "automatic", mode == .background, orderedRun == nil, followup == nil,
            canDispatch, !emergency
        else { return }
        let original = CommandScope(self)
        launching = true
        run { [self] in
            var result: ResolvedCommand?
            defer {
                launching = false
                if let result, original == CommandScope(self), canDispatch { send(result) }
            }
            do {
                var match: (CommandApp, String, RunningAppChoice?)?
                let unclear = UserIssue(
                    "Use “In App Name, …” with the full name and a comma to identify one app.")
                for part in parts {
                    try Task.checkCancellation()
                    guard original == CommandScope(self), !emergency else { return }
                    let app: CommandApp
                    var choice: RunningAppChoice?
                    do {
                        app = try await environment.named(part.name)
                        // A local alias is not evidence of a literal boundary.
                        guard app.name.caseInsensitiveCompare(part.name) == .orderedSame else {
                            continue
                        }
                    } catch is CommandEnvironment.MissingApplication {
                        guard !CommandIntent.isMailAlias(part.name),
                            let running = try environment.runningMatch(part.name)
                        else { continue }
                        app = running
                        choice = RunningAppChoice(requested: part.name, app: app)
                    }
                    guard match == nil, CommandIntent.AppGoal.usable(part.goal) else { throw unclear }
                    match = (app, part.goal, choice)
                }
                guard let (app, goal, choice) = match else { throw unclear }
                try Task.checkCancellation()
                guard original == CommandScope(self), !emergency else { return }
                guard
                    var route = try await applicationRoute(
                        app, named: true, goal: goal, mode: .background, preview: false)
                else { throw unclear }
                route.inferredAppBoundary = true
                route.openApp = choice
                try validateOpenApp(route)
                _ = try scope(route.target, route: route)
                result = route
            } catch {
                guard original == CommandScope(self), !emergency else { return }
                throw error
            }
        }
    }

    /// Delay only the selection work. The normal submit path still owns
    /// credentials, permissions, starting the engine task and revalidation.
    func prepareAutomatic(
        goal: String, localPreview: Bool, livePreview: Bool,
        spokenFocus: SpokenFocus? = nil,
        send: @escaping @MainActor (ResolvedCommand?) -> Void
    ) {
        let original = CommandScope(self)
        let preview = localPreview || livePreview
        var intent: CommandIntent
        do {
            intent =
                preview && draft.isEmpty ? .current : try CommandIntent.parse(preview ? draft : goal)
        } catch { report(error); return }
        let chosenMode: Mode = localPreview ? .dryRun : livePreview ? .guide : mode
        let question: String?
        switch intent {
        case .current: question = preview ? draft : goal
        case .followup(let next): question = next
        case .website, .application, .demo: question = nil
        }
        if let question, live.appWindow.engaged, !LiveRequest.explicitScreen(question) {
            guard !preview else {
                problem = "Release the opened window before starting a separate preview."
                return
            }
            do {
                send(try live.appWindow.route(CommandIntent.followupBody(question), in: self))
            } catch { report(error) }
            return
        }
        var ready: Agent?
        if let question, !(live.active && LiveRequest.explicitScreen(question)),
            readyWorkspace != nil || CommandIntent.needsPriorWorkspace(question)
        {
            // Preserve the Ready fence even after idle expiry. A dependent
            // question cannot fall through to foreground or reopen a tab.
            guard !preview, let pinned = pinnedAutomaticWorkspace else {
                if preview {
                    problem =
                        "Choose “What Orbit sees” for an existing task or select a specific target to preview."
                } else if commandAgent?.confirmation != nil {
                    problem = "Review the pending action before asking a follow-up."
                } else if let task = commandAgent, task.active, task.state != .waitingForUser {
                    problem = "Wait for the workspace to be Ready or name a destination."
                } else {
                    problem =
                        "That workspace is no longer ready. Select a target or name the destination."
                }
                return
            }
            ready = pinned
            intent = .followup(question)
        }
        if case .followup(let instruction) = intent, !preview,
            let last = commandAgent, let authority = automaticTasks[last.id],
            last.canFollowUp, last.confirmation == nil
        {
            guard authority == ContinuationAuthority(original), verifyText.isEmpty,
                last.requiresRestart != true, last.livePreview != true
            else {
                problem =
                    "The mode or permissions changed. Start a new task or use the original settings to continue."
                return
            }
            send(
                ResolvedCommand(
                    target: last.target, title: targetName(last.target, task: last),
                    mode: last.mode, goal: CommandIntent.followupBody(instruction),
                    binding: ready.flatMap { currentTab(for: $0) },
                    continuation: last.id, readyAt: ready?.updatedAt,
                    readyOrigin: ready.flatMap { activeScopes[$0.id] }))
            return
        }
        // A draft can predate the foreground revision captured by CommandScope.
        // Existing bindings and named destinations never depend on this hint.
        if case .current = intent, let draftForeground, draftForeground != foregroundRevision {
            self.draftForeground = foregroundRevision
            problem =
                "The front app changed while you were composing. Check the target and press Return again, or name the intended app."
            return
        }
        // A fresh site is a network operation even in an empty browser.
        // Preview the proposed launch locally without sending any traffic.
        if case .website(let url, _) = intent, chosenMode == .dryRun {
            do {
                let site = try permittedSite(url)
                let destination = permittedAlias(url).map { "\(site) or \($0)" } ?? site
                let signedIn = preferences.openSitesInChrome && !preferences.readOnly
                if signedIn && preferences.excludesChrome {
                    throw UserIssue("Chrome is excluded in Privacy.")
                }
                let profile =
                    signedIn
                    ? "an inactive tab using your Chrome sign-ins"
                    : "a fresh browser without your sign-ins"
                previewingWebsite = true
                routePreview =
                    "Open \(destination) in \(profile). Orbit will contact the website only when you start."
            } catch { report(error) }
            return
        }
        launching = true
        run { [self] in
            defer {
                if !launching && pendingRemote == nil { cancelTabSelection() }
            }
            let route: ResolvedCommand?
            do {
                route = try await resolve(
                    intent, goal: goal, mode: chosenMode, preview: preview,
                    spokenFocus: spokenFocus)
            } catch {
                launching = false
                guard original == CommandScope(self), !emergency else { return }
                if !preview, !Task.isCancelled, error is CommandEnvironment.MissingApplication,
                    live.offerMissingApp(intent, goal: goal, scope: original, in: self)
                {
                    return
                }
                throw error
            }
            launching = false
            guard let route, canDispatch,
                original.matchesAfterLookup(CommandScope(self), intent: intent, route: route)
            else { return }
            _ = try scope(route.target, route: route)
            if route.alreadyRunning != nil, live.active, orderedRun == nil {
                // No new task, model request or application activation.
                activeCommand = nil
                readyWorkspace = nil
                live.appWindow.remember(route, task: nil, in: self)
                if draft == original.draft { draft = "" }
                return
            }
            send(route)
        }
    }

    func permittedSite(_ url: String) throws -> String {
        guard let origin = Self.webOrigin(url),
            preferences.sites.isEmpty || preferences.sites.contains(origin)
        else { throw UserIssue("This website is outside your allowlist.") }
        return origin
    }

    /// Spoken bare sites commonly redirect from the root to www. Explicit
    /// URLs, ports, paths, masked sites and later navigations stay exact.
    func permittedAlias(_ url: String) -> String? {
        guard preferences.allowWwwRedirect, !(orderedRun?.current?.explicitURL ?? draft.contains(":")),
            let parts = URLComponents(string: url), let host = parts.host,
            !host.hasPrefix("www."), host.split(separator: ".").count == 2,
            url == "https://" + host
        else { return nil }
        let alternate = "https://www." + host
        for site in [url, alternate] {
            if (preferences.masks[site]?.count ?? 0) > 0
                || (!preferences.sites.isEmpty && !preferences.sites.contains(site))
            {
                return nil
            }
        }
        return alternate
    }

    /// A mask must be stored for the actual, sealed origin, even if the
    /// first coalesced snapshot arrived before the start reply.
    func pinLanding(_ task: Agent) {
        guard task.target == "web", let choices = pendingLandings[task.id],
            let landing = task.preview?["origin"]?.string, choices.contains(landing)
        else { return }
        activeScopes[task.id] = landing
        pendingLandings[task.id] = nil
    }

    func maskScope(for task: Agent) -> String? {
        guard pendingLandings[task.id] == nil, let scope = activeScopes[task.id] else { return nil }
        if task.target == "web", task.preview?["origin"]?.string != scope { return nil }
        return scope
    }

    func resolve(
        _ intent: CommandIntent, goal: String, mode: Mode, preview: Bool,
        spokenFocus: SpokenFocus? = nil
    ) async throws
        -> ResolvedCommand?
    {
        switch intent {
        case .demo:
            guard mode == .dryRun || mode == .background || mode == .autonomous else {
                throw UserIssue("Use Background or Dry run for the offline demo.")
            }
            return ResolvedCommand(
                target: "demo", title: "Offline demo", mode: mode == .dryRun ? mode : .autonomous,
                goal: "Search for Orbit")
        case .website(let url, let instruction):
            let origin = try permittedSite(url)
            let configured =
                !live.active && mode == .background && preferences.openSitesInChrome
                && !preferences.readOnly && !preview
            if configured {
                guard !preferences.excludesChrome else {
                    throw UserIssue("Chrome is excluded in Privacy.")
                }
                guard snapshot.browserConnected else {
                    throw UserIssue(
                        "Enable “Open sites in new tabs” in the Orbit extension, or use the isolated browser in Settings."
                    )
                }
            }
            guard mode != .companion else {
                throw UserIssue("Use Background for a website. Companion controls a native window.")
            }
            let actual: Mode = mode == .background && !configured ? .autonomous : mode
            let hold = instruction == nil && (actual == .autonomous || actual == .background)
            let alias = preview ? nil : permittedAlias(url)
            let destination = alias.map { "\(origin) or \($0)" } ?? origin
            let title =
                configured
                ? "a new Chrome tab at \(destination)" : "an isolated browser at \(destination)"
            return ResolvedCommand(
                target: "web", title: title, mode: actual,
                goal: instruction ?? (hold ? "Open website" : "Read this page"),
                url: url, wwwAlias: alias, openInChrome: configured, openOnly: hold)
        case .followup(let next):
            guard let previous = commandAgent, automaticTasks[previous.id] != nil,
                let tab = reusableTab(for: previous), mode != .autonomous, mode != .companion
            else {
                throw UserIssue(
                    "That workspace can’t accept a follow-up. Name a destination for a new task.")
            }
            return ResolvedCommand(
                target: tab.target, title: targetName(tab.target), mode: mode, goal: next, binding: tab)
        case .application(let name, let instruction):
            let app: CommandApp
            var choice: RunningAppChoice?
            do {
                app = try await environment.named(name)
            } catch let missing as CommandEnvironment.MissingApplication {
                // Only a destination explicitly named in the user's original
                // single command can broaden discovery to running processes.
                // Never try this for generated plans, a misspelled URL or a launch.
                let original = live.active ? LiveRequest.normalized(draft) : draft
                guard mode == .background, instruction != nil, !preview,
                    !CommandIntent.isMailAlias(name), orderedRun == nil, followup == nil,
                    target == "automatic", (try? CommandIntent.parse(original)) == intent,
                    let running = try environment.runningMatch(name)
                else { throw missing }
                guard running.pid != nil else { throw RunningAppChoice.changed }
                app = running
                choice = RunningAppChoice(requested: name, app: running)
            }
            try Task.checkCancellation()
            if let batch = orderedRun, !batch.comparisonApps.isEmpty {
                guard batch.comparisonApps[name] == app, app.pid != nil,
                    instruction == "Read the visible text", batch.authorized(self)
                else {
                    throw UserIssue("The reviewed app changed. Check its window and start again.")
                }
            }
            var route = try await applicationRoute(
                app, named: true, goal: instruction, mode: mode, preview: preview)
            if let choice {
                guard route != nil else { throw RunningAppChoice.changed }
                route?.openApp = choice
                try validateOpenApp(route)
            }
            return route
        case .current:
            guard mode != .autonomous else {
                throw UserIssue("Name a website to use an isolated browser.")
            }
            let app = try environment.foreground()
            if let spokenFocus, app.bundle != "com.google.Chrome", spokenFocus.window == nil {
                throw SpokenFocus.changed
            }
            let result = try await applicationRoute(
                app, named: false, goal: goal, mode: mode, preview: preview, spokenFocus: spokenFocus)
            guard try environment.foreground() == app else {
                throw UserIssue(
                    "The front app changed before Orbit could pin it. Send the command again.")
            }
            return result
        }
    }

    func checkAutomaticAccess(to app: CommandApp) throws {
        guard
            !preferences.excludedApps.contains(where: {
                $0.caseInsensitiveCompare(app.bundle) == .orderedSame
            }), app.bundle.caseInsensitiveCompare(Brand.bundleIdentifier) != .orderedSame,
            !["com.apple.keychainaccess", "com.apple.passwords", "com.apple.securityagent"].contains(
                app.bundle.lowercased())
        else { throw UserIssue("This app is excluded from automatic commands.") }
        guard !CommandApp.requiresExplicitSelection(app.bundle) else {
            throw UserIssue(
                "Automatic won’t read a terminal. Start with “In [app name], …” or use “Choose application…”."
            )
        }
    }

    private func applicationRoute(
        _ app: CommandApp, named: Bool, goal: String?, mode: Mode, preview: Bool,
        spokenFocus: SpokenFocus? = nil
    ) async throws -> ResolvedCommand? {
        try checkAutomaticAccess(to: app)
        guard mode != .autonomous else {
            throw UserIssue("Use Background or Companion for an application.")
        }
        if !named && app.bundle == "com.google.Chrome" {
            guard mode != .companion, !preferences.excludesChrome else {
                throw UserIssue("Check Chrome access in Privacy and use Background, Guide or Dry run.")
            }
            guard snapshot.browserConnected else {
                throw UserIssue("Connect the Orbit extension and enable “Use current tab” in Chrome.")
            }
            let (tab, pin) = try await bindChrome(
                allowed: preferences.sites.sorted(),
                unchangedSinceMs: spokenFocus?.startedMs)
            if case .occupied(let owner) = tabUsage(tab) {
                selected = owner.id
                throw UserIssue("This tab is in use. Inspect its agent to follow up or stop it.")
            }
            if let issue = tabUsage(tab).issue { throw UserIssue(issue) }
            return ResolvedCommand(
                target: tab.target, title: targetName(tab.target), mode: mode, goal: goal ?? "Read",
                binding: tab, selectionID: pin)
        }
        guard
            mode == .companion && named
                || !DisplaySafety.isBrowser(
                    app.bundle, registered: isTesting ? [] : DisplaySafety.webHandlers)
        else {
            throw UserIssue(
                "Name the website, or use the command shortcut directly over its Chrome tab.")
        }
        let target = "native:" + app.bundle
        let initial = NativeTarget(
            bundle: app.bundle, application: app.url, requireStopped: app.pid == nil)
        var route = ResolvedCommand(
            target: target, title: app.name, mode: mode, goal: goal ?? "Open application",
            native: initial)
        // Enforce the application and projection rules before any AX lookup.
        _ = try scope(target, route: route)
        if let pid = app.pid {
            let selectWindow =
                named && mode == .background
                ? environment.backgroundWindow ?? environment.focusedWindow : environment.focusedWindow
            if named && goal == nil && !preview {
                if orderedRun != nil {
                    // The exact installed application is already running.
                    // No launch, AX access or model call is needed.
                    route.alreadyRunning = app
                    return route
                }
                if live.active && mode == .background && verifyText.isEmpty {
                    route.alreadyRunning = app
                    if !preferences.shareImage {
                        // Capture only the identity of this exact process and
                        // window. Missing identity leaves a visible routing fence.
                        if let window = try? await selectWindow(initial, pid) {
                            route.native?.window = try? await environment.bindDocument(window)
                        }
                    }
                    return route
                }
                previewingWebsite = false
                let message = "\(app.name) is already running. You can give it an instruction by name."
                environment.runningPreview = (app, message)
                routePreview = message
                return nil
            }
            let window = try await selectWindow(initial, pid)
            guard window.belongs(to: pid) else { throw RunningAppChoice.changed }
            // Reject a replacement before asking for even its document metadata.
            if let spokenFocus, spokenFocus.window?.matches(window) != true {
                throw SpokenFocus.changed
            }
            // The document can change while waiting for review, even in an
            // installed app. NativeSession checks this again on its first read.
            let bound = try await environment.bindDocument(window)
            try Task.checkCancellation()
            guard window.matches(bound), bound.boundToDocument,
                !window.boundToDocument || window.matchesDocument(bound)
            else { throw RunningAppChoice.changed }
            if let spokenFocus, spokenFocus.window?.matchesDocument(bound) != true {
                throw SpokenFocus.changed
            }
            route.native?.window = bound
        } else {
            guard named, mode != .guide, !preferences.readOnly, !preview else {
                throw UserIssue("The requested app isn’t running. Use Background to request a launch.")
            }
            route.launchIfNeeded = true
        }
        return route
    }

    func bindChrome(allowed: [String], opening url: String? = nil, unchangedSinceMs: Int64? = nil)
        async throws -> (TabBinding, String)
    {
        let generation = cancellationGeneration
        let session = commandSession
        let token = UUID().uuidString.lowercased()
        selectingTab = token
        defer { if selectingTab == token { selectingTab = nil } }
        let (tab, created) = try await client.currentTab(
            allowedOrigins: allowed, openURL: url,
            selectionID: token, unchangedSinceMs: unchangedSinceMs)
        guard selectingTab == token, generation == cancellationGeneration, session == commandSession,
            !emergency,
            !preferences.excludesChrome, allowed.isEmpty || allowed.contains(tab.origin)
        else {
            if created { releaseProvisional(tab) }
            throw CancellationError()
        }
        if created { provisionalTab = tab }
        // The RPC reply and the coalesced state event can arrive in either order.
        if assignedTab(tab.target) != tab {
            let fresh = try await client.snapshot()
            guard selectingTab == token, generation == cancellationGeneration, session == commandSession,
                !emergency
            else { throw CancellationError() }
            apply(fresh)
        }
        guard assignedTab(tab.target) == tab else {
            throw UserIssue("The Chrome tab changed before the task could start.")
        }
        return (tab, token)
    }

    func cancelTabSelection() {
        if let token = selectingTab {
            selectingTab = nil
            Task(priority: .high) { [client] in try? await client.cancelTabSelection(token) }
        }
        guard let tab = provisionalTab else { return }
        provisionalTab = nil
        releaseProvisional(tab)
    }

    private func releaseProvisional(_ tab: TabBinding) {
        // An automatic invocation may have reused a manually assigned tab.
        // Only an attachment created by this invocation is provisional.
        if snapshot.tasks.contains(where: { $0.target == tab.target && !$0.state.isTerminal }) { return }
        struct Release: Encodable, Sendable { let bindingId: String }
        Task { [client] in
            _ = try? await client.call("unassign", Release(bindingId: tab.id), as: Empty.self)
        }
    }

    func declineRemote() {
        if orderedRun?.phase == .consent {
            endDestinations("Destination review cancelled. Later steps will not run.")
        }
        pendingRemote = nil
        confirmRemote = false
        cancelTabSelection()
    }
}
