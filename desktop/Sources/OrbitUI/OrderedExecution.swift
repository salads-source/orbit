import Foundation
import Observation
import OrbitCore
import OrbitIPC

/// One visible command, with a fresh engine workspace and grant per destination.
/// No model output, translated task goal or prior observation can add a step.
@MainActor @Observable final class DestinationRun {
    enum Phase { case resolving, consent, running, paused, closing, completed, stopped }
    /// These are labels only. Dismissing the review forgets any grant and
    /// keeps enough state to avoid implying the full request finished.
    enum ReviewStatus: String {
        case folder = "Folder search pending"
        case draft = "Draft review pending"
        case sources = "Review sources for an answer"
        case answered = "Answer displayed"
        case cleared = "Later review closed"
        case handedOff = "Draft opened in Mail"
    }
    struct Entry {
        let title: String
        var taskID: String?
        var runningApp: CommandApp?
        var verified = false
    }

    var entries: [Entry]
    var index = 0
    var phase = Phase.resolving
    var reason: String?
    var running: Bool { phase != .completed && phase != .stopped }
    var last: Bool { index + 1 == entries.count }
    var child: String? { entries[index].taskID }
    var current: OrderedCommand.Step? { queue.first }
    var finalCheck: String
    var finishEarly: Bool
    var budget: SequenceBudget
    var nextReview: NextReview?
    var comparisonApps: [String: CommandApp] = [:]
    var reviewStatus: ReviewStatus?
    @ObservationIgnored var timer: Task<Void, Never>?
    @ObservationIgnored var preparation: Task<Void, Never>?
    @ObservationIgnored private var queue: [OrderedCommand.Step]
    @ObservationIgnored private var original: CommandScope?

    init(_ command: OrderedCommand, studio: Studio) {
        entries = command.steps.map { Entry(title: $0.title) }
        queue = command.steps
        finalCheck = studio.verifyText.trimmingCharacters(in: .whitespacesAndNewlines)
        finishEarly = studio.finishOnMatch && studio.offersEarlyCompletion
        budget = SequenceBudget(studio.preferences)
        original = CommandScope(studio)
    }

    func authorized(_ studio: Studio) -> Bool {
        guard let original, studio.destinations === self, running,
            studio.connection == .online, !studio.emergency, !studio.damagedPreferences,
            !studio.snapshot.stopped, studio.followup == nil, studio.target == "automatic",
            original.mode == studio.mode, original.settings == studio.preferences,
            original.credentialRevision == studio.credentials.revision,
            original.revision == studio.policyRevision,
            original.generation == studio.cancellationGeneration,
            original.labels == studio.labels, original.externalLabels == studio.externalLabels
        else { return false }
        return ContinuousClock.now < budget.deadline
    }

    func advance() {
        entries[index].verified = true
        queue.removeFirst()
        if last {
            finish()
        } else {
            index += 1
            phase = .resolving
        }
    }

    func finish(_ reason: String? = nil) {
        self.reason = reason
        phase = reason == nil ? .completed : .stopped
        timer?.cancel()
        timer = nil
        preparation?.cancel()
        preparation = nil
        queue.removeAll()
        original = nil
        finalCheck = ""
        nextReview = nil
        comparisonApps.removeAll()
    }
}

extension Studio {
    var orderedRun: DestinationRun? {
        guard let destinations, destinations.running else { return nil }
        return destinations
    }

    var destinationConsent: String {
        guard let batch = orderedRun else { return "" }
        return "Step \(batch.index + 1) of \(batch.entries.count) only. "
    }

    /// A sequence is deliberately confined to explicit Automatic destinations.
    /// Dry run performs no lookups, launch, capture or inference.
    func beginDestinations(_ instruction: String, preview: Bool) -> Bool {
        do {
            guard let command = try OrderedCommand.parse(instruction) else { return false }
            return beginDestinations(command, preview: preview)
        } catch { report(error); return true }
    }

    @discardableResult func beginDestinations(
        _ command: OrderedCommand, preview: Bool, nextReview: NextReview? = nil,
        budget: SequenceBudget? = nil, comparisonApps: [String: CommandApp] = [:]
    ) -> Bool {
        do {
            guard orderedRun == nil, pendingRemote == nil, canDispatch,
                target == "automatic", followup == nil, supportedModes.contains(mode)
            else { throw UserIssue("Use Automatic for a new command and finish any pending review.") }
            for step in command.steps {
                switch step.destination {
                case .website(let url, _):
                    _ = try permittedSite(url)
                    if !preview && mode == .companion {
                        throw UserIssue("Use Background to combine websites and applications.")
                    }
                case .application:
                    if !preview && mode == .autonomous {
                        throw UserIssue("Use Background to combine applications and websites.")
                    }
                default: throw UserIssue("Name the app or website for every step.")
                }
            }
            if preview || mode == .dryRun {
                let order = command.steps.map(\.title).joined(separator: " → ")
                let profile =
                    preferences.openSitesInChrome && !preferences.readOnly
                    ? "New Chrome tabs use your sign-ins." : "Websites use isolated browsers."
                previewingWebsite = true
                routePreview =
                    "\(order)\n\(profile) Each step has its own permissions. No app or website was opened."
                return true
            }
            guard command.steps.count <= (budget?.limits.maxSteps ?? preferences.maxSteps) else {
                throw UserIssue(
                    "The destinations exceed your step limit. Shorten this command or review Agents settings."
                )
            }
            guard verifyText.unicodeScalars.count <= 256 else {
                throw UserIssue("Use up to 256 characters for the final text check.")
            }
            let batch = DestinationRun(command, studio: self)
            batch.comparisonApps = comparisonApps
            if let budget { batch.budget = budget }
            batch.nextReview = nextReview
            switch nextReview?.operation {
            case .chooseFolder: batch.reviewStatus = .folder
            case .compose: batch.reviewStatus = nextReview?.answering == true ? .sources : .draft
            case nil: break
            }
            if case .chooseFolder(let rest) = nextReview?.operation,
                rest.command != nil, !batch.finalCheck.isEmpty
            {
                batch.nextReview?.laterCheck = batch.finalCheck
                batch.nextReview?.laterEarlyFinish = batch.finishEarly
                batch.finalCheck = ""
                batch.finishEarly = false
            }
            destinations = batch
            draft = ""
            verifyText = ""
            showVerification = false
            activeCommand = nil
            commandExpanded = false
            batch.timer = Task { [weak self, weak batch] in
                guard let deadline = batch?.budget.deadline else { return }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, let batch, self.orderedRun === batch else { return }
                self.endDestinations("The command reached its time limit.", cancelChild: true)
            }
            routeNext(batch)
        } catch { report(error) }
        return true
    }

    private func routeNext(_ batch: DestinationRun) {
        guard batch.authorized(self), let step = batch.current else {
            endDestinations("Permissions changed. The next step was not started.")
            return
        }
        launching = true
        batch.preparation = Task { [self] in
            do {
                try Task.checkCancellation()
                _ = try batch.budget.remainingSeconds()
                let resolved = try await resolve(
                    step.destination, goal: step.instruction ?? "",
                    mode: mode, preview: false)
                guard batch.authorized(self), let route = resolved else { throw CancellationError() }
                _ = try scope(route.target, route: route)
                batch.preparation = nil
                launching = false
                if let app = route.alreadyRunning {
                    guard !batch.last || batch.finalCheck.isEmpty else {
                        throw UserIssue("The app is already running. Ask to read it to verify text.")
                    }
                    try batch.budget.consumeLocalStep()
                    batch.entries[batch.index].runningApp = app
                    destinationCompleted(batch)
                    return
                }
                prepareDestination(route, in: batch, consent: false)
            } catch {
                guard orderedRun === batch else { return }
                launching = false
                destinationError(error, in: batch)
            }
        }
    }

    func prepareDestination(_ route: ResolvedCommand, in batch: DestinationRun, consent: Bool) {
        guard batch.authorized(self), batch.child == nil else {
            endDestinations("The command changed. Review the destination again.")
            return
        }
        submitPrepared(
            route: route, goal: route.goal, allowRemote: consent, demo: false,
            executeDemo: false, localPreview: false, livePreview: false, batch: batch)
        if pendingRemote != nil && !consent {
            batch.phase = .consent
        } else if !launching {
            endDestinations(problem ?? "The destination was not authorised.")
        }
    }

    func destinationStarted(_ id: String, in batch: DestinationRun) {
        batch.entries[batch.index].taskID = id
        batch.phase = .running
        // A very short local operation can finish before create() returns.
        Task { [weak self, weak batch] in
            guard let self, self.orderedRun === batch else { return }
            self.checkDestinations()
        }
    }

    func checkDestinations() {
        if let run = destinations, !run.running,
            run.entries.contains(where: { entry in
                guard let id = entry.taskID else { return false }
                return !awaitingSnapshot.contains(id) && !snapshot.tasks.contains(where: { $0.id == id })
            })
        {
            destinations = nil
        }
        guard let batch = orderedRun, let child = batch.child else { return }
        guard batch.authorized(self) else {
            endDestinations("This command’s permission changed.", cancelChild: true)
            return
        }
        guard let task = snapshot.tasks.first(where: { $0.id == child }) else {
            if !awaitingSnapshot.contains(child) { endDestinations("The previous task is unavailable.") }
            return
        }
        if task.requiresRestart == true || task.state == .failed || task.state == .cancelled {
            endDestinations("Check the last step before starting another command.")
        } else if task.state == .paused {
            batch.phase = .paused
        } else if batch.phase == .paused {
            if task.state == .completed {
                endDestinations("This step completed while pausing. Later steps were cleared.")
            }
        } else if task.state == .waitingForUser && task.confirmation == nil {
            if task.awaitingInstruction == true {
                // A bare "open site" parks even an isolated workspace. Close
                // only after the engine has verified it and explicitly handle
                // completion so this page is never used for the next step.
                guard batch.phase != .closing else { return }
                batch.phase = .closing
                runForDestination(batch) { [self] in
                    try await client.control(.finishWorkspace, id: child)
                }
            } else {
                endDestinations("This step needs clarification. No later steps will run.")
            }
        } else if task.state == .completed {
            guard task.preview != nil, let last = task.history.last,
                last.components(separatedBy: " · ").dropFirst().first == "VERIFIED"
            else {
                endDestinations("The last step has no verified result. Later steps were not started.")
                return
            }
            do {
                try batch.budget.consume(task.metrics)
                destinationCompleted(batch)
            } catch { destinationError(error, in: batch) }
        }
    }

    private func destinationCompleted(_ batch: DestinationRun) {
        let next = batch.last ? batch.nextReview : nil
        batch.advance()
        if let next { presentNextReview(next, after: batch) }
        guard batch.running else { return }
        activeCommand = nil
        readyWorkspace = nil
        routeNext(batch)
    }

    func runForDestination(_ batch: DestinationRun?, _ job: @escaping @MainActor () async throws -> Void)
    {
        guard let batch else { run(job); return }
        let index = batch.index
        let child = batch.child
        let work = Task {
            guard !Task.isCancelled, orderedRun === batch, batch.index == index,
                batch.child == child
            else { return }
            guard batch.authorized(self) else {
                endDestinations("Access changed before the step could start.", cancelChild: true)
                return
            }
            do { try await job() } catch { destinationError(error, in: batch) }
        }
        if batch.child == nil { batch.preparation = work }
    }

    private func destinationError(_ error: Error, in batch: DestinationRun) {
        guard orderedRun === batch else { return }
        let message =
            (error as? LocalizedError)?.errorDescription
            ?? "The command changed or access ended. Review this step before trying again."
        endDestinations(message)
        problem = message
    }

    func endDestinations(_ reason: String, cancelChild: Bool = false) {
        guard let batch = orderedRun else { return }
        let child = batch.child
        if child == nil { launching = false }
        if let nonce = snapshot.tasks.first(where: { $0.id == child })?.confirmation?.nonce {
            withdrawnReviews.insert(nonce)
            if reviewId == child { dismissReview() }
        }
        batch.finish(reason)
        pendingRemote = nil
        confirmRemote = false
        cancelTabSelection()
        if cancelChild, let child,
            snapshot.tasks.first(where: { $0.id == child })?.state.isTerminal != true
        {
            control(.cancel, child)
        }
    }
}
