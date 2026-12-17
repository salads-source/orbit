#if DEBUG && ORBIT_OFFICE_TRIAL
    import Foundation
    import OrbitCore
    import OrbitIPC
    import OrbitKeychain
    @testable import OrbitUI

    /// One isolated, text-only rehearsal. A real credential can only come from
    /// the opt-in check's validated provider. This driver never uses Keychain.
    @MainActor public enum OfficeTrial {
        public struct Result: Sendable {
            public let passed: Bool
            public let staleRejected: Bool
            public let calls: Int
            public let tokens: Int
            public let costUSD: Double
            public let seconds: Double
        }

        private actor SessionKey: CredentialStore {
            private var approved: (String, String)?
            func install(_ key: String, account: String) { approved = (account, key) }
            func clear() { approved = nil }
            func get(_ account: String) throws -> String? {
                guard let approved, approved.0 == account else { throw CancellationError() }
                return approved.1
            }
            func save(_ key: String, account: String) throws { throw CancellationError() }
            func remove(account: String?) throws { throw CancellationError() }
        }

        public static func run(
            live: Bool, provider: @MainActor (String) async throws -> Provider,
            validate: @escaping @MainActor (String) throws -> Void
        ) async throws -> Result {
            let run = Session(live: live, validate: validate)
            do {
                let result = try await run.start(provider)
                await run.close()
                return result
            } catch {
                let report = run.report(error)
                await run.close()
                throw UserIssue(report)
            }
        }

        /// Same approval path, with a disposable engine launcher and a
        /// Responses-format transport. This method accepts no credential.
        public static func rehearse() async throws -> Result {
            let run = Session(live: true, simulated: true, validate: { _ in })
            do {
                let result = try await run.start { _ in simulatedProfile() }
                let path = run.engine.appending(path: "mock-wire")
                let receipts = try String(contentsOf: path, encoding: .ascii).split(separator: "\n")
                guard receipts == ["draft"], receipts.count == result.calls
                else { throw UserIssue("Unexpected simulated model invocation sequence.") }
                print(
                    "OfficeDay synthetic transport \(receipts), calls=\(result.calls), tokens=\(result.tokens), cost=\(result.costUSD)"
                )
                await run.close()
                return result
            } catch {
                let wire = try? String(
                    contentsOf: run.engine.appending(path: "mock-wire"), encoding: .ascii)
                print(
                    "OfficeDay simulation stopped at \(run.stage) after \(wire?.split(separator: "\n") ?? []): \(error)"
                )
                await run.close()
                throw error
            }
        }

        static func simulatedProfile() -> Provider {
            var profile = Provider(
                kind: .openai, model: "gpt-6-luna",
                apiKey: "orbit-offline-rehearsal", allowRemote: true, stream: true)
            var options = VendorOptionsPayload(kind: .openai)
            options.effort = "medium"
            profile.options = options
            profile.inputUsdPerMillion = 0.125
            profile.outputUsdPerMillion = 0.5
            profile.maxRequestBytes = 16_384
            return profile
        }

        /// The two independent trials share safety checks, never data or permissions.
        @MainActor final class Session {
            let live: Bool
            let simulated: Bool
            let validate: @MainActor (String) throws -> Void
            let root: URL = {
                let letters = Array("abcdefghijklmnop")
                let token = UUID().uuidString.compactMap { $0.hexDigitValue.map { letters[$0] } }
                return URL(filePath: "/private/tmp/orbit-office-" + String(token))
            }()
            let server = Process()
            private let store = SessionKey()
            let started = ContinuousClock.now
            // At most one reviewed 16 KiB request with up to 4,096 generated
            // tokens. Reserve 8,192 extra input tokens for provider overhead.
            let cap = 0.00512
            let tokenLimit = 24_576
            let engine: URL
            let file: URL
            let studio: Studio
            var project: URL { EngineConfiguration.local(testDirectory: root).projectRoot }
            var stage = "startup"
            var day = OfficeDay()
            var site = ""
            var origin = ""
            var approvedResponse = false
            var staleRejected = false
            var verifiedRead = false

            init(
                live: Bool, simulated: Bool = false,
                validate: @escaping @MainActor (String) throws -> Void
            ) {
                self.live = live
                self.simulated = simulated
                self.validate = validate
                self.engine = root.appending(path: "Engine")
                self.file = root.appending(path: "Workshop").appending(path: OfficeDay.filename)
                self.studio = Studio(testDirectory: engine, credentials: CredentialSession(store: store))
            }

            /// No source text, provider strings, filenames or user-controlled
            /// destinations in trial logs, including for provider failures.
            func report(_ error: Error) -> String {
                let review = studio.inquiry
                let phase = review.map { String(describing: $0.phase) } ?? "none"
                let message = (error as? UserIssue)?.message.lowercased() ?? ""
                let reason: String
                if error is CancellationError {
                    reason = "cancelled"
                } else if message.contains("timed out") {
                    reason = "timeout"
                } else if message.contains("valid suggestion") {
                    reason = "provider_format"
                } else if message.contains("credential") {
                    reason = "auth"
                } else if message.contains("limit") || message.contains("budget") {
                    reason = "budget"
                } else if message.contains("permission") || message.contains("filtered") {
                    reason = "policy"
                } else if message.contains("provider") {
                    reason = "provider"
                } else if message.contains("changed") {
                    reason = "stale"
                } else if review?.error != nil {
                    reason = "review"
                } else {
                    reason = "precondition"
                }
                return "Office trial stopped during \(stage). reason=\(reason) phase=\(phase) "
                    + "stale_rejected=\(staleRejected) local_read=\(verifiedRead) "
                    + "response_approved=\(approvedResponse) known_calls=\(review?.spentCalls ?? 0) "
                    + "known_tokens=\(review?.spentTokens ?? 0)"
            }

            func close() async {
                studio.live.stop(studio)
                studio.closeInquiry()
                studio.credentials.lock()
                await store.clear()
                await studio.shutdown()
                if server.isRunning { server.terminate() }
                for _ in 0..<100 where server.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                if !server.isRunning { try? FileManager.default.removeItem(at: root) }
            }

            func createDirectories() throws {
                let files = FileManager.default
                for directory in [root, engine, file.deletingLastPathComponent()] {
                    try files.createDirectory(
                        at: directory, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
            }

            func prepareNotice() async throws {
                let files = FileManager.default
                try day.roster.write(to: file, atomically: true, encoding: .utf8)
                let helper = studio.config.projectRoot.appending(
                    path: "engine/tests/desktop_practice.py")
                server.executableURL = studio.config.python
                server.arguments = [
                    "-I", "-B", "-c",
                    """
                    import runpy, sys
                    from pathlib import Path
                    runpy.run_path(sys.argv[1])["serve"](Path(sys.argv[2]), "office", sys.argv[3].encode(), ())
                    """,
                    helper.path, root.path, day.notice,
                ]
                server.environment = ["LANG": "C"]
                try server.run()
                let ready = root.appending(path: "ready")
                for _ in 0..<200 where server.isRunning && !files.fileExists(atPath: ready.path) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let url = try String(contentsOf: ready, encoding: .ascii)
                guard server.isRunning, let host = Studio.webOrigin(url),
                    host.hasPrefix("http://127.0.0.1:"), url.hasPrefix(host + "/")
                else { throw UserIssue("Expected a private loopback notice.") }
                origin = host
                site = url
            }

            func configure(_ provider: Provider) async throws {
                guard live, provider.kind == .openai, provider.allowRemote,
                    (provider.apiKey == "orbit-offline-rehearsal") == simulated,
                    provider.model == "gpt-6-luna", !provider.vision, provider.structured,
                    provider.maxRequestBytes == 16_384, provider.options?.effort == "medium",
                    provider.inputUsdPerMillion == 0.125, provider.outputUsdPerMillion == 0.5,
                    (provider.endpoint ?? "https://api.openai.com/v1") == "https://api.openai.com/v1",
                    let key = provider.apiKey, !key.isEmpty
                else { throw CancellationError() }
                var profile = Profile()
                profile.model = provider.model ?? ""
                profile.endpoint = provider.endpoint ?? ""
                profile.approvedEndpoint = profile.destination(.openai)
                profile.stream = provider.stream
                profile.structured = provider.structured
                profile.options = provider.options
                profile.inputUsdPerMillion = provider.inputUsdPerMillion
                profile.outputUsdPerMillion = provider.outputUsdPerMillion
                let configured = try profile.prepared(.openai, localOnly: false)
                guard configured.maxRequestBytes == 16_384 else { throw CancellationError() }
                try validate(origin)
                await store.install(key, account: profile.account(.openai))
                studio.preferences.localOnly = false
                studio.preferences.provider = .openai
                studio.preferences.profiles = [.openai: profile]
                studio.preferences.maxCostUsd = cap
            }

            func launch(
                privateDesktop: Bool = false, _ provider: @MainActor (String) async throws -> Provider
            ) async throws {
                guard !privateDesktop || (live && origin.isEmpty && studio.isTesting) else {
                    throw CancellationError()
                }
                if simulated {
                    let config = studio.config
                    let helper = config.projectRoot.appending(path: "engine/tests/office_notice.py")
                    try FileManager.default.createSymbolicLink(
                        at: engine.appending(path: "launch.py"), withDestinationURL: helper)
                    try FileManager.default.createSymbolicLink(
                        at: engine.appending(path: ".venv"),
                        withDestinationURL: config.engineDirectory.appending(path: ".venv"))
                    studio.config = .init(
                        python: engine.appending(path: ".venv/bin/python"),
                        data: config.data, socketPath: config.socketPath)
                }
                studio.preferences.onboarded = true
                studio.preferences.provider = .apple
                studio.preferences.localOnly = true
                studio.preferences.readOnly = !privateDesktop
                studio.preferences.headless = true
                studio.preferences.openSitesInChrome = false
                studio.preferences.sites = origin.isEmpty ? [] : [origin]
                studio.preferences.excludedApps = ["com.apple.mail"]
                studio.preferences.shareImage = false
                studio.preferences.maxSteps = 6
                studio.preferences.maxRetries = 0
                studio.preferences.maxTokens = tokenLimit
                studio.preferences.ttlMinutes = 3
                studio.preferences.decision = nil
                studio.environment.installed = { _ in throw UserIssue("No local apps in this study.") }
                studio.environment.foreground = { throw UserIssue("No foreground inspection.") }
                if live {
                    try await configure(provider(origin))
                } else if let reason = OnDeviceModel.unavailable {
                    throw UserIssue(reason)
                }
                await studio.connect()
                if simulated {
                    let marker = engine.appending(path: "mock-wire")
                    guard try String(contentsOf: marker, encoding: .ascii).isEmpty else {
                        throw UserIssue("The offline-only transport did not start.")
                    }
                }
                guard studio.connection == .online, studio.snapshot.tasks.isEmpty else {
                    throw CancellationError()
                }
                studio.newAgent()
                studio.live.start(studio, listen: false, window: false, lookup: false)
            }

            func start(_ provider: @MainActor (String) async throws -> Provider) async throws -> Result {
                try createDirectories()
                try await prepareNotice()
                try await launch(provider)
                try await rejectStaleFile()
                let review = try await requestDraft()
                stage = "verify local effects"
                let witness = try String(contentsOf: root.appending(path: "events"), encoding: .ascii)
                guard staleRejected, verifiedRead, witness.isEmpty, studio.snapshot.tasks.count == 1,
                    studio.snapshot.tasks.allSatisfy({ $0.target == "web" && $0.state == .completed }),
                    try String(contentsOf: file, encoding: .utf8) == day.roster,
                    review.reviewedBody == nil, studio.mailBlock != nil, studio.inquiry === review
                else { throw UserIssue("Unexpected destination or change to the fixture.") }
                let passed = day.grade(review.body)
                print(
                    "ORBIT_OFFICE route=local stale_rejected=\(staleRejected) local_read=\(verifiedRead) "
                        + "response_approved=\(approvedResponse) grade=\(day.gradeReason(review.body))")
                return try result(review, passed: passed)
            }

            func result(_ review: LocalInquiry, passed: Bool) throws -> Result {
                stage = "accounting"
                let calls = review.spentCalls
                let tokens = tokenLimit - review.budget.limits.maxTokens
                let cost = cap - (review.budget.limits.maxCostUsd ?? cap)
                guard calls == 1, tokens == review.spentTokens, tokens > 0, tokens <= tokenLimit,
                    cost.isFinite,
                    !live || (cost > 0 && cost <= cap && approvedResponse)
                else {
                    throw UserIssue("Incomplete model accounting.")
                }
                let time = started.duration(to: .now).components
                return Result(
                    passed: passed, staleRejected: staleRejected, calls: calls, tokens: tokens,
                    costUSD: cost, seconds: Double(time.seconds) + Double(time.attoseconds) / 1e18)
            }

            func check() throws {
                try Task.checkCancellation()
                if live { try validate(origin) }
                guard studio.live.active, studio.mailBlock != nil, studio.isTesting,
                    studio.connection == .online, !studio.emergency, !studio.snapshot.stopped,
                    studio.preferences.provider == (live ? .openai : .apple),
                    studio.preferences.decision == nil, !studio.preferences.shareImage,
                    studio.preferences.readOnly,
                    studio.preferences.sites == (origin.isEmpty ? [] : [origin]),
                    studio.snapshot.tasks.count <= (origin.isEmpty ? 0 : 1),
                    !studio.snapshot.tasks.contains(where: {
                        $0.confirmation != nil || $0.target != "web"
                    })
                else { throw UserIssue("Unexpected state or request for action.") }
            }

            func wait(
                _ label: String, allowFileError: Bool = false, until ready: () -> Bool
            ) async throws {
                stage = label
                for _ in 0..<480 {
                    try check()
                    if let problem = studio.problem { throw UserIssue(problem) }
                    if let error = studio.inquiry?.error, !allowFileError { throw UserIssue(error) }
                    if let reason = studio.destinations?.reason { throw UserIssue(reason) }
                    guard studio.pendingRemote == nil, !studio.confirmRemote else {
                        throw UserIssue(
                            "Read these sources locally with no additional model request.")
                    }
                    if ready() { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                throw UserIssue("Timed out.")
            }

            /// No inference is needed for an explicit, folder-only search.
            /// Exercise stale evidence handling before any paid provider approval.
            func rejectStaleFile() async throws {
                stage = "initial roster selection"
                studio.draft = "Find my workshop roster file and draft a reminder message."
                studio.submit()
                try await wait(stage) { studio.inquiry?.busy == false }
                guard let pick = studio.inquiry, pick.phase == .filters, pick.spentCalls == 0,
                    pick.proposal?.compose == true, pick.proposal?.command == nil
                else {
                    throw UserIssue("No deterministic folder review.")
                }
                try await selectFile(pick)
                let original = day.expected
                day.changeAssignment()
                try day.roster.write(to: file, atomically: true, encoding: .utf8)
                studio.prepareResponse(pick)
                try await wait("reject stale file", allowFileError: true) { !pick.busy }
                guard pick.error?.localizedCaseInsensitiveContains("changed") == true,
                    pick.pending == nil, pick.body.isEmpty, pick.reviewedBody == nil,
                    pick.phase == .excerpt, pick.spentCalls == 0, original != day.expected
                else {
                    throw UserIssue("Stale evidence was not rejected before writing.")
                }
                staleRejected = true
                if !live { print("OfficeDay stale edit refused, zero model calls") }
                studio.closeInquiry()
                studio.draft = ""
            }

            func selectFile(_ review: LocalInquiry) async throws {
                guard review.phase == .filters, review.folder == nil else {
                    throw UserIssue("No folder review.")
                }
                studio.searchFolder(file.deletingLastPathComponent(), review: review)
                try await wait("find roster") { !review.busy }
                guard
                    let match = review.results?.matches.first(where: {
                        $0.relative == OfficeDay.filename
                    })
                else {
                    throw UserIssue("The roster did not match the filename filter.")
                }
                studio.inspectMatch(match, in: review, read: true)
                try await wait("review roster") { !review.busy }
                guard review.phase == .excerpt, review.selection == match,
                    review.evidence?.excerpt == day.roster
                else {
                    throw UserIssue("Roster preview omitted required facts.")
                }
            }

            func approveDraft(_ review: LocalInquiry) async throws {
                guard live else { return }
                stage = "verify draft disclosure"
                guard !approvedResponse, review.spentCalls == 0, review.spentTokens == 0,
                    review.extraFiles.isEmpty, let offer = review.pending,
                    offer.operation == .draft, offer.remote, offer.otherStamps.isEmpty,
                    offer.provider == .openai, offer.destination == "https://api.openai.com/v1",
                    offer.profile == studio.preferences.profiles[.openai], !offer.profile.vision,
                    offer.labels == ["PUBLIC"], !offer.requestOnly, offer.aliases.isEmpty,
                    offer.selectedSources == review.included, offer.selectedSources.count == 1,
                    offer.fileStamp != nil, offer.fileStamp == review.selection?.stamp
                else { throw UserIssue("Unexpected draft permission.") }
                let request = RoutingText(day.command(site))
                try request.requireSafe()
                let protected = try await studio.protectText(request.masked)
                guard request.addresses.count == 1, request.addresses.values.first == site,
                    offer.instruction == protected.text, !offer.instruction.contains("127.0.0.1"),
                    let selected = try studio.selectedEvidence(review), !selected.truncated
                else { throw UserIssue("Request mismatch.") }
                let content = RoutingText(selected.excerpt, purpose: .evidence)
                try content.requireSafe()
                let filtered = try await studio.protectText(content.masked)
                guard offer.evidence == filtered.text, !offer.evidence.isEmpty
                else { throw UserIssue("Unexpected filtered evidence.") }
                try check()
                approvedResponse = true
                studio.approveSuggestion(review, id: offer.id)
                try await wait("draft generation") { !review.busy }
            }

            func requestDraft() async throws -> LocalInquiry {
                stage = "plan"
                studio.draft = day.command(site)
                studio.submit()
                try await wait(stage) { studio.inquiry?.busy == false }
                guard let plan = studio.inquiry, studio.snapshot.tasks.isEmpty else {
                    throw CancellationError()
                }
                stage = "validate local plan"
                guard plan.phase == .filters, plan.pending == nil, plan.spentCalls == 0,
                    let proposal = plan.proposal, proposal.search != nil, proposal.compose,
                    proposal.beforeSearch == nil, !proposal.answer
                else { throw UserIssue("No mixed file, website and draft proposal.") }
                let steps = proposal.command?.steps ?? []
                guard steps.count == 1, case .website(let dest, let instruction) = steps[0].destination,
                    dest == site, instruction == "Read the visible text"
                else {
                    throw UserIssue(
                        "The only permitted destination is a local read of the named notice.")
                }
                try await selectFile(plan)
                plan.phase = .outline
                try check()
                studio.runOutline(plan)
                try await wait("read notice") {
                    studio.inquiry?.phase == .excerpt && studio.inquiry?.busy == false
                }
                stage = "verify local read"
                guard let review = studio.inquiry, !review.answering, review.sources.count == 1,
                    let reference = review.sources.first, review.included.isEmpty,
                    let page = studio.reviewedResult(reference),
                    page.preview?["origin"]?.string == origin, page.target == "web",
                    review.evidence?.excerpt == day.roster,
                    review.selection?.relative == OfficeDay.filename,
                    page.isLocalExcerpt, !page.partialExcerpt,
                    page.metrics["combined_model_calls"]?.double == 0,
                    page.metrics["missing_usage"]?.double == 0
                else { throw UserIssue("The website and file evidence weren’t independently verified.") }
                verifiedRead = true
                review.included.insert(reference.id)
                guard let selected = try studio.selectedEvidence(review), !selected.truncated,
                    selected.excerpt.contains(day.roster), selected.excerpt.contains(page.summary)
                else { throw UserIssue("The review omitted an approved source.") }
                guard review.spentCalls == 0, review.spentTokens == 0, review.pending == nil,
                    review.extraFiles.isEmpty
                else {
                    throw UserIssue("The local plan must not require any inference.")
                }
                studio.prepareResponse(review)
                try await wait("prepare draft") { !review.busy }
                try await approveDraft(review)
                stage = "validate response"
                guard review.phase == .draft, review.spentCalls == 1,
                    day.expected.dropFirst().allSatisfy({
                        page.summary.localizedCaseInsensitiveContains($0)
                    })
                else {
                    throw UserIssue("No fresh draft or required supporting facts.")
                }
                return review
            }
        }
    }
#endif
