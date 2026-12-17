import Foundation
import Observation
import OrbitAudio
import OrbitCore
import OrbitIPC

/// A foreground, revocable session. No permission here survives Stop, a
/// changed privacy setting, command bar dismissal, disconnection or Mac lock.
@MainActor @Observable final class LiveSession {
    private(set) var id: UUID?
    var active: Bool { id != nil }
    private(set) var activity = [LiveActivity]()
    static let activityLimit = 20

    /// Call at the tool's outcome boundary, after its own turn and scope checks.
    /// An old completion must never populate a newly started session.
    func record(_ outcome: LiveActivity.Outcome, session: UUID?, receipt: UUID = UUID()) {
        guard let session, session == id, !Task.isCancelled,
            !activity.contains(where: { $0.id == receipt })
        else { return }
        if activity.count == Self.activityLimit { activity.removeLast() }
        activity.insert(LiveActivity(id: receipt, outcome: outcome), at: 0)
    }

    var reviewing = false
    let appWindow = LiveAppWindow()
    let observation = LiveObservation()
    private(set) var lookupAllowed = false
    private(set) var sharing: [String] = []
    private(set) var windowEnabled = false
    private(set) var search: String?
    struct Choice: Identifiable, Equatable {
        enum Action: Equatable {
            case lookUp(String, play: Bool)
            case open(LiveSite)
        }
        let id = UUID()
        let action: Action
    }

    private struct Review {
        let request: LiveRequest
        let scope: CommandScope
        let deadline: ContinuousClock.Instant
        let choices: [Choice]
    }

    private enum Input {
        case command(String, @MainActor () -> Void)
        case approvedName(LiveRequest)
    }

    // Both decisions suspend observation, speech and ordinary submission.
    private var review: Review?
    var choices: [Choice] { review?.choices ?? [] }
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var prior: (String, Mode)?
    @ObservationIgnored private var jobs: Set<String> = []
    @ObservationIgnored private var searchDraft: String?
    @ObservationIgnored private var lookupId: String?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    #if DEBUG
        @ObservationIgnored var testLookup: ((String) async throws -> [LiveSite])?
        @ObservationIgnored var testReviewDuration: Duration?
    #endif

    func offer(_ studio: Studio) {
        guard !active, studio.canDispatch, studio.orderedRun == nil,
            studio.pendingRemote == nil, studio.inquiry == nil,
            !studio.snapshot.stopped, !studio.confirmRemote, !studio.credentials.changing
        else { studio.notify("Finish the current review before starting Live."); return }
        studio.cancelVoice()
        studio.present(.command)
        reviewing = true
    }

    /// The controls are opt-in for this session only. Never substitute a
    /// network recognizer if on-device speech is missing.
    func start(
        _ studio: Studio, listen: Bool, window: Bool, image: Bool = false, lookup: Bool,
        shareText: Bool = false, remember: Bool? = nil, using source: (any SpeechRecognizer)? = nil
    ) {
        guard !active, studio.canDispatch, !studio.snapshot.stopped,
            studio.pendingRemote == nil, !studio.confirmRemote, studio.inquiry == nil,
            studio.orderedRun == nil, studio.fileVoice == nil, !studio.credentials.changing,
            !studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil })
        else { studio.notify("Finish the current review before starting Live."); return }
        studio.cancelVoice()
        studio.cloudVoice.disable()
        studio.appleSpeechNetwork = false
        studio.arrows.stop(studio)
        studio.cancelTabSelection()
        if let remember {
            studio.preferences.liveStartup =
                remember
                ? Preferences.LiveStartup(
                    listen: listen, window: window, image: image,
                    lookup: lookup && canLookUp(studio)) : nil
            guard studio.canDispatch, !studio.emergency else { return }
        }
        studio.commandSession = UUID()
        studio.activeCommand = nil
        studio.readyWorkspace = nil
        studio.followup = nil
        studio.problem = nil
        studio.verifyText = ""
        studio.showVerification = false
        prior = (studio.target, studio.mode)
        studio.target = "automatic"
        studio.mode = .background
        reviewing = false
        id = UUID()
        windowEnabled = window
        lookupAllowed = lookup && canLookUp(studio)
        if shareText, canShare(studio) { sharing = studio.remoteRecipients }
        studio.present(.command)
        if window { observation.start(studio, includeImage: image) }
        if listen { unmute(studio, using: source) }
    }

    func canLookUp(_ studio: Studio) -> Bool {
        !studio.preferences.localOnly && studio.labels == ["PUBLIC"]
            && studio.externalLabels.contains("PUBLIC")
    }

    func canShare(_ studio: Studio) -> Bool {
        canLookUp(studio) && !studio.preferences.shareImage && !studio.remoteRecipients.isEmpty
            && studio.externalLabels == ["PUBLIC"]
    }

    func allows(_ studio: Studio, scope: CommandScope) -> Bool {
        active && canShare(studio) && scope.liveID == id && !sharing.isEmpty
            && sharing == scope.endpoints && sharing == studio.remoteRecipients
            && scope.settings == studio.preferences
    }

    func unmute(_ studio: Studio, using source: (any SpeechRecognizer)? = nil) {
        guard active, !studio.appleSpeechNetwork, !studio.cloudVoice.enabled,
            !studio.isTesting || source != nil
        else { return }
        studio.problem = nil
        studio.listening.start(studio, using: source ?? studio.voice) { [weak studio] in
            studio?.speaker.active == true
        }
    }

    func track(_ task: String, session: UUID?) {
        guard active, session == id else { return }
        jobs.insert(task)
    }

    func owns(_ task: String) -> Bool { active && jobs.contains(task) }

    /// An explicitly named document becomes the new recipient. An idle
    /// agent remains inspectable in Agents until its own grant ends. Leave
    /// unfinished work and pending approvals under their existing controls.
    func selectDocument(in studio: Studio) throws {
        guard active, appWindow.opening == nil, studio.followup == nil,
            studio.arrows.turn == nil, studio.pendingRemote == nil,
            !studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil })
        else { throw UserIssue("Finish the current review before opening a document.") }
        if let key = studio.readyWorkspace {
            guard studio.activeCommand == key, owns(key), let task = studio.commandAgent,
                task.state.isTerminal || task.awaitingInstruction == true
            else { throw UserIssue("Wait for the current step or pause it before switching.") }
            studio.activeCommand = nil
        }
        if appWindow.engaged {
            appWindow.clear(studio)
            studio.activeCommand = nil
        }
    }

    func send(_ direction: DirectArrow, in studio: Studio) {
        guard let session = id, owns(direction.id), studio.arrows.canRequest(studio) else { return }
        let original = CommandScope(studio)
        studio.launching = true
        studio.run { [self] in
            defer { studio.launching = false }
            guard self.id == session, original == CommandScope(studio),
                studio.commandAgent?.id == direction.id,
                studio.commandAgent?.updatedAt == direction.readyAt,
                !studio.emergency
            else { return }
            try await studio.client.followup(direction)
            if self.id != session { try? await studio.client.control(.cancel, id: direction.id) }
        }
    }

    func stop(_ studio: Studio, restore: Bool = true, cancelWork: Bool = true) {
        reviewing = false
        appWindow.clear(studio)
        guard active else { return }
        id = nil
        activity.removeAll()
        studio.commandSession = UUID()
        studio.cancelVoice()
        observation.stop()
        studio.documents.cancel(clearingDraftIn: studio)
        studio.reader.close(studio)
        studio.liveFiles.cancel(clearingDraftIn: studio)
        studio.music.cancel()
        studio.localAudio.cancel()
        studio.arrows.stop(studio)
        studio.closeInquiry()
        if studio.orderedRun != nil {
            studio.endDestinations("Live ended.", cancelChild: cancelWork)
        }
        cancelLookup(studio)
        lookupAllowed = false
        windowEnabled = false
        sharing = []
        studio.pendingRemote = nil
        studio.confirmRemote = false
        if cancelWork && !studio.emergency && studio.connection == .online {
            for job in jobs
            where studio.snapshot.tasks.first(where: { $0.id == job })?.state.isTerminal != true {
                studio.control(.cancel, job)
            }
        }
        if let current = studio.activeCommand, jobs.contains(current) {
            studio.activeCommand = nil
            studio.readyWorkspace = nil
        }
        jobs.removeAll()
        if restore, let prior {
            studio.target = prior.0
            studio.mode = prior.1
        }
        prior = nil
    }

    private struct Find: Encodable, Sendable {
        let requestId: String
        let name: String
        let patterns: [String]
        let consent = "bing_github"
    }
    private struct Cancel: Encodable, Sendable { let requestId: String }
    private struct Ended: Decodable, Sendable {}
    private struct ResultSet: Decodable, Sendable { let candidates: [LiveSite] }

    func cancelLookup(_ studio: Studio, clearDraft: Bool = true) {
        expiry?.cancel()
        expiry = nil
        if clearDraft, (review?.scope.draft ?? searchDraft) == studio.draft { studio.draft = "" }
        if let request = lookupId {
            Task {
                _ = try? await studio.client.call(
                    "cancel_site", Cancel(requestId: request), as: Ended.self)
            }
        }
        if let preparing {
            preparing.cancel()
            studio.launching = false
        }
        preparing = nil
        lookupId = nil
        review = nil
        searchDraft = nil
        search = nil
    }

    private func offer(
        _ actions: [Choice.Action], for request: LiveRequest, scope: CommandScope, in studio: Studio
    ) {
        var lifetime: Duration = .seconds(90)
        #if DEBUG
            if studio.isTesting, let testReviewDuration { lifetime = testReviewDuration }
        #endif
        let deadline = min(SequenceBudget(studio.preferences).deadline, .now.advanced(by: lifetime))
        let options = actions.map { Choice(action: $0) }
        guard let firstID = options.first?.id else { return }
        review = Review(request: request, scope: scope, deadline: deadline, choices: options)
        expiry?.cancel()
        expiry = Task { [weak self, weak studio] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let studio, self.choices.first?.id == firstID else { return }
            self.cancelLookup(studio)
            studio.notify("The site request expired. Ask again when ready.")
        }
    }

    func offerMissingApp(
        _ intent: CommandIntent, goal: String, scope: CommandScope, in studio: Studio
    ) -> Bool {
        guard active, lookupAllowed, canLookUp(studio), scope == CommandScope(studio),
            studio.canDispatch, studio.target == "automatic", studio.mode == .background,
            !studio.snapshot.stopped, !studio.liveToolReview, studio.pendingRemote == nil,
            studio.inquiry == nil, studio.followup == nil, studio.orderedRun == nil,
            preparing == nil, choices.isEmpty, !studio.credentials.changing,
            !studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil }),
            let request = LiveRequest.alternative(goal, for: intent)
        else { return false }
        offer([.lookUp(request.name, play: false)], for: request, scope: scope, in: studio)
        return true
    }

    var offeringWebsiteInstead: Bool { review?.request.missingApp == true }

    private func find(_ name: String, in studio: Studio) async throws -> [LiveSite] {
        #if DEBUG
            if studio.isTesting, let testLookup { return try await testLookup(name) }
        #endif
        let key = UUID().uuidString.lowercased()
        lookupId = key
        let result = try await studio.client.call(
            "find_site",
            Find(
                requestId: key, name: name,
                patterns: studio.customPatterns.split(separator: "\n").map(String.init)),
            as: ResultSet.self, timeout: .seconds(15))
        guard lookupId == key else { throw CancellationError() }
        return result.candidates
    }

    /// One shared entry point for final speech and text. Continue to the
    /// ordinary tool planner for every request not resolved by a local tool.
    func route(_ text: String, in studio: Studio, fallback: @escaping @MainActor () -> Void) {
        route(.command(text, fallback), in: studio)
    }

    private func route(_ input: Input, in studio: Studio) {
        guard let session = id, preparing == nil, studio.canDispatch, choices.isEmpty,
            !studio.liveToolReview
        else { return }
        let original = CommandScope(studio)
        studio.launching = true
        preparing = Task { [weak self, weak studio] in
            guard let self, let studio, !Task.isCancelled, self.id == session else { return }
            var ordinary = false
            var resolved: ResolvedCommand?
            defer {
                if self.id == session && !Task.isCancelled {
                    self.preparing = nil
                    self.search = nil
                    self.searchDraft = nil
                    self.lookupId = nil
                    studio.launching = false
                    if original == CommandScope(studio) && studio.canDispatch {
                        if ordinary, case .command(_, let fallback) = input {
                            fallback()
                        } else if let resolved {
                            self.submit(resolved, in: studio)
                        }
                    }
                }
            }
            do {
                guard original == CommandScope(studio) else { return }
                let request: LiveRequest
                switch input {
                case .command(let text, _):
                    if try await studio.reader.handle(text, studio: studio) { return }
                    guard !Task.isCancelled, original == CommandScope(studio) else { return }
                    if try await studio.documents.handle(text, studio: studio) { return }
                    guard !Task.isCancelled, original == CommandScope(studio) else { return }
                    if try await studio.liveFiles.handle(text, studio: studio) { return }
                    guard !Task.isCancelled, original == CommandScope(studio) else { return }
                    if try await studio.localAudio.handle(text, studio: studio) { return }
                    guard !Task.isCancelled, original == CommandScope(studio) else { return }
                    if try await studio.music.handle(text, studio: studio) { return }
                    guard !Task.isCancelled, original == CommandScope(studio) else { return }
                    guard let parsed = try LiveRequest.site(text) else { ordinary = true; return }
                    request = parsed
                case .approvedName(let approved):
                    request = approved
                }
                guard !request.directions || !studio.preferences.readOnly else {
                    throw UserIssue("Playing needs permission to use arrow keys. Read-only is on.")
                }
                if let exact = request.address {
                    resolved = try self.resolve(request, url: exact, in: studio)
                    return
                }
                guard self.lookupAllowed, self.canLookUp(studio) else {
                    throw UserIssue(
                        "Public name lookup is off. Give the exact HTTPS address or start Live with lookup enabled."
                    )
                }
                if case .command = input, request.needsLookupReview {
                    self.offer(
                        [.lookUp(request.name, play: request.directions)], for: request,
                        scope: original, in: studio)
                    return
                }
                self.searchDraft = original.draft
                self.search = request.name
                let result = try await self.find(request.name, in: studio)
                guard original == CommandScope(studio), !Task.isCancelled else { return }
                // The resolver may also return an empty set for a locally
                // blocked name. Only returned candidates evidence a search.
                if !result.isEmpty { self.record(.lookup, session: session) }
                let candidates = result.filter { (try? studio.permittedSite($0.url)) != nil }
                guard !candidates.isEmpty else {
                    throw UserIssue("No exact public site in the allowed scope. Give the HTTPS address.")
                }
                if !request.missingApp, candidates.count == 1, let site = candidates.first,
                    site.matches(request.name)
                {
                    resolved = try self.resolve(request, url: site.url, in: studio)
                } else {
                    self.offer(
                        candidates.map(Choice.Action.open), for: request, scope: original, in: studio)
                }
            } catch {
                if !Task.isCancelled, session == self.id { studio.report(error) }
            }
        }
    }

    func choose(_ choice: Choice, in studio: Studio) {
        guard let review, review.choices.contains(choice) else { return }
        guard active, lookupAllowed, canLookUp(studio), .now < review.deadline,
            review.scope == CommandScope(studio), studio.canDispatch, !studio.snapshot.stopped,
            !studio.confirmRemote, studio.pendingRemote == nil, studio.inquiry == nil,
            !studio.credentials.changing, studio.orderedRun == nil, studio.followup == nil,
            !studio.liveToolReview,
            !studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil })
        else {
            cancelLookup(studio)
            studio.notify("The request changed. Ask again for current matches.")
            return
        }
        cancelLookup(studio, clearDraft: false)
        switch choice.action {
        case .lookUp:
            route(.approvedName(review.request), in: studio)
        case .open(let site):
            do { submit(try resolve(review.request, url: site.url, in: studio), in: studio) } catch {
                studio.report(error)
            }
        }
    }

    private func resolve(_ request: LiveRequest, url: String, in studio: Studio) throws
        -> ResolvedCommand
    {
        let origin = try studio.permittedSite(url)
        guard active, url.hasPrefix("https://"),
            !request.directions
                || (studio.preferences.masks[origin]?.count ?? 0 == 0 && !studio.preferences.readOnly)
        else { throw UserIssue("Arrow assistance needs a fresh, writable, unmasked website.") }
        let goal =
            request.directions && studio.preferences.provider != .mock
            ? "Play " + request.name
            : request.instruction ?? "Open website"
        return ResolvedCommand(
            target: "web", title: "an isolated browser at \(origin)", mode: .autonomous,
            goal: goal, url: url,
            openOnly: request.instruction == nil, followCues: request.directions)
    }

    private func submit(_ route: ResolvedCommand, in studio: Studio) {
        guard active, studio.canDispatch else { return }
        studio.submitPrepared(
            route: route, goal: route.goal, allowRemote: false, demo: false,
            executeDemo: false, localPreview: false, livePreview: false)
    }
}

extension Studio {
    public var liveActive: Bool { live.active }
    /// Called once at launch, after the command bar and authenticated engine
    /// are both ready. No automatic restart on reconnect, wake or unlock.
    public func resumeLiveOnLaunch(barVisible: Bool) {
        guard let choice = preferences.liveStartup, barVisible, preferences.onboarded,
            !damagedPreferences, !isTesting, canDispatch, !emergency, !live.active, !live.reviewing,
            draft.isEmpty, activeCommand == nil, target == "automatic",
            speechAfterLock == nil, !microphoneActive, !snapshot.stopped
        else { return }
        live.start(
            self, listen: choice.listen, window: choice.window,
            image: choice.image, lookup: choice.lookup)
    }
    public func toggleLive() {
        if live.active { live.stop(self) } else { live.offer(self) }
    }
}
