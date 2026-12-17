import AppKit
import OrbitCore

extension Studio {
    func eligibleResult(_ id: String) -> Agent? {
        guard let task = snapshot.tasks.first(where: { $0.id == id }),
            task.state == .completed, task.livePreview != true, task.mode != .dryRun,
            !task.target.hasPrefix("display:"), task.preview != nil, !task.summary.isEmpty,
            task.summary.unicodeScalars.count <= 4096, let labels = task.labels,
            !labels.contains("CREDENTIAL"),
            let last = task.history.last,
            last.hasPrefix("read · VERIFIED · ") || last.hasPrefix("extract · VERIFIED · "),
            task.summary != "Verified the last action."
        else { return nil }
        return task
    }

    func offerDraftFromResult(_ source: String, request: String, budget: SequenceBudget? = nil) {
        guard let task = eligibleResult(source), let labels = task.labels,
            Set(labels).isSubset(of: self.labels),
            let review = startInquiry(request, budget: budget)
        else { return }
        review.directSource = DraftSource(id: source, title: task.target, task: task)
        review.dataLabels = Set(labels)
        review.evidence = FilteredExcerpt(
            excerpt: task.summary, truncated: task.partialExcerpt, labels: labels)
        review.phase = .excerpt
    }

    func prepareResponse(_ review: LocalInquiry, onDevice: Bool = false) {
        guard review.current(self), mode != .dryRun, !review.busy else { return }
        if review.answering && review.phase != .excerpt { return }
        let back = review.phase
        let operation: SuggestionKind = review.answering ? .answer : .draft
        review.phase = .writing
        performLocal(review) { [self] in
            defer { if review.phase == .writing { review.phase = back } }
            try await validateEvidence(review)
            let instruction = RoutingText(review.request)
            try instruction.requireSafe()
            let request = try await protectText(instruction.masked)
            var evidence = ""
            let included = review.included
            let selected = try selectedEvidence(review)
            // Keep trusted receipt boundaries separate from the filtered
            // text. A source cannot claim to be a second reviewed result.
            var clipping = review.evidence.map { [$0.truncated] } ?? []
            clipping += review.extraFiles.map { $0.detail.truncated }
            for source in review.sources where included.contains(source.id) {
                guard let task = reviewedResult(source) else {
                    throw UserIssue("A source changed. Review the selection again.")
                }
                clipping.append(task.partialExcerpt)
            }
            if let excerpt = selected {
                review.dataLabels.formUnion(excerpt.labels)
                let source = RoutingText(excerpt.excerpt, purpose: .evidence)
                try source.requireSafe()
                let checked = try await protectText(source.masked)
                evidence = checked.text
                review.dataLabels.formUnion(checked.labels)
            }
            try await validateEvidence(review)
            guard review.included == included, try selectedEvidence(review) == selected else {
                throw UserIssue("The selected evidence changed. Review the sources again.")
            }
            guard review.current(self), !Task.isCancelled,
                review.answering == (operation == .answer)
            else { return }
            review.dataLabels.formUnion(request.labels)
            guard review.dataLabels.isSubset(of: labels), !review.dataLabels.contains("CREDENTIAL")
            else {
                throw UserIssue(
                    "Check data access in Library before using these sources."
                )
            }
            if !onDevice && review.planner != .apple {
                try offerProvider(
                    review, operation: operation, instruction: request.text, evidence: evidence,
                    clipping: clipping)
                return
            }
            _ = try review.budget.remainingSeconds()
            let text: (value: String, tokens: Int)
            if operation == .answer {
                text = try await LocalPlanner.answer(
                    request: request.text, evidence: evidence, clipping: clipping,
                    maxTokens: review.budget.limits.maxTokens)
            } else {
                text = try await LocalPlanner.compose(
                    request: request.text, evidence: evidence, maxTokens: review.budget.limits.maxTokens)
            }
            guard review.current(self), !Task.isCancelled else { return }
            try review.chargeLocalModel(tokens: text.tokens)
            let filtered = try await protectText(text.value)
            try await validateEvidence(review)
            guard review.included == included, try selectedEvidence(review) == selected else {
                throw UserIssue("The selected evidence changed. Review the sources again.")
            }
            guard review.current(self), !Task.isCancelled else { return }
            review.dataLabels.formUnion(filtered.labels)
            try review.showResponse(filtered.text, provider: .apple)
        }
    }

    var mailBlock: String? {
        if preferences.localOnly { return "Local only is on. Mail drafts may sync to an account." }
        if preferences.readOnly || mode == .dryRun || mode == .guide || mode == .autonomous {
            return "Use a writable Background or Companion task to hand off to Mail."
        }
        if preferences.excludedApps.contains("com.apple.mail") { return "Mail is excluded in Privacy." }
        if snapshot.tasks.contains(where: {
            !$0.state.isTerminal
                && ($0.target == "native:com.apple.mail" || $0.target.hasPrefix("display:"))
        }) {
            return "Close active Mail and display tasks before opening this draft."
        }
        return nil
    }

    func reviewMail(_ review: LocalInquiry) {
        guard !review.answering, review.phase == .draft, mailBlock == nil else { return }
        let body = review.body
        performLocal(review) { [self] in
            try await validateEvidence(review)
            _ = try LocalInquiry.mailDraft(body)
            let filtered = try await protectText(body)
            guard review.current(self), body == review.body, !Task.isCancelled else { return }
            review.dataLabels.formUnion(filtered.labels)
            guard filtered.text == body, review.dataLabels.isSubset(of: externalLabels) else {
                throw UserIssue(
                    "The draft contains protected information. Check its text and sharing permissions.")
            }
            review.reviewedBody = body
            review.phase = .permission
        }
    }

    func handToMail(_ review: LocalInquiry) {
        guard !isTesting, !review.answering, review.phase == .permission,
            let approved = review.reviewedBody,
            approved == review.body, mailBlock == nil
        else { return }
        review.reviewedBody = nil
        review.phase = .draft
        performLocal(review) { [self] in
            let url = try LocalInquiry.mailDraft(approved)
            let app = try await environment.named("Mail")
            guard app.bundle == "com.apple.mail" else { throw UserIssue("Apple Mail is unavailable.") }
            try await validateEvidence(review)
            guard review.current(self), !Task.isCancelled, approved == review.body, mailBlock == nil,
                review.dataLabels.isSubset(of: externalLabels)
            else { return }
            try review.budget.consumeLocalStep()
            let opened = try await NSWorkspace.shared.open(
                [url], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
            guard review.current(self), opened.bundleIdentifier == "com.apple.mail" else { return }
            review.precedingRun?.reviewStatus = .handedOff
            closeInquiry()
            draft = ""
            notify("Draft handed to Apple Mail. Check the compose window. Orbit did not send it.")
        }
    }
}
