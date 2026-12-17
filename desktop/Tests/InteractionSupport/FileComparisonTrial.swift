#if DEBUG && ORBIT_OFFICE_TRIAL
    import Foundation
    import OrbitCore
    @testable import OrbitUI

    /// A single text-only answer, with no website, recipient or app target.
    /// The external runner supplies a separately authorized provider. The
    /// rehearsal cannot accept a credential or reach the network.
    @MainActor public enum FileComparisonTrial {
        public static func run(
            provider: @MainActor () async throws -> Provider,
            validate: @escaping @MainActor () throws -> Void
        ) async throws -> OfficeTrial.Result {
            try await exercise(
                simulated: false, maskContacts: false, provider: provider, validate: validate)
        }

        public static func rehearse(maskContacts: Bool = true) async throws -> OfficeTrial.Result {
            try await exercise(
                simulated: true, maskContacts: maskContacts,
                provider: { OfficeTrial.simulatedProfile() }, validate: {})
        }

        private static func exercise(
            simulated: Bool, maskContacts: Bool, provider: @MainActor () async throws -> Provider,
            validate: @escaping @MainActor () throws -> Void
        ) async throws -> OfficeTrial.Result {
            let session = OfficeTrial.Session(
                live: true, simulated: simulated, validate: { _ in try validate() })
            do {
                try session.createDirectories()
                try validate()
                if simulated && maskContacts {
                    // Only the disconnected rehearsal authorizes masked synthetic
                    // emails. Changing category grants would end a running session.
                    session.studio.labels = ["PUBLIC", "PERSONAL"]
                    session.studio.externalLabels = session.studio.labels
                }
                try await session.launch { _ in try await provider() }
                let result = try await compare(session, withEmail: simulated && maskContacts)
                if simulated {
                    let wire = try String(
                        contentsOf: session.engine.appending(path: "mock-wire"), encoding: .ascii)
                    guard wire == "answer\n" else { throw UserIssue("Unexpected simulated calls.") }
                }
                await session.close()
                return result
            } catch {
                let report = session.report(error)
                await session.close()
                throw UserIssue(report)
            }
        }

        private static func compare(_ session: OfficeTrial.Session, withEmail: Bool) async throws
            -> OfficeTrial.Result
        {
            let studio = session.studio
            let allowed = withEmail ? ["PERSONAL", "PUBLIC"] : ["PUBLIC"]
            guard studio.labels.sorted() == allowed, studio.externalLabels.sorted() == allowed,
                !withEmail || session.simulated
            else { throw UserIssue("Unexpected data categories.") }
            let sample = DispatchSample(withEmail: withEmail)
            let folder = session.root.appending(path: "Dispatch")
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let contacts = folder.appending(path: "Dispatch contacts.csv")
            try sample.privateRow.write(to: contacts, atomically: true, encoding: .utf8)
            for (name, value) in zip(sample.names, sample.initial) {
                try value.write(to: folder.appending(path: name), atomically: true, encoding: .utf8)
            }
            let stale = try await select(session, sample, folder)
            let changed = folder.appending(path: sample.names[2])
            try sample.tables[2].write(to: changed, atomically: true, encoding: .utf8)
            studio.prepareResponse(stale)
            try await session.wait("reject stale extra", allowFileError: true) { !stale.busy }
            guard stale.error?.localizedCaseInsensitiveContains("changed") == true,
                stale.pending == nil, stale.spentCalls == 0, stale.body.isEmpty,
                stale.phase == .excerpt, !session.approvedResponse
            else { throw UserIssue("An edited additional source was accepted.") }
            session.staleRejected = true
            studio.closeInquiry()
            studio.draft = ""
            let review = try await select(session, sample, folder)
            session.stage = "verify selected files"
            let expected = sample.filteredEvidence
            guard let selected = try studio.selectedEvidence(review), !selected.truncated,
                selected.excerpt == expected, !selected.excerpt.contains(sample.marker),
                !selected.excerpt.contains("@"), !selected.excerpt.contains(contacts.lastPathComponent),
                review.sources.isEmpty, review.included.isEmpty, review.evidence != nil
            else { throw UserIssue("File disclosure mismatch.") }
            session.verifiedRead = true
            studio.prepareResponse(review)
            try await session.wait("review comparison") { !review.busy }
            guard !session.approvedResponse, review.phase == .provider, review.spentCalls == 0,
                review.spentTokens == 0, let offer = review.pending, offer.operation == .answer,
                offer.remote, offer.labels == allowed, !offer.requestOnly, offer.aliases.isEmpty,
                offer.provider == .openai, offer.destination == "https://api.openai.com/v1",
                offer.profile == studio.preferences.profiles[.openai], !offer.profile.vision,
                offer.fileStamp == review.selection?.stamp, offer.fileStamp != nil,
                offer.otherStamps.count == 2, offer.otherStamps == review.extraFiles.map(\.id),
                offer.selectedSources.isEmpty, offer.instruction == sample.request,
                offer.evidence == expected, !offer.evidence.contains(sample.marker)
            else { throw UserIssue("Comparison exceeds the selected scope.") }
            try session.check()
            session.approvedResponse = true
            studio.approveSuggestion(review, id: offer.id)
            try await session.wait("answer generation") { !review.busy }
            session.stage = "verify result and files"
            guard review.phase == .answer, review.answerProvider == .openai, review.answering,
                review.pending == nil, !review.body.isEmpty, review.reviewedBody == nil,
                studio.inquiry === review, studio.snapshot.tasks.isEmpty,
                !review.body.contains(sample.marker), !review.body.contains("@"),
                try String(contentsOf: contacts, encoding: .utf8) == sample.privateRow
            else { throw UserIssue("No verified text-only result.") }
            for (name, value) in zip(sample.names, sample.tables) {
                guard try String(contentsOf: folder.appending(path: name), encoding: .utf8) == value
                else { throw UserIssue("Unexpected file edit.") }
            }
            let passed = sample.grade(review.body)
            print(
                "ORBIT_COMPARISON files=3 unselected=1 stale_rejected=true approved=1 passed=\(passed)")
            return try session.result(review, passed: passed)
        }

        private static func select(
            _ session: OfficeTrial.Session, _ sample: DispatchSample, _ folder: URL
        ) async throws -> LocalInquiry {
            let studio = session.studio
            studio.draft = sample.request
            studio.submit()
            try await session.wait("plan file question") { studio.inquiry?.busy == false }
            guard let review = studio.inquiry, review.phase == .filters, review.answering,
                review.proposal?.command == nil, review.proposal?.beforeSearch == nil,
                review.folder == nil, review.pending == nil, review.spentCalls == 0,
                review.words == "dispatch", review.extensions == "csv"
            else { throw UserIssue("Expected the local filename filter.") }
            studio.searchFolder(folder, review: review)
            try await session.wait("review filename matches") { !review.busy }
            guard let results = review.results, !results.truncated, results.matches.count == 4 else {
                throw UserIssue("Incomplete selection.")
            }
            for (index, name) in sample.names.enumerated() {
                guard let match = results.matches.first(where: { $0.relative == name }) else {
                    throw UserIssue("Missing file.")
                }
                if index == 0 {
                    studio.inspectMatch(match, in: review, read: true)
                } else {
                    studio.includeFile(match, in: review)
                }
                try await session.wait("select source \(index + 1)") { !review.busy }
                guard review.phase == .excerpt, review.selection?.relative == sample.names[0],
                    review.extraFiles.map(\.match.relative)
                        == Array(sample.names.dropFirst().prefix(index)),
                    review.spentCalls == 0, review.pending == nil
                else { throw UserIssue("Unexpected selection.") }
            }
            return review
        }
    }

    struct DispatchSample {
        let request =
            "Find my dispatch CSV files on this Mac, then compare the selected tables by shipment code. Which shipment has the largest shortage after subtracting both depots' combined stock from demand? Answer with only its code followed by the shortage in digits."
        let names = ["Dispatch demand.csv", "Dispatch north.csv", "Dispatch south.csv"]
        let marker = "private" + UUID().uuidString.prefix(8).lowercased()
        var privateRow: String { "Contact\n\(marker)@example.invalid" }
        let tables: [String]
        let initial: [String]
        let code: String
        let units: Int

        init(withEmail: Bool) {
            let codes = Array(
                ["JADE", "OAK", "PINE", "RUBY", "PEARL", "LIME", "SAGE", "AMBER"].shuffled().prefix(4))
            code = codes[0]
            units = Int.random(in: 10...17)
            // Neither the largest order nor comparing demand to just one
            // depot picks the right row. Only a join across all three does.
            let north = [21...30, 76...88, 8...14, 10...18].map { Int.random(in: $0) }
            let south = [22...31, 9...13, 75...89, 12...21].map { Int.random(in: $0) }
            let gaps = [units, Int.random(in: 2...7), 0, -Int.random(in: 7...15)]
            let demand = codes.indices.map { north[$0] + south[$0] + gaps[$0] }
            let privateContact = withEmail ? ",\(marker)@example.invalid" : ""
            let order = codes.indices.shuffled()
            func csv(_ name: String, _ values: [Int], _ offset: Int) -> String {
                let header = "shipment," + name + (withEmail ? ",contact" : "")
                let rows = order.indices.map { index in
                    let i = order[(index + offset) % order.count]
                    return "\(codes[i]),\(values[i])" + privateContact
                }
                return ([header] + rows).joined(separator: "\n")
            }
            tables = [
                csv("demand", demand, 0), csv("north_stock", north, 1), csv("south_stock", south, 2),
            ]
            var obsolete = south
            obsolete[0] += 22
            initial = [tables[0], tables[1], csv("south_stock", obsolete, 2)]
        }

        var filteredEvidence: String {
            tables.enumerated().map { index, table in
                "[\(index + 1)]\n"
                    + table.replacingOccurrences(of: marker + "@example.invalid", with: "[redacted]")
            }.joined(separator: "\n\n")
        }

        func grade(_ answer: String) -> Bool {
            let text = answer.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return text.range(
                of: "^\(code)(?: +| *[:,] *)\(units)[.]?$", options: .regularExpression) != nil
        }
    }
#endif
