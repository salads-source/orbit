import AppKit
import Observation
import OrbitCore
import OrbitIPC

/// A folder grant only permits local preparation. Every write, including
/// rollback, needs a new engine review and a deliberate button press.
@MainActor @Observable final class LiveFiles {
    private struct Grant {
        let folder: DocumentFolder
        let session: UUID?
        let command: UUID
        let generation: UUID
        let authority: ContinuationAuthority
        let patterns: String
        let deadline: ContinuousClock.Instant
        let reusable: Bool

        func valid(_ scope: CommandScope) -> Bool {
            session != nil && session == scope.liveID && command == scope.session
                && generation == scope.generation && authority == ContinuationAuthority(scope)
                && patterns == scope.patterns && .now < deadline
        }
    }

    private struct Turn {
        let id = UUID()
        let scope: CommandScope
        let deadline: ContinuousClock.Instant
        let change: FileInstruction?
        let task: String
        var undo: Bool { change == nil }
    }

    struct Offer: Identifiable {
        let id = UUID()
        let description: String
        let content: String?
        let undo: Bool
        fileprivate let review: Review
        fileprivate let client: EngineClient
        fileprivate let expires: ContinuousClock.Instant
        fileprivate var method: String { undo ? "undo_commit" : "file_commit" }
        fileprivate func decline() {
            Task { [method, client, nonce = review.nonce] in
                _ = try? await client.call(method, Reviewed(nonce: nonce, allow: false), as: Empty.self)
            }
        }
    }

    private struct Committed: Decodable, Sendable { let taskId: String }
    private var pending: Turn?
    private var grant: Grant?
    private var last: String?
    private(set) var offer: Offer?
    private(set) var busy = false
    private(set) var status: String?
    var reuse = false
    var needsReview: Bool { pending != nil || busy }
    var visible: Bool { needsReview || status != nil || grant != nil }
    var folder: URL? { grant?.folder.url }
    var reusingFolder: Bool { grant?.reusable == true }
    var canUndo: Bool { !needsReview && last != nil && grant != nil }
    var operation: String { pending?.change?.operation.label ?? (pending == nil ? "Files" : "Undo") }
    @ObservationIgnored private var picker: NSOpenPanel?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    func cancel(clearingDraftIn studio: Studio? = nil) {
        let original = pending?.scope.draft
        pending = nil
        offer?.decline()
        offer = nil
        expiry?.cancel()
        expiry = nil
        picker?.cancel(nil)
        picker = nil
        last = nil
        grant = nil
        reuse = false
        busy = false
        status = nil
        if let studio, original == studio.draft { studio.draft = "" }
    }

    func dismiss(_ studio: Studio) {
        cancel(clearingDraftIn: studio)
        studio.present(.resizeCommand)
    }

    private func expire(_ date: ContinuousClock.Instant, in studio: Studio) {
        expiry?.cancel()
        expiry = Task { [weak self, weak studio] in
            do { try await Task.sleep(until: date, clock: .continuous) } catch { return }
            guard let self, let studio, !Task.isCancelled else { return }
            self.cancel(clearingDraftIn: studio)
            studio.notify("File access expired. Request a fresh review.")
            studio.present(.resizeCommand)
        }
    }

    private func check(_ turn: Turn, _ studio: Studio) throws {
        try Task.checkCancellation()
        let mask = studio.preferences.masks["files"]
        guard pending?.id == turn.id, .now < turn.deadline,
            turn.scope == CommandScope(studio, route: turn.scope.route),
            studio.live.active, studio.target == "automatic", studio.mode == .background,
            studio.connection == .online, !studio.emergency, !studio.snapshot.stopped,
            !studio.damagedPreferences, !studio.credentials.changing, studio.followup == nil,
            studio.orderedRun == nil, studio.inquiry == nil, studio.verifyText.isEmpty,
            studio.pendingRemote == nil, !studio.confirmRemote, studio.arrows.turn == nil,
            !studio.documents.needsReview, !studio.music.needsReview, !studio.localAudio.needsReview,
            !studio.preferences.readOnly, !(mask?.enabled == true && (mask?.count ?? 0) > 0),
            grant?.valid(turn.scope) != false
        else {
            throw UserIssue("Check Live, file privacy and writable access, then request a fresh review.")
        }
    }

    private func protect(_ value: String, _ turn: Turn, _ studio: Studio) async throws {
        guard !value.isEmpty else { return }
        let filtered = try await studio.protectText(value)
        try check(turn, studio)
        guard filtered.text == value, filtered.labels == ["PUBLIC"] else {
            throw UserIssue("A name or text was withheld by your privacy settings.")
        }
    }

    func handle(_ text: String, studio: Studio) async throws -> Bool {
        guard !needsReview else { throw UserIssue("Finish the current file review first.") }
        guard let intent = try LiveFileIntent.parse(text) else { return false }
        try await begin(intent, studio)
        return true
    }

    func reviewUndo(_ studio: Studio) async throws {
        guard canUndo, studio.canDispatch, studio.draft.isEmpty else {
            throw UserIssue("Clear the command field before reviewing this undo.")
        }
        try await begin(.undo, studio)
    }

    private func begin(_ intent: LiveFileIntent, _ studio: Studio) async throws {
        let route = ResolvedCommand(
            target: "files", title: "Files", mode: .background, goal: "Review file change")
        let scope = CommandScope(studio, route: route)
        if let grant, !grant.valid(scope) || (!grant.reusable && intent != .undo) { cancel() }
        let deadline = grant?.deadline ?? SequenceBudget(studio.preferences).deadline
        let turn: Turn
        switch intent {
        case .change(let change):
            turn = Turn(
                scope: scope, deadline: deadline, change: change, task: UUID().uuidString.lowercased())
        case .undo:
            guard let last, grant != nil else {
                throw UserIssue("For earlier changes, choose the folder in Library → Files.")
            }
            turn = Turn(scope: scope, deadline: deadline, change: nil, task: last)
        }
        pending = turn
        status = nil
        expire(deadline, in: studio)
        try await perform(turn, studio) {
            if let change = turn.change {
                for value in [change.source, change.destination, change.text] {
                    try await self.protect(value, turn, studio)
                }
            }
            if let grant = self.grant { try await self.prepare(turn, grant, studio) }
        }
    }

    func choose(_ studio: Studio) {
        guard let turn = pending, !turn.undo, picker == nil, grant == nil,
            !busy, !studio.isTesting, studio.canDispatch
        else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        let again = reuse
        panel.prompt = again ? "Allow for Live" : "Choose folder"
        panel.message = "Review changes inside this folder. Every change needs confirmation."
        picker = panel
        panel.begin { [weak self, weak studio] result in
            guard let self, let studio, self.picker === panel, self.pending?.id == turn.id else {
                return
            }
            self.picker = nil
            guard result == .OK, let url = panel.url else { return }
            studio.run {
                guard self.pending?.id == turn.id else { return }
                try await self.selectFolder(url, reuse: again && self.reuse, studio: studio)
            }
        }
    }

    func selectFolder(_ url: URL, reuse: Bool, studio: Studio) async throws {
        guard let turn = pending, !turn.undo, grant == nil, studio.canDispatch, !busy else {
            throw UserIssue("Request a new file review.")
        }
        try await perform(turn, studio) {
            try await self.protect(url.path, turn, studio)
            let folder = try await Task.detached { try DocumentFolder(url) }.value
            try self.check(turn, studio)
            let scope = turn.scope
            let grant = Grant(
                folder: folder, session: scope.liveID, command: scope.session,
                generation: scope.generation,
                authority: ContinuationAuthority(scope), patterns: scope.patterns,
                deadline: turn.deadline, reusable: reuse)
            self.grant = grant
            try await self.prepare(turn, grant, studio)
        }
    }

    private func revalidate(_ grant: Grant, _ turn: Turn, _ studio: Studio) async throws {
        guard
            try await Task.detached(operation: { try DocumentFolder(grant.folder.url) }).value
                == grant.folder
        else { throw DocumentFolder.stale }
        try check(turn, studio)
    }

    private func prepare(_ turn: Turn, _ grant: Grant, _ studio: Studio) async throws {
        try await revalidate(grant, turn, studio)
        let folder = grant.folder.url.path
        let review: Review
        if let change = turn.change {
            for path in [change.source, change.destination] where !path.isEmpty {
                if !turn.scope.patterns.isEmpty {
                    try await protect((path as NSString).lastPathComponent, turn, studio)
                    try await protect(folder + "/" + path, turn, studio)
                }
            }
            review = try await studio.client.call(
                "file_prepare", change.request(folder: folder, task: turn.task), as: Review.self)
        } else {
            review = try await studio.client.call(
                "undo_prepare", TaskPath(folder: folder, taskId: turn.task), as: Review.self)
        }
        let next = Offer(
            description: review.description,
            content: turn.change?.operation.needsText == true ? turn.change?.text : nil,
            undo: turn.undo, review: review, client: studio.client,
            expires: min(turn.deadline, ContinuousClock.now.advanced(by: .seconds(85))))
        do { try await revalidate(grant, turn, studio) } catch {
            next.decline()
            throw error
        }
        offer = next
        expire(next.expires, in: studio)
    }

    /// Only a press on the still-visible, exact review can enter this path.
    func confirm(_ id: UUID, studio: Studio) async throws {
        guard let turn = pending, let grant, let offer, offer.id == id,
            !busy, studio.canDispatch
        else { throw UserIssue("The file review changed.") }
        try await perform(turn, studio) {
            try await self.revalidate(grant, turn, studio)
            guard studio.canDispatch, self.offer?.id == id, .now < offer.expires else {
                throw UserIssue("The file review expired.")
            }
            self.offer = nil
            self.expiry?.cancel()
            do {
                let result = try await studio.client.call(
                    offer.method, Reviewed(nonce: offer.review.nonce, allow: true), as: Committed.self,
                    timeout: .seconds(60))
                guard result.taskId == turn.task else {
                    throw UserIssue("Check the folder and recovery history.")
                }
            } catch {
                if (try? self.check(turn, studio)) != nil {
                    studio.live.record(
                        .file(turn.change?.operation, confirmed: false),
                        session: turn.scope.liveID, receipt: turn.id)
                }
                throw error
            }
            try self.check(turn, studio)
            studio.live.record(
                .file(turn.change?.operation, confirmed: true),
                session: turn.scope.liveID, receipt: turn.id)
            self.last = turn.undo ? nil : turn.task
            self.status = turn.undo ? "Undo verified." : "File change verified."
            self.pending = nil
            if turn.scope.draft == studio.draft { studio.draft = "" }
            if turn.undo && !grant.reusable {
                self.grant = nil
            } else {
                self.expire(grant.deadline, in: studio)
            }
        }
    }

    private func perform(_ turn: Turn, _ studio: Studio, work: () async throws -> Void) async throws {
        busy = true
        defer {
            if pending == nil || pending?.id == turn.id { busy = false }
            studio.present(.resizeCommand)
        }
        do {
            try check(turn, studio)
            try await work()
        } catch {
            guard pending?.id == turn.id else { throw CancellationError() }
            cancel()
            throw error as? UserIssue
                ?? UserIssue("Couldn’t verify the change. Check the folder, names and recovery history.")
        }
    }
}
