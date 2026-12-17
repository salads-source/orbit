import Foundation
import Observation
import OrbitCore

/// One visible, non-persistent grant. No key queue. A new phrase can only
/// start after the previous turn has a matching verified Ready snapshot.
@MainActor @Observable final class ArrowControls {
    struct Page: Equatable {
        let task: String
        let origin: String
        let generation: Int
        let session: UUID
        let authority: ContinuationAuthority
        let policy: Policy
        let followup: String?
    }

    struct Review: Identifiable {
        let id = UUID()
        let page: Page
        let readyAt: Double
    }

    struct Grant {
        let page: Page
        let expires: ContinuousClock.Instant
        let directionVoice: Bool
        var remaining = 24
        var readyAt: Double
        var turn = UUID()
        var pending: DirectArrow?
        var sent = false
    }

    private(set) var review: Review?
    private(set) var grant: Grant?
    var turn: UUID? { grant?.turn ?? review?.id }
    var busy: Bool { grant?.pending != nil }
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var dispatch: Task<Void, Never>?
    private let deliver: @MainActor (Studio, DirectArrow) async throws -> Void

    init(
        deliver: @escaping @MainActor (Studio, DirectArrow) async throws -> Void = {
            studio, direction in try await studio.client.followup(direction)
        }
    ) {
        self.deliver = deliver
    }

    private func page(_ studio: Studio) -> Page? {
        guard studio.canDispatch, !studio.snapshot.stopped, !studio.preferences.readOnly,
            studio.mode == .autonomous || studio.mode == .background,
            studio.orderedRun == nil, studio.inquiry == nil, studio.pendingRemote == nil,
            !studio.confirmRemote, !studio.pickingDisplays, studio.verifyText.isEmpty,
            !studio.credentials.changing, studio.fileVoice == nil, !studio.cloudVoice.enabled,
            !studio.speechConfiguration.appleNetwork,
            !studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil }),
            let task = studio.commandAgent, task.canFollowUp, task.target == "web",
            task.mode == .autonomous, task.confirmation == nil, !task.id.isEmpty,
            studio.followup == task.id
                || (studio.target == "automatic" && studio.followup == nil
                    && studio.readyWorkspace == task.id),
            let scope = studio.maskScope(for: task), Studio.webOrigin(scope) == scope,
            studio.preferences.sites.isEmpty || studio.preferences.sites.contains(scope),
            let policy = studio.runPolicy[task.id], policy.allowedTargets == ["web"],
            policy.allowedOrigins.contains(scope), policy.masks.isEmpty, policy.hiddenIds.isEmpty,
            studio.preferences.masks[scope]?.count ?? 0 == 0,
            let view = task.preview, view["source"]?.string == "playwright",
            view["masked_regions"] == .array([]),
            let revision = view["generation"]?.double, let generation = Int(exactly: revision),
            generation > 0
        else { return nil }
        return Page(
            task: task.id, origin: scope, generation: generation, session: studio.commandSession,
            authority: ContinuationAuthority(CommandScope(studio)), policy: policy,
            followup: studio.followup)
    }

    private func ready(_ studio: Studio) -> Agent? {
        guard let task = studio.commandAgent, task.state == .waitingForUser,
            task.awaitingInstruction == true, task.arrowEligible == true,
            task.updatedAt.isFinite, task.updatedAt > 0
        else { return nil }
        return task
    }

    func canRequest(_ studio: Studio) -> Bool {
        turn == nil && studio.draft.isEmpty && studio.problem == nil
            && (!studio.microphoneActive || studio.listening.active)
            && ready(studio) != nil && page(studio) != nil
    }

    func request(_ studio: Studio) {
        guard canRequest(studio), let page = page(studio), let task = ready(studio) else { return }
        review = Review(page: page, readyAt: task.updatedAt)
        if studio.listening.active { studio.listening.pause("Review arrow controls") }
        studio.voiceTranscript = ""
    }

    func enable(_ studio: Studio, id: UUID, listen: Bool = false) {
        guard let review, review.id == id else { return }
        guard review.page == page(studio), ready(studio)?.updatedAt == review.readyAt,
            studio.draft.isEmpty, !studio.microphoneActive
        else { stop(studio); return }
        let end = ContinuousClock.now.advanced(by: .seconds(120))
        grant = Grant(
            page: review.page, expires: end, directionVoice: listen, readyAt: review.readyAt)
        self.review = nil
        expiry = Task { [weak self, weak studio] in
            do { try await ContinuousClock().sleep(until: end) } catch { return }
            guard let self, let studio, self.grant?.expires == end else { return }
            self.stop(studio)
            studio.notify("Arrow controls expired.")
        }
        if listen && !studio.listening.active { studio.toggleContinuousListening() }
    }

    func stop(_ studio: Studio, pausePending: Bool = true) {
        guard turn != nil else { return }
        let previous = grant
        dispatch?.cancel()
        dispatch = nil
        expiry?.cancel()
        expiry = nil
        grant = nil
        review = nil
        if previous != nil {
            if studio.microphoneActive || studio.listening.active { studio.cancelVoice() }
            if DirectArrow.recognizes(studio.draft) { studio.draft = "" }
        }
        if pausePending, let previous, previous.sent, studio.connection == .online, !studio.emergency,
            let task = studio.snapshot.tasks.first(where: { $0.id == previous.page.task }),
            task.active, task.confirmation == nil,
            task.updatedAt == previous.readyAt
                || (task.goal == previous.pending?.goal && task.state != .waitingForUser)
        {
            studio.control(.pause, previous.page.task)
        }
    }

    func editing(_ studio: Studio) {
        guard grant != nil, !busy, !studio.draft.isEmpty else { return }
        // Even a type-and-erase within one main-thread turn must retire
        // speech already in progress. Observation alone can coalesce edits.
        grant?.turn = UUID()
        if studio.listening.active { studio.listening.pause("Send or clear the draft") }
        studio.voiceTranscript = ""
    }

    func reconcile(_ studio: Studio, now: ContinuousClock.Instant = .now) {
        if let review {
            if page(studio) != review.page || ready(studio)?.updatedAt != review.readyAt {
                stop(studio)
            }
            return
        }
        guard var grant else { return }
        guard now < grant.expires, let task = studio.commandAgent,
            task.state != .paused, grant.page == page(studio)
        else { stop(studio); return }
        if let pending = grant.pending, grant.sent, task.updatedAt > grant.readyAt {
            guard task.goal == pending.goal else { stop(studio); return }
            if task.state != .waitingForUser { return }
            guard ready(studio) != nil, task.history.last == "press · VERIFIED" else {
                stop(studio)
                return
            }
            grant.readyAt = task.updatedAt
            grant.pending = nil
            grant.sent = false
            grant.turn = UUID()
            self.grant = grant
            if grant.remaining == 0 {
                stop(studio)
                studio.notify("All 24 arrows used. Arrow controls are off.")
            }
        } else if ready(studio)?.updatedAt != grant.readyAt {
            stop(studio)
        }
    }

    func send(_ goal: String, in studio: Studio) {
        guard var grant, grant.pending == nil, grant.remaining > 0 else { return }
        guard let input = DirectArrow(id: grant.page.task, goal: goal, readyAt: grant.readyAt) else {
            studio.notify("Use one arrow direction or turn off arrow controls for other instructions.")
            return
        }
        guard ContinuousClock.now < grant.expires, ready(studio)?.updatedAt == input.readyAt,
            page(studio) == grant.page
        else { stop(studio); return }
        grant.pending = input
        grant.remaining -= 1
        grant.turn = UUID()
        let command = grant.turn
        self.grant = grant
        studio.draft = ""
        dispatch = Task { [weak self, weak studio] in
            guard let self, let studio, self.turn == command else { return }
            self.reconcile(studio)
            guard self.turn == command, !Task.isCancelled else { return }
            self.grant?.sent = true
            do { try await self.deliver(studio, input) } catch {
                guard self.turn == command else { return }
                self.stop(studio)
                studio.report(error)
            }
        }
    }
}
