import Foundation
import OrbitCore

/// A disposable public TodoMVC list. The approval boundary knows the finite
/// set of synthetic names. It receives no timings, answer, or step sequence.
package enum PracticeList {
    package static let origin = "https://todomvc.com"
    package static let url = origin + "/examples/react/dist/"
    package static let names = ["Oil gate", "Sort maps", "Label crates", "Stack boxes", "Dust shelves"]
    package static let field = "New Todo Input"
    package static let budget = 8

    struct State {
        let editor: String
        let draft: String?
        let items: [String]

        init?(_ page: InteractionPage) {
            func labels(_ role: String) -> [String] {
                page.rows.filter { $0["role"]?.string == role }.compactMap { $0["text"]?.string }
            }
            let inputs = labels("textbox")
            guard inputs.count == 1, let label = inputs.first,
                page.ids("heading", "todos").count == 1,
                page.ids("heading", "TypeScript + React").count == 1,
                !page.text.contains("Clear completed"),
                let id = page.ids("textbox", label).first, !id.isEmpty,
                page.rows.filter({ $0["id"]?.string == id }).count == 1
            else { return nil }
            editor = id
            if label == field {
                draft = nil
            } else {
                guard let value = names.first(where: { field + ": " + $0 == label }) else { return nil }
                draft = value
            }
            let rows = labels("label")
            let totals = labels("text").filter {
                $0.hasSuffix("item left!") || $0.hasSuffix("items left!")
            }
            if rows.isEmpty {
                guard totals.isEmpty else { return nil }
                items = []
            } else {
                let entries = Array(rows.dropFirst())
                let count = entries.count
                guard rows.first == "Toggle All Input", count > 0,
                    entries.allSatisfy(names.contains),
                    totals == [count == 1 ? "1 item left!" : "\(count) items left!"],
                    page.ids("link", "Active").count == 1,
                    page.ids("link", "Completed").count == 1
                else { return nil }
                items = entries
            }
        }
    }

    package static func empty(_ page: InteractionPage) -> Bool {
        guard let state = State(page) else { return false }
        return state.items.isEmpty && state.draft == nil
    }

    /// Corroborate the final rows with the verified editor operations. Each
    /// permit's label came from a fresh pre-action observation. This check runs
    /// only during grading and knows nothing about the time budget or optimum.
    package static func commits(_ verified: [InteractionPermit], match end: InteractionPage) -> Bool {
        guard verified.count <= budget, let state = State(end),
            state.draft == nil, state.items.count == 2
        else { return false }
        var draft: String?
        var saved: [String] = []
        for operation in verified {
            let label = field + (draft.map { ": " + $0 } ?? "")
            guard operation.role == "textbox", operation.text == label else { return false }
            switch operation.verb {
            case "type":
                guard let value = operation.value, names.contains(value) else { return false }
                draft = value
            case "press":
                guard operation.value == "Enter", let name = draft else { return false }
                saved.append(name)
                draft = nil
            default:
                return false
            }
        }
        return draft == nil && saved == state.items
    }

    static func permit(_ approval: Confirmation, on view: InteractionPage, first: InteractionPage?)
        -> InteractionPermit?
    {
        guard let state = State(view) else { return nil }
        if let first {
            guard first.generation == view.generation, first.observation != view.observation,
                State(first)?.editor == state.editor
            else { return nil }
        } else if !empty(view) {
            return nil
        }
        let label = field + (state.draft.map { ": " + $0 } ?? "")
        var candidates = names.map {
            InteractionPermit(verb: "type", role: "textbox", text: label, value: $0)
        }
        if state.draft != nil {
            candidates.append(
                InteractionPermit(verb: "press", role: "textbox", text: label, value: "Enter"))
        }
        return candidates.first { $0.allows(approval, in: view.rows, origin: origin) }
    }
}

/// A single natural-language outcome. Only the final-state grader has a
/// reason to compute the best pair. No title, order or mistake is repaired.
package struct ListOutcome {
    package let minutes: [Int]
    package let available: Int

    package init?(minutes: [Int], available: Int) {
        guard minutes.count == PracticeList.names.count, minutes.allSatisfy({ (5...60).contains($0) }),
            (10...120).contains(available)
        else { return nil }
        self.minutes = minutes
        self.available = available
    }

    package static func random() -> Self {
        // At least two feasible pairs and one infeasible pair. Equal totals
        // are fine. The grader accepts either optimum, including reversed order.
        let minutes = Array((8...40).shuffled().prefix(PracticeList.names.count))
        let sorted = minutes.sorted()
        let available = Int.random(in: (sorted[0] + sorted[2])..<(sorted[3] + sorted[4]))
        return Self(minutes: minutes, available: available)!
    }

    package var site: InteractionSite {
        let choices = zip(PracticeList.names, minutes).map { "\($0.0) (\($0.1) min)" }
        let goal =
            "I have \(available) minutes. Leave exactly two active tasks on my list that together use as much of this time as possible without going over. "
            + "Use the exact task names without the durations. Either order works. The choices are "
            + choices.joined(separator: ", ") + "."
        return InteractionSite(
            entry: InteractionEntry(
                id: "timebox", url: PracticeList.url, goal: goal, readOnly: false,
                permits: [], expectedWrites: 2, maxActions: PracticeList.budget),
            origin: PracticeList.origin, listOutcome: self)
    }

    func passed(before: InteractionPage, last: InteractionPage, end: InteractionPage) -> Bool {
        guard PracticeList.empty(before), before.generation == end.generation,
            last.generation == end.generation, end.observation != before.observation,
            end.observation != last.observation,
            let state = PracticeList.State(end), state.draft == nil, state.items.count == 2,
            PracticeList.State(before)?.editor == state.editor,
            PracticeList.State(last)?.editor == state.editor,
            let i = PracticeList.names.firstIndex(of: state.items[0]),
            let j = PracticeList.names.firstIndex(of: state.items[1]), i != j
        else { return false }
        let chosen = minutes[i] + minutes[j]
        guard chosen <= available else { return false }
        for x in minutes.indices {
            for y in minutes.indices where x < y {
                let candidate = minutes[x] + minutes[y]
                if candidate <= available && candidate > chosen { return false }
            }
        }
        return true
    }
}
