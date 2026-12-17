import AppKit
import Foundation
import OrbitCore
import OrbitIPC

struct ProtectedText: Decodable, Sendable {
    let text: String
    let labels: [String]
}

@MainActor extension Studio {
    func closeInquiry() {
        guard let review = inquiry else { return }
        if let run = review.precedingRun, run.reviewStatus != .handedOff, run.reviewStatus != .answered {
            run.reviewStatus = .cleared
        }
        cancelSuggestion(review)
        inquiry = nil
        review.clear()
    }

    func startInquiry(_ request: String, continuing: Bool = false, budget: SequenceBudget? = nil)
        -> LocalInquiry?
    {
        guard target == "automatic", canDispatch, pendingRemote == nil,
            orderedRun == nil, followup == nil, !snapshot.stopped,
            !request.isEmpty, request.unicodeScalars.count <= 4096,
            CommandIntent.control(request) == nil
        else { return nil }
        closeInquiry()
        routePreview = nil
        problem = nil
        if !continuing { destinations = nil }
        let review = LocalInquiry(studio: self, request: request)
        if let budget { review.budget = budget }
        inquiry = review
        let deadline = review.budget.deadline
        review.expiry = Task { [weak self, weak review] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let review, self.inquiry === review else { return }
            self.closeInquiry()
            self.problem = "This review expired. Start a new request to continue."
        }
        return review
    }

    /// Never fall through to a capture of the user's foreground window
    /// after recognizing a file or cross-app task.
    func consultTools(_ instruction: String, preview: Bool) -> Bool {
        do {
            let compose = TaskOutline.requestsDraft(instruction)
            let sources =
                try compose
                ? TaskOutline.explicitMixedDraft(instruction)
                : TaskOutline.explicitMixedQuestion(instruction)
            let search =
                sources == nil
                ? try LocalFileQuery.parse(instruction) ?? TaskOutline.explicitFileQuestion(instruction)
                : nil
            let answer = !compose && (sources != nil || TaskOutline.requestsAnswer(instruction))
            let fileRequest = search.map { _ in RoutingText(instruction) }
            // An unsafe second reference is not the same as a file-only
            // request. Do not silently drop it while choosing the shortcut.
            if answer || compose { try fileRequest?.requireSafe() }
            let separateSite = fileRequest?.addresses.isEmpty == false
            let mixed =
                sources != nil || separateSite || answer || TaskOutline.benefitsFromPlan(instruction)
            if let search, !separateSite,
                !mixed || ((compose || answer) && !TaskOutline.needsDestinations(instruction))
            {
                if preview || mode == .dryRun {
                    previewingWebsite = true
                    routePreview =
                        "Search filenames in a folder you choose. No files have been read."
                        + (compose ? " You can review a filtered excerpt before drafting locally." : "")
                        + (answer ? " Review a filtered excerpt before requesting an answer." : "")
                } else if let review = startInquiry(instruction) {
                    review.configure(TaskOutline(search: search, compose: compose, answer: answer))
                }
                return true
            }
            // Keep explicitly ordered commands, navigation and real current-view
            // actions on their normal path. No local AI is invoked for a dry run.
            if !compose, !answer, (try? OrderedCommand.parse(instruction)) != nil { return false }
            let openRequest =
                preferences.planOpenRequests && preferences.provider != .mock
                && readyWorkspace == nil && !live.appWindow.engaged
                && CommandIntent.browserScroll(instruction) == nil
                && !CommandIntent.needsPriorWorkspace(instruction)
                && (try? CommandIntent.parse(instruction)) == .current
            guard mixed || answer || openRequest else { return false }
            if preview || mode == .dryRun {
                previewingWebsite = true
                routePreview =
                    "Review a plan before opening any destination. No model was contacted and no window was read."
                return true
            }
            if let reading = try sources
                ?? (answer ? TaskOutline.explicitWebsiteQuestion(instruction) : nil)
            {
                // The user supplied the full list. Show the actual order and
                // permissions without asking a model to restate the addresses.
                let routing = RoutingText(instruction)
                try routing.requireSafe()
                if reading.compose {
                    let steps = (reading.beforeSearch?.steps ?? []) + (reading.command?.steps ?? [])
                    guard steps.count == routing.addresses.count,
                        steps.allSatisfy({ step in
                            guard case .website(let url, _) = step.destination else { return false }
                            return routing.addresses.values.contains(url)
                        })
                    else {
                        throw UserIssue("Name each website with its complete address before drafting.")
                    }
                }
                if let review = startInquiry(instruction) { review.configure(reading) }
            } else if preferences.provider == .mock {
                problem = "Choose a model or use Plan on this Mac to review a multi-tool request."
            } else {
                suggestOutline()
            }
            return true
        } catch { report(error); return true }
    }

    func performLocal(_ review: LocalInquiry, job: @escaping @MainActor () async throws -> Void) {
        guard review.current(self), !review.busy else { return }
        review.error = nil
        review.busy = true
        review.work = Task { [weak self, weak review] in
            guard let self, let review else { return }
            defer { review.busy = false; review.work = nil }
            guard review.current(self) else { return }
            do {
                try Task.checkCancellation()
                try await job()
            } catch is CancellationError {
                // A credential lookup can be superseded independently of
                // this task. Never strand an active user on a blank review.
                if !Task.isCancelled, review.current(self) {
                    review.error = "The request was interrupted. Check the planner and start again."
                }
                return
            } catch {
                guard review.current(self) else { return }
                if let issue = error as? UserIssue {
                    review.error = issue.message
                } else if let issue = error as? IPCError {
                    review.error = issue.localizedDescription
                } else {
                    review.error = "The local step could not finish. Simplify the request and try again."
                }
            }
        }
    }

    func textPolicy(_ target: String) -> Policy {
        var rules = Policy(
            patterns: customPatterns.split(separator: "\n").map(String.init),
            categories: preferences.categories.sorted())
        rules.allowedTargets = [target]
        return rules
    }

    func protectText(_ text: String, document: Bool = false) async throws -> ProtectedText {
        struct Input: Encodable, Sendable {
            let text: String
            let policy: Policy
            let document: Bool?
        }
        return try await client.call(
            "check_local_text",
            Input(text: text, policy: textPolicy("local-text"), document: document ? true : nil),
            as: ProtectedText.self)
    }

    func suggestOutline(onDevice: Bool = false) {
        let request = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let review = startInquiry(request) else { return }
        if onDevice { review.planner = .apple }
        performLocal(review) { [self] in
            if review.planner == .apple, let reason = OnDeviceModel.unavailable {
                throw UserIssue(reason + " You can still name destinations directly or find a file.")
            }
            let input = RoutingText(request)
            try input.requireSafe()
            let protected = try await protectText(input.masked)
            guard review.current(self), !Task.isCancelled else { return }
            review.dataLabels.formUnion(protected.labels)
            if review.planner != .apple {
                try offerProvider(
                    review, operation: .outline, instruction: protected.text, aliases: input.addresses)
                return
            }
            _ = try review.budget.remainingSeconds()
            guard review.dataLabels.isSubset(of: labels), !review.dataLabels.contains("CREDENTIAL")
            else {
                throw UserIssue("Check data access for this request in Library.")
            }
            let proposed = try await LocalPlanner.outline(
                for: protected.text, addresses: input.addresses, original: request,
                maxTokens: review.budget.limits.maxTokens)
            guard review.current(self), !Task.isCancelled else { return }
            try review.chargeLocalModel(tokens: proposed.tokens)
            review.configure(proposed.value)
        }
    }

    func runOutline(_ review: LocalInquiry) {
        guard review.current(self), review.phase == .outline, !review.unusable,
            !review.busy, let proposed = review.proposal
        else { return }
        if proposed.current {
            guard review.foreground == foregroundRevision, readyWorkspace == nil,
                case .current = try? CommandIntent.parse(review.request),
                (try? review.budget.remainingSeconds()) != nil
            else {
                review.error = "The current app is uncertain. Name the destination in your instruction."
                return
            }
            closeInquiry()
            let request = review.request
            let budget = review.budget
            prepareAutomatic(goal: request, localPreview: false, livePreview: false) {
                [self] candidate in
                guard var route = candidate, route.continuation == nil else {
                    problem = "Start a new command for this window."
                    return
                }
                route.remainingBudget = budget
                submitPrepared(
                    route: route, goal: route.goal, allowRemote: false,
                    demo: false, executeDemo: false, localPreview: false, livePreview: false)
            }
        } else if let next = proposed.beforeSearch ?? proposed.command {
            let follow = NextReview(review, plan: proposed)
            guard
                follow != nil || (!proposed.compose && !proposed.answer && proposed.beforeSearch == nil)
            else {
                review.error = "Review the selected file again before continuing."
                return
            }
            let comparisonApps = review.comparisonApps
            closeInquiry()
            // Only typed destinations proceed. An excerpt never becomes the
            // next task's instruction, argument, address or model context.
            beginDestinations(
                next, preview: false, nextReview: follow,
                budget: review.budget, comparisonApps: comparisonApps)
        } else if proposed.compose {
            prepareResponse(review)
        }
    }
}
