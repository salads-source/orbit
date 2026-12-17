import AppKit
import OrbitCore

extension Studio {
    func chooseSearchFolder(_ review: LocalInquiry) {
        guard !isTesting, review.current(self), !review.busy, mode != .dryRun else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.message = "Search filenames in this folder and its subfolders for this request only."
        panel.prompt = "Search here"
        panel.begin { [weak self, weak review] response in
            guard let self, let review, review.current(self), response == .OK,
                let url = panel.url, url.isFileURL
            else { return }
            self.searchFolder(url, review: review)
        }
    }

    func searchFolder(_ folder: URL, review: LocalInquiry) {
        guard mode != .dryRun, review.current(self), folder.isFileURL,
            review.proposal?.search != nil, !review.busy
        else { return }
        review.discardResults()
        review.folder = folder.standardizedFileURL
        performLocal(review) { [self] in
            let filter = try review.filters()
            try review.budget.consumeLocalStep()
            let input = FileSearch(
                folder: folder.standardizedFileURL.path, query: filter.words,
                extensions: filter.extensions, order: filter.order, policy: textPolicy("files"))
            let result = try await client.call("search_files", input, as: FileResults.self)
            guard review.current(self), !Task.isCancelled else { return }
            review.results = result
            review.phase = .matches
        }
    }

    func fileDetails(_ match: FileMatch, in review: LocalInquiry, read: Bool) async throws
        -> FilteredExcerpt
    {
        guard review.current(self), let folder = review.folder,
            review.results?.matches.contains(match) == true
                || (review.results == nil && read
                    && (review.selection == match
                        || review.extraFiles.contains { $0.match == match })),
            !read || match.canPreview,
            mode != .dryRun
        else { throw UserIssue("Choose a current result.") }
        return try await inspectReference(folder: folder, match: match, read: read, in: review)
    }

    func inspectReference(folder: URL, match: FileMatch, read: Bool, in review: LocalInquiry)
        async throws -> FilteredExcerpt
    {
        guard review.current(self), mode != .dryRun, review.folder == folder, !read || match.canPreview
        else {
            throw UserIssue("Review this folder again.")
        }
        let request = FileCheck(
            folder: folder.path, relative: match.relative, stamp: match.stamp,
            excerpt: read, policy: textPolicy("files"))
        let result = try await client.call("inspect_file", request, as: FilteredExcerpt.self)
        guard review.current(self), !Task.isCancelled, review.folder == folder else {
            throw CancellationError()
        }
        return result
    }

    func includeFile(_ match: FileMatch, in review: LocalInquiry) {
        guard review.phase == .excerpt, review.availableFiles.contains(match), !review.unusable,
            review.pending == nil, let primary = review.selection
        else { return }
        performLocal(review) { [self] in
            try review.budget.consumeLocalStep()
            let detail = try await fileDetails(match, in: review, read: true)
            guard review.phase == .excerpt, review.selection == primary,
                review.availableFiles.contains(match), review.pending == nil
            else { throw CancellationError() }
            review.dataLabels.formUnion(detail.labels)
            review.extraFiles.append(ReviewedFile(match: match, detail: detail))
        }
    }

    var canRevealMatch: Bool {
        !preferences.excludedApps.contains("com.apple.finder")
            && (mode == .background || mode == .companion)
            && !preferences.readOnly
            && !snapshot.tasks.contains(where: {
                !$0.state.isTerminal
                    && ($0.target == "native:com.apple.finder" || $0.target.hasPrefix("display:"))
            })
    }

    func inspectMatch(_ match: FileMatch, in review: LocalInquiry, read: Bool) {
        performLocal(review) { [self] in
            try review.budget.consumeLocalStep()
            let detail = try await fileDetails(match, in: review, read: read)
            if read {
                review.extraFiles.removeAll()
                review.selection = match
                review.evidence = detail
                review.dataLabels.formUnion(detail.labels)
                review.phase = .excerpt
            } else {
                guard let folder = review.folder, canRevealMatch else {
                    throw UserIssue("Check Finder access and use a writable mode to reveal a file.")
                }
                // Only select an item. Never open a file, a handler or a script.
                guard !isTesting else { return }
                NSWorkspace.shared.activateFileViewerSelecting([
                    folder.appendingPathComponent(match.relative)
                ])
            }
        }
    }

    func validateEvidence(_ review: LocalInquiry) async throws {
        let selected = review.extraFiles
        if let match = review.selection {
            guard try await fileDetails(match, in: review, read: true) == review.evidence else {
                throw UserIssue("The file changed. Search again and review a fresh excerpt.")
            }
        }
        for file in selected {
            guard try await fileDetails(file.match, in: review, read: true) == file.detail else {
                throw UserIssue("A selected file changed. Review the sources again.")
            }
        }
        guard review.extraFiles == selected else { throw UserIssue("The chosen files changed.") }
        _ = try selectedEvidence(review)
    }
}
