import AppKit
import ApplicationServices
import Observation
import OrbitCore

/// A user-selected folder can outlive a single request only during the
/// granting Live session. Neither the grant nor the file list is encoded.
@MainActor @Observable final class DocumentOpening {
    private struct Grant {
        let folder: DocumentFolder
        let application: DocumentOpeningRequest.Application
        let session: UUID?
        let authority: ContinuationAuthority
        let patterns: String
        let cancellation: UUID
        let expires: ContinuousClock.Instant
        let reuse: Bool

        func valid(_ scope: CommandScope) -> Bool {
            session == scope.liveID && scope.liveID != nil && ContinuousClock.now < expires
                && authority == ContinuationAuthority(scope) && patterns == scope.patterns
                && cancellation == scope.generation
        }
    }

    private struct Turn {
        let id = UUID()
        let request: DocumentOpeningRequest
        let scope: CommandScope
        let expires: ContinuousClock.Instant
    }

    private var pending: Turn?
    private var grant: Grant?
    private(set) var application: DocumentOpeningRequest.Application = .preview
    private(set) var matches: [FileMatch]?
    private(set) var suggestions: [FileMatch] = []
    private(set) var partial = false
    private(set) var busy = false
    private(set) var status: String?
    var reuse = false
    var folder: URL? { grant?.folder.url }
    var needsReview: Bool { busy || pending != nil }
    var visible: Bool { needsReview || grant != nil || status != nil }
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var picker: NSOpenPanel?
    #if DEBUG
        /// Used only by synthetic tests. A test Studio has no default dispatch capability.
        @ObservationIgnored var testDelivery: ((DocumentOpeningFile, CommandApp) async throws -> Bool)?
    #endif

    func cancel(clearingDraftIn studio: Studio? = nil) {
        let original = pending?.scope.draft
        pending = nil
        work?.cancel()
        work = nil
        expiry?.cancel()
        expiry = nil
        grant = nil
        matches = nil
        suggestions.removeAll()
        busy = false
        partial = false
        reuse = false
        status = nil
        picker?.cancel(nil)
        picker = nil
        if let studio, original == studio.draft { studio.draft = "" }
    }

    func dismiss(_ studio: Studio) {
        cancel(clearingDraftIn: studio)
        studio.present(.resizeCommand)
    }

    private func check(_ turn: Turn, _ studio: Studio) throws {
        try Task.checkCancellation()
        guard pending?.id == turn.id, turn.request.application == application,
            turn.scope == CommandScope(studio, route: turn.scope.route), studio.live.active,
            ContinuousClock.now < turn.expires, studio.connection == .online, !studio.emergency,
            !studio.snapshot.stopped, !studio.damagedPreferences, studio.target == "automatic",
            studio.mode == .background, studio.followup == nil, studio.orderedRun == nil,
            studio.pendingRemote == nil, !studio.confirmRemote, studio.inquiry == nil,
            !studio.liveFiles.needsReview, !studio.music.needsReview, !studio.localAudio.needsReview,
            !studio.preferences.readOnly, !studio.pickingDisplays, studio.arrows.turn == nil,
            studio.verifyText.isEmpty, !studio.credentials.changing
        else {
            throw UserIssue("This request changed or expired. Use writable Background mode in Live.")
        }
        let bundle = application.bundle
        guard !studio.preferences.excludedApps.contains(bundle),
            !studio.preferences.masks.contains(where: { key, mask in
                (key == "files" || key == "native:" + bundle || key.hasPrefix("display:"))
                    && mask.count > 0 && mask.enabled
            }),
            !studio.snapshot.tasks.contains(where: {
                !$0.state.isTerminal
                    && ($0.target == "native:" + bundle || $0.target.hasPrefix("display:"))
            })
        else {
            throw UserIssue(
                "Check \(application.rawValue) access, masks and active display tasks before opening.")
        }
        if let grant, !grant.valid(turn.scope) || grant.application != application {
            throw DocumentFolder.stale
        }
    }

    private func expire(at deadline: ContinuousClock.Instant, studio: Studio) {
        expiry?.cancel()
        expiry = Task { [weak self, weak studio] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.cancel(clearingDraftIn: studio)
            studio?.notify("Document access expired. Choose the folder again.")
        }
    }

    func handle(_ text: String, studio: Studio) async throws -> Bool {
        guard !needsReview else { throw UserIssue("Finish the document review first.") }
        status = nil
        let request = try DocumentOpeningRequest.parse(text)
        if request != nil {
            if request?.application == .reader, studio.reader.visible {
                throw UserIssue(
                    "Close the current PDF before opening another. Save any highlights first.")
            }
            try studio.live.selectDocument(in: studio)
        }
        let destination = request?.application ?? application
        // Opening a folder picker may activate Orbit. This authorization
        // names a system app, so the current foreground has no role in it.
        let route = ResolvedCommand(
            target: "native:" + destination.bundle, title: destination.rawValue,
            mode: .background, goal: "Open document")
        let scope = CommandScope(studio, route: route)
        if let grant, !grant.valid(scope) || grant.application != destination { cancel() }
        guard let request else { return false }
        application = destination
        let deadline = grant?.expires ?? SequenceBudget(studio.preferences).deadline
        let turn = Turn(request: request, scope: scope, expires: deadline)
        pending = turn
        busy = true
        defer { if pending?.id == turn.id { busy = false } }
        do {
            try check(turn, studio)
            let words = request.search.words
            if !words.isEmpty, try await !permitted(words, studio) {
                throw UserIssue("This document name was withheld by your privacy settings.")
            }
            try check(turn, studio)
            expire(at: deadline, studio: studio)
            if let grant {
                try await search(turn, grant: grant, studio: studio)
            }
            studio.present(.resizeCommand)
            return true
        } catch {
            if pending?.id == turn.id { cancel() }
            throw safeError(error)
        }
    }

    private func permitted(_ name: String, _ studio: Studio) async throws -> Bool {
        let protected = try await studio.protectText(name)
        return protected.text == name && protected.labels == ["PUBLIC"]
    }

    private func safeError(_ error: Error) -> UserIssue {
        error as? UserIssue
            ?? UserIssue("Couldn’t validate the local selection. Choose the folder again.")
    }

    func choose(_ studio: Studio) {
        guard !studio.isTesting, !busy, picker == nil, let turn = pending else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = reuse ? "Allow for Live" : "Search here"
        panel.message =
            reuse
            ? "Search this folder and subfolders for this Live session. Open unique exact \(application.formats) names in \(application.rawValue) automatically."
            : "Search this folder and subfolders for one request. Review the file before opening it in \(application.rawValue)."
        let authorizedReuse = reuse
        picker = panel
        panel.begin { [weak self, weak studio] response in
            guard let self, let studio, self.picker === panel, self.pending?.id == turn.id else {
                return
            }
            self.picker = nil
            guard response == .OK, let url = panel.url else { return }
            self.run(studio) {
                try await self.selectFolder(url, reuse: authorizedReuse && self.reuse, studio: studio)
            }
        }
    }

    func selectFolder(_ url: URL, reuse: Bool, studio: Studio) async throws {
        guard let turn = pending, !busy else { return }
        busy = true
        defer { if pending?.id == turn.id { busy = false } }
        try check(turn, studio)
        guard url.isFileURL, try await permitted(url.path, studio) else {
            throw UserIssue("Choose a folder permitted by your privacy settings.")
        }
        try check(turn, studio)
        let folder = try await Task.detached { try DocumentFolder(url) }.value
        try check(turn, studio)
        let grant = Grant(
            folder: folder, application: turn.request.application, session: turn.scope.liveID,
            authority: ContinuationAuthority(turn.scope),
            patterns: turn.scope.patterns, cancellation: turn.scope.generation,
            expires: turn.expires, reuse: reuse)
        self.grant = grant
        matches = nil
        suggestions.removeAll()
        try await search(turn, grant: grant, studio: studio)
    }

    private func search(_ turn: Turn, grant: Grant, studio: Studio) async throws {
        let folder = grant.folder
        guard try await Task.detached(operation: { try DocumentFolder(folder.url) }).value == folder
        else { throw DocumentFolder.stale }
        try check(turn, studio)
        let filter = turn.request.search
        let request = FileSearch(
            folder: folder.url.path, query: filter.words, extensions: filter.extensions,
            order: filter.order, policy: studio.textPolicy("files"),
            suggestNames: turn.request.suggestNames ? true : nil)
        let result = try await studio.client.call("search_files", request, as: FileResults.self)
        try check(turn, studio)
        guard try await Task.detached(operation: { try DocumentFolder(folder.url) }).value == folder
        else { throw DocumentFolder.stale }
        try check(turn, studio)
        // Keep approximate names out of ordinary matches and the auto-open
        // path. Never expose them after a partial or privacy-filtered scan.
        let alternatives = result.suggestions ?? []
        guard
            alternatives.isEmpty
                || (turn.request.suggestNames && result.matches.isEmpty
                    && !result.truncated && alternatives.count <= 3)
        else { throw DocumentFolder.stale }
        let candidates = alternatives.isEmpty ? result.matches : alternatives
        var visible = [FileMatch]()
        for match in candidates.prefix(32) {
            guard let url = try? folder.file(match, for: grant.application),
                filter.extensions.contains(url.pathExtension.lowercased())
            else { continue }
            var allowed = try await permitted(match.relative, studio)
            try check(turn, studio)
            if !turn.scope.patterns.isEmpty && allowed {
                // Anchored custom patterns may match a basename or a whole
                // selected path even when they miss the relative spelling.
                if url.lastPathComponent != match.relative {
                    allowed = try await permitted(url.lastPathComponent, studio)
                    try check(turn, studio)
                }
                if allowed {
                    allowed = try await permitted(url.path, studio)
                    try check(turn, studio)
                }
            }
            if allowed { visible.append(match) }
        }
        try check(turn, studio)
        partial = result.truncated || visible.count != candidates.count
        if !alternatives.isEmpty {
            matches = []
            suggestions = partial ? [] : visible
            return
        }
        suggestions.removeAll()
        matches = visible
        if grant.reuse && !partial {
            let exact = visible.filter { turn.request.matchesExactly($0.relative) }
            if exact.count == 1, let match = exact.first {
                try await dispatch(match, turn: turn, grant: grant, studio: studio)
            }
        }
    }

    private func run(_ studio: Studio, action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, let id = pending?.id else { return }
        work = Task { [weak self, weak studio] in
            guard let self, let studio, pending?.id == id else { return }
            defer {
                if self.pending == nil || self.pending?.id == id { self.work = nil }
                studio.present(.resizeCommand)
            }
            do { try await action() } catch {
                guard self.pending?.id == id else { return }
                self.cancel()
                studio.problem = self.safeError(error).message
            }
        }
    }

    func open(_ match: FileMatch, studio: Studio) {
        run(studio) { try await self.openReviewed(match, studio: studio) }
    }

    func openReviewed(_ match: FileMatch, studio: Studio) async throws {
        guard !busy, let turn = pending, let grant else { throw DocumentFolder.stale }
        busy = true
        defer { if pending?.id == turn.id { busy = false } }
        try await dispatch(match, turn: turn, grant: grant, studio: studio, reviewed: true)
    }

    private func dispatch(
        _ match: FileMatch, turn: Turn, grant: Grant, studio: Studio,
        reviewed: Bool = false
    ) async throws {
        try check(turn, studio)
        let destination = turn.request.application
        let approvedSuggestion =
            reviewed && !partial && matches?.isEmpty == true
            && turn.request.suggestNames && suggestions.contains(match)
        guard matches?.contains(match) == true || approvedSuggestion, grant.application == destination,
            turn.request.search.extensions.contains(
                (match.relative as NSString).pathExtension.lowercased())
        else { throw DocumentFolder.stale }
        let request = FileCheck(
            folder: grant.folder.url.path, relative: match.relative, stamp: match.stamp,
            excerpt: destination == .textEdit, policy: studio.textPolicy("files"))
        func inspect() async throws {
            let receipt = try await studio.client.call("inspect_file", request, as: FilteredExcerpt.self)
            guard !request.excerpt || receipt.labels == ["PUBLIC"] else {
                throw UserIssue("The text document contains protected information.")
            }
        }
        try await inspect()
        try check(turn, studio)
        let file = try await Task.detached {
            try DocumentOpeningFile(folder: grant.folder, match: match, application: destination)
        }.value
        try check(turn, studio)
        // The engine authenticates the path, parent identities, policy and
        // metadata again while the same file descriptor remains held.
        try await inspect()
        try check(turn, studio)
        try file.validate()
        if destination == .reader {
            let data = try await Task.detached { try file.pdfData() }.value
            let pdf: PDFSource
            do { pdf = try await PDFSource.open(data: data) } catch let error as PDFSourceError {
                throw UserIssue(error.errorDescription ?? "This PDF could not be validated.")
            }
            try check(turn, studio)
            try await inspect()
            try check(turn, studio)
            try file.validate()
            try studio.reader.open(
                pdf, data: data, file: file, receipt: request, deadline: grant.expires, studio: studio)
            finish(turn, grant: grant, studio: studio)
            status = nil
            return
        }
        let app = try await studio.environment.named(destination.rawValue)
        try studio.checkAutomaticAccess(to: app)
        guard destination.matches(app)
        else { throw UserIssue("Choose the installed Apple \(destination.rawValue) application.") }
        try check(turn, studio)
        try file.validate()
        let verified: Bool
        if studio.isTesting {
            #if DEBUG
                guard let testDelivery else { throw UserIssue("Test delivery is unavailable.") }
                verified = try await testDelivery(file, app)
            #else
                throw UserIssue("Test delivery is unavailable.")
            #endif
        } else {
            let canVerify = AXIsProcessTrusted()
            let pid: pid_t
            do { pid = try await destination.send(file, app: app) } catch {
                if (try? check(turn, studio)) != nil {
                    studio.live.record(
                        .document(destination, confirmed: false), session: turn.scope.liveID,
                        receipt: turn.id)
                }
                throw UserIssue(
                    "Couldn’t confirm the handoff. Check \(destination.rawValue) before trying again.")
            }
            verified = canVerify ? await confirm(pid, file, turn, studio) : false
        }
        guard pending?.id == turn.id else { return }
        // Dispatch may already have completed when a draft, permission or
        // selected target changes. Do not transfer this result to a new turn.
        guard (try? check(turn, studio)) != nil else {
            cancel()
            status =
                "The request changed during handoff. Check \(destination.rawValue) before trying again."
            return
        }
        studio.live.record(
            .document(destination, confirmed: verified), session: turn.scope.liveID, receipt: turn.id)
        finish(turn, grant: grant, studio: studio)
        status =
            verified
            ? "Opened in \(destination.rawValue) · Document verified"
            : "Sent to \(destination.rawValue) · Document unverified. Check the window before trying again."
    }

    private func finish(_ turn: Turn, grant: Grant, studio: Studio) {
        pending = nil
        matches = nil
        suggestions.removeAll()
        busy = false
        partial = false
        if !grant.reuse {
            self.grant = nil
            expiry?.cancel()
            expiry = nil
        }
        if studio.draft == turn.scope.draft { studio.draft = "" }
    }

    private func confirm(_ pid: pid_t, _ file: DocumentOpeningFile, _ turn: Turn, _ studio: Studio) async
        -> Bool
    {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            guard (try? check(turn, studio)) != nil,
                let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
                running.bundleIdentifier == file.application.bundle,
                running.bundleURL?.path == file.application.url.path
            else { return false }
            if await Task.detached(operation: {
                file.application.confirms(pid: pid, file: file)
            }).value {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return false }
        }
        return false
    }
}
