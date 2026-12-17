import AppKit
import Foundation
import Observation
import OrbitCore
import UniformTypeIdentifiers

/// Authorizes one file in memory during Live. A different user instruction
/// unpins ordinary commands such as "scroll down" without losing the draft.
@MainActor @Observable final class PDFReaderSession {
    struct Grant {
        let id = UUID()
        let file: DocumentOpeningFile
        let receipt: FileCheck
        let scope: CommandScope
        let deadline: ContinuousClock.Instant
        let window: PDFReaderWindow
    }

    private(set) var grant: Grant?
    /// Changes on page navigation, dismissal, grant replacement and release.
    /// This token is also part of a speech turn and of each disclosure receipt.
    private(set) var turn: UUID?
    private var editingDraft: String?
    private var source: PDFSource?
    private var budget: SequenceBudget?
    private(set) var marked: Data?
    private(set) var page = 1
    private(set) var markCount = 0
    private(set) var pinned = false
    private(set) var pending: PDFReaderPlan?
    private var sending: PDFReaderPlan?
    private(set) var busy = false
    private(set) var response: String?
    private(set) var spentCalls = 0
    private(set) var spentTokens = 0
    private(set) var spentUSD = 0.0
    var visible: Bool { grant != nil }
    var needsReview: Bool { pending != nil || busy || saving }
    var pageCount: Int { source?.pageCount ?? 0 }
    var name: String { grant?.file.url.lastPathComponent ?? "PDF" }
    var unsaved: Bool { marked != nil && !saved }
    private(set) var saved = false
    private(set) var saving = false
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var picker: NSSavePanel?
    @ObservationIgnored private var work: Task<Void, Never>?

    private func scope(_ studio: Studio) -> CommandScope {
        CommandScope(
            studio,
            route: grant?.scope.route
                ?? ResolvedCommand(
                    target: "files", title: "PDF Reader", mode: .background, goal: "Review PDF"))
    }

    func open(
        _ source: PDFSource, data: Data, file: DocumentOpeningFile, receipt: FileCheck,
        deadline: ContinuousClock.Instant, studio: Studio
    ) throws {
        guard !visible, file.application == .reader, studio.live.active,
            studio.readyWorkspace == nil, deadline > .now
        else { throw UserIssue("Close the current document or finish the open workspace first.") }
        let window = PDFReaderWindow(testing: studio.isTesting)
        try window.render(data, page: 1, pages: source.pageCount, marked: false)
        let grant = Grant(
            file: file, receipt: receipt, scope: scope(studio), deadline: deadline,
            window: window)
        self.grant = grant
        turn = UUID()
        self.source = source
        page = 1
        pinned = true
        budget = SequenceBudget(studio.preferences)
        window.onDismiss = { [weak self, weak studio, id = grant.id] in
            guard let self, let studio, self.grant?.id == id else { return }
            self.dismissWindow(studio)
        }
        window.onStep = { [weak self, weak studio, id = grant.id] delta in
            guard let self, let studio, self.pinned, self.grant?.id == id else { return }
            self.step(delta, studio: studio)
        }
        window.present()
        studio.live.record(.pdfOpened, session: grant.scope.liveID, receipt: grant.id)
        expiry = Task { [weak self, weak studio, id = grant.id] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let studio, self.grant?.id == id else { return }
            close(studio)
            studio.notify("PDF access expired. Open the file again.")
        }
    }

    private func cancelRequest(_ studio: Studio) {
        if [editingDraft, pending?.scope.draft, sending?.scope.draft].contains(studio.draft) {
            studio.draft = ""
        }
        editingDraft = nil
        work?.cancel()
        work = nil
        let old = picker
        picker = nil
        old?.cancel(nil)
        sending?.cancel(in: studio)
        sending = nil
        pending = nil
        busy = false
        saving = false
    }

    func dismissWindow(_ studio: Studio) {
        guard visible else { return }
        guard unsaved else { close(studio); return }
        turn = UUID()
        pinned = false
        cancelRequest(studio)
        grant?.window.hide()
        response = nil
    }

    func close(_ studio: Studio) {
        guard visible else { return }
        turn = nil
        cancelRequest(studio)
        expiry?.cancel()
        expiry = nil
        grant?.window.releaseDocument()
        studio.live.record(.pdfClosed, session: grant?.scope.liveID)
        grant = nil
        source = nil
        budget = nil
        response = nil
        marked = nil
        markCount = 0
        pinned = false
        saved = false
        spentCalls = 0
        spentTokens = 0
        spentUSD = 0
    }

    private func validate(_ grant: Grant, _ turn: CommandScope, _ studio: Studio) throws {
        try Task.checkCancellation()
        guard self.turn == turn.readerTurn else { throw CancellationError() }
        guard self.grant?.id == grant.id, turn == scope(studio), studio.live.active,
            turn.liveID == grant.scope.liveID, turn.session == grant.scope.session,
            turn.generation == grant.scope.generation, turn.patterns == grant.scope.patterns,
            ContinuationAuthority(turn) == ContinuationAuthority(grant.scope),
            studio.connection == .online, !studio.emergency, !studio.snapshot.stopped,
            !studio.damagedPreferences, !studio.preferences.readOnly,
            !studio.preferences.excludedApps.contains(Brand.bundleIdentifier),
            !studio.preferences.masks.contains(where: { key, set in
                set.enabled && set.count > 0
                    && (key == "files" || key.hasPrefix("display:")
                        || key == "native:" + Brand.bundleIdentifier)
            }),
            studio.target == "automatic", studio.mode == .background, studio.followup == nil,
            studio.orderedRun == nil, studio.inquiry == nil, studio.live.choices.isEmpty,
            !studio.liveFiles.needsReview, !studio.documents.needsReview,
            !studio.localAudio.needsReview, !studio.music.needsReview,
            !studio.confirmRemote, studio.pendingRemote == nil, studio.verifyText.isEmpty,
            !studio.credentials.changing, studio.arrows.turn == nil, !studio.pickingDisplays,
            !studio.snapshot.tasks.contains(where: {
                $0.canContinue && ($0.confirmation != nil || $0.target.hasPrefix("display:"))
            }),
            ContinuousClock.now < grant.deadline, grant.window.displays(page: page)
        else { throw UserIssue("The PDF or permission changed. Reopen it before continuing.") }
    }

    private func recheck(_ grant: Grant, _ turn: CommandScope, _ studio: Studio) async throws {
        try validate(grant, turn, studio)
        do {
            _ = try await studio.client.call("inspect_file", grant.receipt, as: FilteredExcerpt.self)
            try await Task.detached { try grant.file.validate() }.value
        } catch {
            guard self.turn == turn.readerTurn, self.grant?.id == grant.id else {
                throw CancellationError()
            }
            close(studio)
            throw DocumentFolder.stale
        }
        try validate(grant, turn, studio)
    }

    func handle(_ text: String, studio: Studio) async throws -> Bool {
        guard let grant else { return false }
        guard !needsReview else { throw UserIssue("Finish the PDF review first.") }
        guard let command = try PDFCommand.parse(text, pinned: pinned) else {
            pinned = false
            grant.window.hide()
            return false
        }
        if command == .close {
            guard !unsaved else {
                throw UserIssue("Save a copy first or discard your highlights in the reader.")
            }
            close(studio)
            studio.draft = ""
            return true
        }
        guard pinned || command == .focus else {
            throw UserIssue("Choose Show PDF to continue with this document.")
        }
        if command == .focus { try studio.live.selectDocument(in: studio) }
        try await perform(command, grant: grant, studio: studio, typed: true)
        return true
    }

    func step(_ delta: Int, studio: Studio) {
        guard let grant, studio.canDispatch, !needsReview, work == nil,
            studio.draft.isEmpty, studio.readyWorkspace == nil, pinned || delta == 0
        else { return }
        work = Task { [weak self, weak studio] in
            guard let self, !Task.isCancelled, self.grant?.id == grant.id else { return }
            defer { if self.grant?.id == grant.id { self.work = nil } }
            guard let studio, !needsReview, studio.canDispatch, studio.draft.isEmpty else { return }
            do {
                try await perform(
                    delta == 0 ? .focus : .move(delta), grant: grant, studio: studio, typed: false)
            } catch { if !Task.isCancelled { studio.report(error) } }
        }
    }

    private func perform(
        _ command: PDFCommand, grant: Grant, studio: Studio, typed: Bool
    ) async throws {
        let turn = scope(studio)
        guard !needsReview, let source, studio.readyWorkspace == nil else {
            throw UserIssue("Finish the current review or workspace first.")
        }
        busy = true
        editingDraft = typed ? turn.draft : nil
        var changedPage = false
        defer {
            if self.grant?.id == grant.id, self.turn == turn.readerTurn {
                busy = false
                editingDraft = nil
                if changedPage { self.turn = UUID() }
            }
        }
        try await recheck(grant, turn, studio)
        let newPage: Int
        switch command {
        case .jump(let number): newPage = number
        case .last: newPage = pageCount
        case .move(let delta): newPage = page + delta
        default: newPage = page
        }
        guard (1...pageCount).contains(newPage) else {
            throw UserIssue("This PDF has \(pageCount) pages. Choose a page from 1 to \(pageCount).")
        }
        var review: PDFReaderPlan?
        switch command {
        case .move, .jump, .last, .focus:
            try grant.window.render(nil, page: newPage, pages: pageCount, marked: marked != nil)
            if newPage != page {
                studio.live.record(.pdfPage, session: turn.liveID)
            } else if !pinned {
                studio.live.record(.pdfShown, session: turn.liveID)
            }
            page = newPage
            changedPage = true
            if command != .focus { response = nil }
        case .question(let query, let coverage), .passage(let query, let coverage):
            let pages = coverage == .document ? 1...pageCount : page...page
            let excerpt: String
            do {
                excerpt = try await source.evidence(in: pages)
            } catch PDFSourceError.limit {
                throw UserIssue(
                    "The requested text exceeds 4,096 characters. Go to one page and ask about that page instead."
                )
            }
            try validate(grant, turn, studio)
            let operation: PDFReaderPlan.Operation =
                if case .passage = command { .passage } else { .answer }
            guard let budget else { throw UserIssue("Reopen this PDF to use the planner again.") }
            _ = try budget.remainingSeconds()
            review = try await PDFReaderPlan.prepare(
                operation, query: query, excerpt: excerpt, page: page, pages: pages, in: studio,
                scope: turn)
            try await recheck(grant, turn, studio)
            response = nil
        case .exact(let quote, let coverage):
            let pages = coverage == .document ? 1...pageCount : page...page
            try await highlight(quote, within: pages, grant: grant, turn: turn, studio: studio)
            studio.live.record(.pdfExact, session: turn.liveID)
            changedPage = true
        case .export:
            guard marked != nil else { throw UserIssue("Add a highlight before saving a copy.") }
            response = "Choose Save copy to review the destination."
        case .close: return
        }
        pinned = true
        grant.window.present()
        if review == nil && typed && turn.draft == studio.draft { studio.draft = "" }
        pending = review
        studio.present(.resizeCommand)
    }

    private func highlight(
        _ phrase: String, within pages: ClosedRange<Int>, grant: Grant, turn: CommandScope,
        studio: Studio
    ) async throws {
        guard let source, markCount < 24 else {
            throw UserIssue("Save this copy before adding more highlights.")
        }
        let destination = try await source.locate(phrase, in: pages)
        try validate(grant, turn, studio)
        let output = try await source.highlight(phrase, page: destination)
        let next = try await PDFSource.open(data: output)
        try await recheck(grant, turn, studio)
        try grant.window.render(output, page: destination, pages: pageCount, marked: true)
        page = destination
        self.source = next
        marked = output
        markCount += 1
        saved = false
        response = "Highlighted on page \(page) · Original unchanged"
    }

    func dismissReview(_ studio: Studio) {
        if pending?.scope.draft == studio.draft { studio.draft = "" }
        pending = nil
    }

    func approve(_ id: String, studio: Studio) async throws {
        guard let grant, let offer = pending, offer.id == id, !busy, page == offer.page,
            var budget, pinned, studio.canDispatch
        else { throw UserIssue("Review this page again.") }
        pending = nil
        sending = offer
        busy = true
        var requested = false
        var applied = false
        defer {
            if self.grant?.id == grant.id, self.turn == offer.scope.readerTurn {
                if requested, offer.scope == scope(studio) {
                    studio.live.record(
                        .pdfModel(offer.operation, offer.provider, confirmed: applied),
                        session: offer.scope.liveID)
                }
                if sending != nil { offer.cancel(in: studio) }
                sending = nil
                busy = false
                if offer.scope.draft == studio.draft { studio.draft = "" }
                self.turn = UUID()
            }
        }
        let result = try await offer.send(in: studio, budget: budget) {
            guard self.sending?.id == id, self.pinned, self.page == offer.page else {
                throw CancellationError()
            }
            try await self.recheck(grant, offer.scope, studio)
        } willSend: {
            try self.validate(grant, offer.scope, studio)
            guard self.sending?.id == id, self.pinned, self.page == offer.page else {
                throw CancellationError()
            }
            // Consume only at dispatch. Never replay an approval with uncertain usage.
            self.budget = nil
            requested = true
        }
        try await recheck(grant, offer.scope, studio)
        guard sending?.id == id, pinned, page == offer.page else { throw CancellationError() }
        sending = nil
        try budget.consume(result.metrics)
        self.budget = budget
        spentCalls += 1
        spentTokens += Int(result.metrics["combined_tokens"]?.double ?? 0)
        spentUSD += result.metrics["combined_estimated_cost_usd"]?.double ?? 0
        guard !result.body.isEmpty else {
            throw UserIssue(
                "No matching passage was found in the reviewed text. No highlight was added.")
        }
        let checked = try await studio.protectText(result.body)
        guard checked.labels == ["PUBLIC"], checked.text == result.body else {
            throw UserIssue("The response was withheld by your privacy settings.")
        }
        try await recheck(grant, offer.scope, studio)
        guard pinned, page == offer.page else { throw CancellationError() }
        switch offer.operation {
        case .answer:
            guard let grounding = offer.grounding else { throw PDFSourceError.verification }
            response = try grounding.checked(checked.text)
        case .passage:
            try await highlight(
                checked.text, within: offer.pages, grant: grant, turn: offer.scope, studio: studio)
        }
        applied = true
    }

    func showSavePanel(_ studio: Studio) {
        guard !studio.isTesting, canSave(studio), let grant else { return }
        let turn = scope(studio)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Highlighted copy.pdf"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = false
        panel.message =
            "Save the full document with highlights. This includes every page and its original contents. Choose a new name."
        saving = true
        picker = panel
        panel.begin { [weak self, weak studio] response in
            guard let self, let studio, self.picker === panel else { return }
            self.saving = false
            self.picker = nil
            guard response == .OK, let url = panel.url, self.grant?.id == grant.id else { return }
            studio.run {
                guard turn == self.scope(studio), self.grant?.id == grant.id else {
                    throw DocumentFolder.stale
                }
                try await self.export(to: url, studio: studio)
            }
        }
    }

    func canSave(_ studio: Studio) -> Bool {
        !needsReview && marked != nil && pinned && studio.canDispatch && studio.draft.isEmpty
    }

    func export(to url: URL, studio: Studio) async throws {
        guard canSave(studio), let grant, let marked else { throw DocumentFolder.stale }
        let turn = scope(studio)
        saving = true
        defer { if self.grant?.id == grant.id, self.turn == turn.readerTurn { saving = false } }
        try await recheck(grant, turn, studio)
        let name = try await studio.protectText(url.lastPathComponent)
        let path = try await studio.protectText(url.path)
        guard path.text == url.path, name.text == url.lastPathComponent, path.labels == ["PUBLIC"],
            name.labels == ["PUBLIC"]
        else { throw UserIssue("Choose an unprotected destination.") }
        try await recheck(grant, turn, studio)
        let prepared = try await Task.detached { try PDFExport.stage(marked, at: url) }.value
        try await recheck(grant, turn, studio)
        try prepared.publish()
        studio.live.record(.pdfSaved, session: turn.liveID)
        saved = true
        response = "Saved a separate PDF · Original unchanged"
    }
}
