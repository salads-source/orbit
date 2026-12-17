import Foundation

/// Recomputed from the same numbered controls used in the preview. A row
/// button must contain its entire unique key, independently of DOM order.
struct VisibleRowActions {
    struct Action {
        let button: Int
        let verb: String
    }

    let grid: [[LocalInput.Control]]
    let actions: [Int: Action]

    init?(_ controls: [LocalInput.Control]) {
        guard let grid = LocalInput.singleTable(controls), (3...17).contains(grid.count),
            let header = grid.first, Set(header.map { $0.text.lowercased() }).count == header.count
        else { return nil }
        let keys = grid.dropFirst().map { $0[0].text.lowercased() }
        guard Set(keys).count == keys.count,
            keys.allSatisfy({
                (1...72).contains($0.count) && $0.wholeMatch(of: /[\p{L}\p{M}\p{N} ’'_-]+/) != nil
            })
        else { return nil }
        var actions: [Int: Action] = [:]
        for control in controls where ["button", "axbutton"].contains(control.role.lowercased()) {
            let label = control.text.lowercased()
            let tokens = label.split(separator: " ", maxSplits: 1)
            guard tokens.count == 2, let row = keys.firstIndex(of: String(tokens[1])),
                tokens[0].wholeMatch(of: /\p{L}{1,24}/) != nil, actions[row] == nil,
                !keys.contains(label)
            else { return nil }
            actions[row] = Action(button: control.number, verb: String(tokens[0]))
        }
        guard actions.count >= 2 else { return nil }
        self.grid = grid
        self.actions = actions
    }

    var associations: String {
        let pairs = actions.keys.sorted().compactMap { index in
            actions[index].map { "row \(index + 1) → #\($0.button)" }
        }
        return "Buttons sharing exact row names: " + pairs.joined(separator: ", ")
    }
}

/// Restrict the existing Apple candidate set by literal user filters. The
/// model still chooses the row and must cite its button number and full label.
/// Neither a suggestion here nor an untrusted table can grant a capability.
struct TableChoices {
    let options: [Int]
    let review: Bool
    let hints: [String]

    init?(_ query: LocalInput, offered: Set<Int>) {
        guard query.role == .planner, query.landmark == nil, !offered.isEmpty,
            query.actions.contains("ask_user"), query.actions.contains("click"),
            let table = VisibleRowActions(query.controls),
            offered.isSubset(of: Set(table.actions.values.map(\.button)))
        else { return nil }
        let goal = CommandIntent.requestBody(query.instruction).lowercased()
        let words = goal.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.contains("or"), let verb = words.first,
            !goal.contains(
                /^(?:do not|don['’]t|never|avoid|who|what|when|which|where|why|how|read|explain|describe|compare|list|show)\b/
            ),
            !goal.contains(/\b(?:instead|unless|except if|rather than)\b/)
        else { return nil }
        let grid = table.grid
        let rows = Array(grid.dropFirst())
        var eligible = Set(rows.indices)
        var hints: [String] = []
        let columns = VisibleTable.columns(grid)
        let rank = Self.ranking(goal, in: columns)
        let bound = VisibleTable.Bound(goal)
        if let bound {
            let comparable = columns.filter { $0.values.first?.unit == bound.threshold.unit }
            guard comparable.count == 1, let column = comparable.first else { return nil }
            eligible = eligible.filter { bound.includes(column.values[$0]) }
            hints.append("Apply the requested bound to column #\(grid[0][column.index].number).")
        }

        // A single categorical value per column denotes an intersection.
        // Leave alternatives and less literal descriptions to the general planner.
        for index in grid[0].indices.dropFirst() {
            let values = rows.map { $0[index].text.lowercased() }
            let distinct = Set(values)
            guard distinct.count > 1, distinct.allSatisfy({ $0.wholeMatch(of: /\p{L}{2,40}/) != nil })
            else { continue }
            let matches = distinct.compactMap { value -> (String, Int)? in
                guard
                    let at = words.indices.dropFirst().first(where: {
                        words[$0] == value || (value.count > 4 && words[$0] + "s" == value)
                    })
                else { return nil }
                return (value, at)
            }
            if matches.isEmpty { continue }
            guard matches.count == 1, let (value, at) = matches.first else { return nil }
            let exclude = ["not", "except", "exclude", "excluding", "avoid", "skip", "without"].contains(
                words[at - 1])
            eligible = eligible.filter { (values[$0] == value) != exclude }
            hints.append("Check the requested condition on column #\(grid[0][index].number).")
        }
        let verbs = Set(table.actions.values.map(\.verb))
        let explicit = verbs.contains(verb)
        guard explicit || (rank != nil && verbs.count == 1),
            !hints.isEmpty || rank != nil
        else { return nil }
        // Do not turn a request for one option into a request to keep
        // changing every row that happens to satisfy a partial description.
        if rank == nil && eligible.count > 1 && !Self.requestsAll(words, count: eligible.count) {
            return nil
        }
        let actionable = eligible.filter { index in
            guard let action = table.actions[index] else { return false }
            return !explicit || action.verb == verb
        }
        var ordered = actionable.sorted()
        if let (column, ascending) = rank {
            let order = VisibleTable.order(column, rows: ordered)
            hints.append(
                "Ascending values for eligible rows of column #\(grid[0][column.index].number): \(order)."
            )
            if bound != nil {
                let values = ordered.map { column.values[$0] }
                let extreme = ascending ? values.min() : values.max()
                ordered = ordered.filter { column.values[$0] == extreme }
                if ordered.count > 1 { ordered = [] }
            } else if ascending {
                hints += Self.comparisons(
                    query, column: column, rows: ordered, actions: table.actions,
                    offered: offered)
            }
        }
        options = ordered.compactMap { index in
            guard let action = table.actions[index], offered.contains(action.button) else { return nil }
            return action.button
        }
        // A disabled or omitted button does not establish success. Only ask
        // the model to review a changed state when every matching row now
        // offers a different action and a verified click preceded this view.
        review =
            explicit && !eligible.isEmpty && actionable.isEmpty
            && eligible.allSatisfy { table.actions[$0] != nil }
            && query.lastVerifiedVerb == "click" && !query.feedback.isEmpty
        self.hints = hints
    }

    private static func requestsAll(_ words: [String], count: Int) -> Bool {
        let scope = words.dropFirst().prefix(2)
        if scope.contains(where: { ["all", "every", "each"].contains($0) }) { return true }
        if scope.contains("both") { return count == 2 }
        let spell = NumberFormatter()
        spell.locale = Locale(identifier: "en_US")
        spell.numberStyle = .spellOut
        return scope.contains(String(count))
            || spell.string(from: NSNumber(value: count)).map(scope.contains) == true
    }

    private static func ranking(_ goal: String, in columns: [VisibleTable.Column]) -> (
        VisibleTable.Column, Bool
    )? {
        let low = goal.contains(/\b(?:earliest|soonest|smallest|lowest|shortest|cheapest)\b/)
        let high = goal.contains(/\b(?:latest|largest|highest|longest)\b/)
        guard low != high else { return nil }
        let clock = goal.contains(/\b(?:earliest|soonest|latest)\b/)
        let matching = columns.filter { $0.values.first?.unit == (clock ? .clock : .number) }
        guard matching.count == 1, let column = matching.first else { return nil }
        return (column, low)
    }

    /// Show comparisons, never interpret a status as an instruction. Only
    /// Apple can decide whether this quantity matters to the user's request.
    private static func comparisons(
        _ query: LocalInput, column: VisibleTable.Column, rows: [Int],
        actions: [Int: VisibleRowActions.Action], offered: Set<Int>
    ) -> [String] {
        let status = query.controls.filter { $0.role == "status" && $0.text.count <= 180 }
        guard status.count == 1, let item = status.first, column.values.first?.unit == .number else {
            return []
        }
        let numbers = item.text.matches(of: /[0-9]+/)
        guard numbers.count == 1, let number = numbers.first,
            item.text.range(
                of: #"(?<![\w.,:+\-])[0-9]+(?![\w:%]|[.,\-][0-9])"#, options: .regularExpression) != nil,
            let amount = VisibleTable.Quantity(String(number.output))
        else { return [] }
        let groups = Dictionary(grouping: rows, by: { column.values[$0].value })
        let sorted = groups.keys.filter { $0 >= amount.value }.sorted()
        guard let first = sorted.first, let group = groups[first], group.count == 1,
            let index = group.first, let action = actions[index], offered.contains(action.button)
        else { return [] }
        return [
            "Only if the quantity in status #\(item.number) is the minimum required by the user, the smallest eligible value meeting it is row \(index + 1), button #\(action.button)."
        ]
    }
}
