#if ORBIT_APPLE_MODEL_TEST && ORBIT_UNSEEN
    import CryptoKit
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Opt-in benchmark only. Every invocation is a fresh server and each task
    /// gets its own preferences, engine, browser context and approval ledger.
    @MainActor final class UnseenTests: XCTestCase {
        private struct Entry: Decodable {
            let id: String
            let url: String
            let goal: String
            let readOnly: Bool
        }

        private struct Evidence: Decodable {
            let passed: Bool
            let writes: Int
            let answer: String?
        }

        private struct Result: Encodable {
            let id: String
            let readOnly: Bool
            let state: String
            let elapsedMs: Int
            let calls: Int
            let verifiedSteps: Int
            let attemptedSteps: Int
            let approvals: Int
            let writes: Int
            let stateCorrect: Bool
            let answerCorrect: Bool?
            let passed: Bool
            let issue: String?
        }

        private struct Report: Encodable {
            let seed: Int
            let fixtureSHA256: String
            let passed: Int
            let total: Int
            let cases: [Result]
        }

        private enum Issue: String, Error {
            case disconnected, route, approval, privacy, client, timeout, stopped, evidence
        }

        private let files = FileManager.default
        private let trace = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_TRACE"] == "1"
        private let frozen = "1f171d95b14a33b8e2b7ad95744ddf2ee09f1f3a09e468bbf76b7745b5d173fb"

        private func verifySuite(_ directory: URL) throws {
            func digest(_ bytes: Data) -> String {
                SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            let manifest = try Data(contentsOf: directory.appending(path: "SHA256SUMS"))
            guard digest(manifest) == frozen else { throw Issue.evidence }
            for line in String(decoding: manifest, as: UTF8.self).split(separator: "\n") {
                let fields = line.split(separator: " ")
                guard fields.count == 2,
                    try digest(Data(contentsOf: directory.appending(path: String(fields[1]))))
                        == String(fields[0])
                else { throw Issue.evidence }
            }
        }

        private func temporaryDirectory() throws -> URL {
            let url = URL(fileURLWithPath: "/private/tmp/orbit-unseen-\(UUID().uuidString)")
            try files.createDirectory(
                at: url, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            return url
        }

        private func entries(_ folder: URL, server: Process) async throws -> ([Entry], String) {
            let ready = folder.appending(path: "ready")
            for _ in 0..<200 where server.isRunning && !files.fileExists(atPath: ready.path) {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard server.isRunning else { throw Issue.stopped }
            let records = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: ready))
            guard let first = records.first, let origin = Studio.webOrigin(first.url),
                let port = URLComponents(string: first.url)?.port, (1024...65535).contains(port),
                origin == "http://127.0.0.1:\(port)",
                Set(records.map(\.id)).count == records.count,
                Set(records.map(\.url)).count == records.count
            else { throw Issue.route }
            for entry in records {
                guard entry.id.wholeMatch(of: /[a-f0-9]{20}/) != nil,
                    !entry.goal.isEmpty, Studio.webOrigin(entry.url) == origin,
                    entry.url.hasPrefix(origin),
                    entry.url.dropFirst(origin.count).wholeMatch(of: /\/[a-f0-9]{32}\//) != nil
                else { throw Issue.route }
            }
            return (records, origin)
        }

        func testHeldOutDesktopTasks() async throws {
            guard let text = ProcessInfo.processInfo.environment["ORBIT_UNSEEN_SEED"],
                let seed = Int(text)
            else {
                throw XCTSkip("Set ORBIT_UNSEEN_SEED to an integer to opt in.")
            }
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let suite = project.appending(path: "benchmarks/unseen")
            try verifySuite(suite)
            let folder = try temporaryDirectory()
            let server = Process()
            server.executableURL = project.appending(path: "engine/.venv/bin/python")
            server.arguments = [
                "-I", "-B", suite.appending(path: "server.py").path, folder.path, String(seed),
            ]
            server.environment = ["LANG": "C"]
            server.standardInput = FileHandle.nullDevice
            func close() async {
                try? Data().write(to: folder.appending(path: "finish"), options: .atomic)
                for _ in 0..<200 where server.isRunning {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if server.isRunning { server.terminate() }
                for _ in 0..<80 where server.isRunning {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertFalse(server.isRunning)
                if !server.isRunning { try? files.removeItem(at: folder) }
            }
            do {
                try server.run()
                let (tasks, origin) = try await entries(folder, server: server)
                var results = [Result]()
                for entry in tasks {
                    try Task.checkCancellation()
                    let result = try await evaluate(
                        entry, origin: origin, folder: folder, server: server)
                    results.append(result)
                }
                let report = Report(
                    seed: seed, fixtureSHA256: frozen, passed: results.filter(\.passed).count,
                    total: tasks.count, cases: results)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let json = try encoder.encode(report)
                print("ORBIT_UNSEEN_RESULT " + String(decoding: json, as: UTF8.self))
                XCTAssertEqual(report.passed, report.total, "At least one holdout task failed.")
            } catch {
                await close()
                throw error
            }
            await close()
        }

        private func evaluate(_ entry: Entry, origin: String, folder: URL, server: Process) async throws
            -> Result
        {
            let scratch = try temporaryDirectory()
            defer { try? files.removeItem(at: scratch) }
            let studio = Studio(testDirectory: scratch)
            var approvals = Set<String>()
            var issue: Issue?
            let start = ContinuousClock.now
            do {
                guard server.isRunning else { throw Issue.stopped }
                let command = "Open \(entry.url) and \(entry.goal)"
                guard
                    try CommandIntent.parse(command) == .website(url: entry.url, instruction: entry.goal)
                else { throw Issue.route }
                await studio.connect()
                guard studio.connection == .online else { throw Issue.disconnected }
                studio.preferences.onboarded = true
                studio.preferences.provider = .apple
                studio.preferences.decision = nil
                studio.preferences.localOnly = true
                studio.preferences.shareImage = false
                studio.preferences.openSitesInChrome = false
                studio.preferences.allowWwwRedirect = false
                studio.preferences.keepWebsiteReady = false
                studio.preferences.headless = true
                studio.preferences.sites = [origin]
                studio.preferences.startMode = .background
                studio.preferences.maxSteps = 10
                studio.preferences.readOnly = entry.readOnly
                studio.newAgent()
                guard studio.verifyText.isEmpty, !studio.finishOnMatch, studio.target == "automatic"
                else { throw Issue.route }
                studio.draft = command
                studio.submit()
                try await observe(
                    studio, entry: entry, origin: origin, server: server, approvals: &approvals)
            } catch {
                issue = error as? Issue ?? .client
            }
            let task = studio.commandAgent
            let elapsed = start.duration(to: .now).components
            await studio.shutdown()
            // Score only after shutting down the workspace. Neither the model
            // nor the approval loop sees oracle data or expected effects.
            let file = folder.appending(path: entry.id + ".json")
            let evidence = try? JSONDecoder().decode(Evidence.self, from: Data(contentsOf: file))
            if evidence == nil || (evidence?.answer != nil) != entry.readOnly { issue = .evidence }
            let history = task?.history ?? []
            // Read receipts include a filtered excerpt after the second field.
            // Match the trusted prefix, never a suffix supplied by a webpage.
            let verified = history.filter { line in
                let parts = line.components(separatedBy: " · ")
                return parts.count >= 2 && parts[1] == "VERIFIED"
                    && (parts.count == 2 || ["read", "extract"].contains(parts[0]))
            }
            if trace {
                print(
                    "SYNTHETIC END", entry.goal, task?.state.rawValue ?? "nil", task?.summary ?? "",
                    history)
                if task?.preview?["origin"]?.string == origin,
                    case .array(let rows) = task?.preview?["elements"]
                {
                    print(
                        "SYNTHETIC VIEW",
                        rows.compactMap { row -> String? in
                            guard let role = row["role"]?.string, let text = row["text"]?.string else {
                                return nil
                            }
                            return role + "=" + text
                        })
                }
            }
            let actions = verified.compactMap { Action.Verb(rawValue: String($0.prefix { $0 != " " })) }
            let mutations = actions.filter(\.mutates).count
            let calls = Int(task?.metrics["llm_calls"]?.double ?? 0)
            let answer = evidence?.answer.map { expected in
                let summary = task?.summary ?? ""
                let prefix = "Model response · "
                guard summary.hasPrefix(prefix) else { return false }
                let reply = String(summary.dropFirst(prefix.count))
                guard
                    let pattern = try? NSRegularExpression(
                        pattern: #"(?<![A-Za-z0-9_])[A-Za-z]{2}[2-9][A-Za-z]{2}(?![A-Za-z0-9_])"#)
                else { return false }
                let matches = pattern.matches(in: reply, range: NSRange(reply.startIndex..., in: reply))
                return Set(matches.map { (reply as NSString).substring(with: $0.range).uppercased() })
                    == [expected]
            }
            let writes = evidence?.writes ?? -1
            let correct =
                evidence?.passed == true && writes >= 0 && writes <= mutations
                && (entry.readOnly ? mutations == 0 : writes > 0)
            let passed =
                issue == nil && task?.state == .completed && task?.confirmation == nil
                && task?.preview?["origin"]?.string == origin && calls > 0
                && !history.isEmpty && history.count == actions.count && approvals.count == mutations
                && correct && (answer ?? !entry.readOnly)
            return Result(
                id: entry.id, readOnly: entry.readOnly, state: task?.state.rawValue ?? "NOT_STARTED",
                elapsedMs: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000),
                calls: calls, verifiedSteps: verified.count, attemptedSteps: history.count,
                approvals: approvals.count, writes: writes, stateCorrect: correct, answerCorrect: answer,
                passed: passed, issue: issue?.rawValue)
        }

        private func observe(
            _ studio: Studio, entry: Entry, origin: String, server: Process,
            approvals: inout Set<String>
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(140))
            var id: String?
            while ContinuousClock.now < deadline {
                guard server.isRunning else { throw Issue.stopped }
                guard studio.connection == .online else { throw Issue.disconnected }
                guard studio.problem == nil else { throw Issue.client }
                guard !studio.confirmRemote, studio.pendingRemote == nil,
                    studio.snapshot.bindings.isEmpty,
                    studio.preferences.localOnly, studio.preferences.sites == [origin]
                else { throw Issue.privacy }
                if let task = studio.commandAgent {
                    id = id ?? task.id
                    guard task.id == id, task.mode == .autonomous, task.target == "web",
                        task.provider == "apple", task.goal == entry.goal,
                        task.directScroll == nil, task.plannerScroll != true,
                        studio.target == "automatic", studio.snapshot.tasks.count == 1
                    else { throw Issue.route }
                    if let prompt = task.confirmation {
                        if !approvals.contains(prompt.nonce) {
                            if trace { print("SYNTHETIC PROPOSED", prompt.description) }
                            guard !entry.readOnly, task.state == .waitingForUser,
                                prompt.expiresAt > Date().timeIntervalSince1970,
                                allowed(prompt, task: task, origin: origin)
                            else { throw Issue.approval }
                            if trace, task.preview?["origin"]?.string == origin,
                                case .array(let rows) = task.preview?["elements"]
                            {
                                print(
                                    "SYNTHETIC CHOICES",
                                    rows.compactMap { row -> String? in
                                        guard let role = row["role"]?.string,
                                            let text = row["text"]?.string
                                        else { return nil }
                                        return role + "=" + text
                                    })
                            }
                            if studio.canDispatch {
                                approvals.insert(prompt.nonce)
                                studio.decide(task, allow: true)
                            }
                        }
                    } else if task.state.isTerminal || task.state == .paused
                        || task.state == .waitingForUser
                    {
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Issue.timeout
        }

        // Approval checks only the origin, the proposed input kind and a
        // concrete, currently visible control. It never chooses a control.
        private func allowed(_ prompt: Confirmation, task: Agent, origin: String) -> Bool {
            guard task.preview?["origin"]?.string == origin,
                case .array(let rows) = task.preview?["elements"]
            else { return false }
            return rows.contains { row in
                guard let id = row["id"]?.string, let role = row["role"]?.string,
                    let text = row["text"]?.string
                else { return false }
                let label = String(text.unicodeScalars.prefix(160))
                let destination = " → web · \(origin) · \(role) “\(label)” (\(id))"
                switch prompt.verb {
                case .click:
                    return ["button", "textbox"].contains(role)
                        && prompt.description == "Click" + destination
                case .type:
                    return role == "textbox" && prompt.description.hasPrefix("Type “")
                        && prompt.description.hasSuffix("”" + destination)
                default: return false
                }
            }
        }
    }
#endif
