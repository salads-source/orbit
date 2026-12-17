import Foundation
import OrbitCore
import OrbitIPC

struct BoardPosition: Codable {
    static let opening = "Start 10 minute game"
    let turn: Int
    let fen: String
    let choices: [String]
    let moves: [String]
    let over: Bool
    let result: String
    let reason: String
    let whiteMs: Int
    let blackMs: Int

    // Only compare actual submissions with model proposals, never with a
    // strategy, opening book, engine evaluation or the opponent's next move.
    func check(_ accepted: [String]) throws {
        guard (0...600000).contains(whiteMs), (0...600000).contains(blackMs),
            accepted.isEmpty || accepted.first == Self.opening,
            moves.count <= 198,
            accepted.dropFirst().elementsEqual(
                stride(from: 0, to: moves.count, by: 2).map { moves[$0] }),
            over
                ? choices.isEmpty && ["1-0", "0-1", "1/2-1/2"].contains(result)
                : turn == accepted.count && result == "*" && moves.count.isMultiple(of: 2)
        else { throw OrbitOpenAICheck.Failure.evidence }
    }

    func validate(_ proposal: Confirmation, view: JSONValue?, origin: String) throws -> String {
        guard !over, proposal.verb.rawValue == "click", view?["origin"]?.string == origin,
            view?["source"]?.string == "playwright", view?["image"] == nil,
            case .array(let elements) = view?["elements"],
            elements.contains(where: { $0["text"]?.string == "FEN \(fen)" })
        else { throw OrbitOpenAICheck.Failure.target }
        let controls = elements.filter { $0["role"]?.string == "button" }
        guard controls.count == choices.count,
            Set(controls.compactMap { $0["text"]?.string }) == Set(choices),
            Set(controls.compactMap { $0["id"]?.string }).count == choices.count
        else { throw OrbitOpenAICheck.Failure.target }
        for control in controls {
            guard let label = control["text"]?.string, let element = control["id"]?.string,
                choices.contains(label),
                proposal.description == "Click → web · \(origin) · button “\(label)” (\(element))"
            else { continue }
            return label
        }
        throw OrbitOpenAICheck.Failure.approval
    }
}

private struct BoardJournal: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let taskId, actionId, category, recovery, verification: String
    }
    let entries: [Entry]

    func check(task: String, clicks: Int) throws {
        let records = Dictionary(grouping: entries, by: \.actionId)
        guard entries.allSatisfy({ $0.taskId == task }),
            records.values.filter({ $0.first?.category == "click" }).count == clicks
        else { throw OrbitOpenAICheck.Failure.evidence }
        for rows in records.values {
            guard rows.count == 2, Set(rows.map(\.category)).count == 1,
                rows.contains(where: { $0.recovery == "DISPATCH" }),
                rows.contains(where: { $0.recovery == "RESULT" && $0.verification == "VERIFIED" })
            else { throw OrbitOpenAICheck.Failure.evidence }
        }
    }
}

extension BoardCheck {
    func position() throws -> BoardPosition {
        let data = try Data(contentsOf: root.appending(path: "state.json"))
        guard data.count <= 32000 else { throw Failure.evidence }
        return try JSONDecoder().decode(BoardPosition.self, from: data)
    }

    func audit(id: String, origin: String, project: URL) async throws {
        var approvals = Set<String>()
        var decisions: [String] = []
        var generation: Double?
        var calls = 0
        var moves: [String] = []
        while board.isRunning, !live ? rehearsal.isRunning : true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(80))
            let snapshot = try await client.snapshot()
            guard !snapshot.stopped, snapshot.bindings.isEmpty, !snapshot.browserConnected,
                snapshot.tasks.count == 1, let task = snapshot.tasks.first, task.id == id,
                task.mode == .autonomous, task.provider == "openai", task.target == "web",
                task.metrics["screenshots_transmitted"]?.double == 0
            else { throw Failure.target }
            let stopped =
                task.state.isTerminal || task.state == .paused
                || (task.state == .waitingForUser && task.confirmation == nil)
            if let review = task.confirmation {
                if approvals.contains(review.nonce) { continue }
            } else if !stopped {
                continue
            }
            let state = try position()
            if !live && stopped && task.state != .completed {
                log("Rehearsal stopped: " + task.summary.prefix(160))
            }
            if stopped {
                log("State \(task.state.rawValue), \(decisions.count) approved clicks")
                for name in [
                    "llm_calls", "input_tokens", "output_tokens", "combined_estimated_cost_usd",
                    "screenshots_transmitted", "incomplete_usage", "retries", "total_ms",
                ] {
                    if let n = task.metrics[name]?.double { log("\(name) \(n)") }
                }
            }
            try state.check(decisions)
            guard state.moves.starts(with: moves) else { throw Failure.evidence }
            if state.moves.count > moves.count {
                log(
                    "Turn \(moves.count / 2 + 1) · "
                        + state.moves.dropFirst(moves.count).joined(separator: " ")
                        + " · White \(state.whiteMs) ms · Black \(state.blackMs) ms")
                moves = state.moves
            }
            guard let count = task.metrics["llm_calls"]?.double, count <= 100,
                task.metrics["incomplete_usage"]?.double == 0
            else { throw Failure.evidence }
            if stopped {
                guard state.over, task.state == .completed,
                    task.metrics["local_completions"]?.double == 1,
                    task.metrics["retries"]?.double == 0, count == Double(calls)
                else { throw Failure.evidence }
                let journal = try await client.call("journal", Empty(), as: BoardJournal.self)
                try journal.check(task: id, clicks: decisions.count)
                log("Verified \(state.result) · \(state.reason) · \(moves.count) plies")
                if live {
                    try export(state, metrics: task.metrics, decisions: decisions, project: project)
                }
                return
            }
            guard count > Double(calls), let proposal = task.confirmation,
                let current = task.preview?["generation"]?.double,
                generation == nil || generation == current
            else { throw Failure.approval }
            if live { try TrialAttribution.requirePlanner(proposal.proposedBy) }
            generation = current
            let choice = try state.validate(proposal, view: task.preview, origin: origin)
            calls = Int(count)
            approvals.insert(proposal.nonce)
            decisions.append(choice)
            try await client.approve(id: id, nonce: proposal.nonce, allow: true)
        }
        throw Failure.timeout
    }

    private func export(
        _ state: BoardPosition, metrics: [String: JSONValue], decisions: [String], project: URL
    ) throws {
        struct Evidence: Encodable {
            let provider, model, instruction: String
            let state: BoardPosition
            let clicks: [String]
            let metrics: [String: Double]
        }
        let report = Evidence(
            provider: "OpenAI", model: "gpt-5.4-mini", instruction: Self.instruction,
            state: state, clicks: decisions, metrics: metrics.compactMapValues(\.double))
        let path = project.appending(path: "build").appending(path: root.lastPathComponent)
        try files.createDirectory(
            at: path, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(report).write(to: path.appending(path: "report.json"), options: .atomic)
        try files.copyItem(at: root.appending(path: "game.pgn"), to: path.appending(path: "game.pgn"))
        log("Evidence in build/" + root.lastPathComponent)
    }
}
