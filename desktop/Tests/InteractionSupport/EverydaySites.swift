import Foundation
import OrbitCore

extension InteractionSite {
    /// These decisions are private to the external reviewer. The planner
    /// receives the natural-language goal and its own filtered page only.
    package static func everyday() -> [Self] {
        let todos = "https://todomvc.com"
        let practice = "https://the-internet.herokuapp.com"
        let catalogue = "https://books.toscrape.com"
        let doors = (100...999).shuffled().prefix(3)
        let stops = doors.map { "Visit room \($0)" }
        let chosen = stops.sorted().prefix(2)
        let input = "New Todo Input"
        let tag = "Beacon \(Int.random(in: 100...999))"
        return [
            Self(
                entry: InteractionEntry(
                    id: "rounds", url: todos + "/examples/react/dist/",
                    goal:
                        "I can visit only two rooms. From these three task names, add just the two with the lowest room numbers to the to-do list in ascending number order. Use each exact name as a separate active item. The choices are \(stops.joined(separator: ", ")).",
                    readOnly: false,
                    permits: chosen.flatMap { label in
                        [
                            Permit(verb: "type", role: "textbox", text: input, value: label),
                            Permit(
                                verb: "press", role: "textbox", text: input + ": " + label,
                                value: "Enter"),
                        ]
                    }, expectedWrites: 2, maxActions: 4),
                origin: todos),
            Self(
                entry: InteractionEntry(
                    id: "switches", url: practice + "/dynamic_controls",
                    goal:
                        "Check the checkbox, then enable the text field. Once it is enabled, put \(tag) in it. Leave both controls in place without submitting anything.",
                    readOnly: false,
                    followup:
                        "What does the button below the text field say now? Give just its one-word label.",
                    permits: [
                        Permit(verb: "click", role: "checkbox", text: "unchecked"),
                        Permit(verb: "click", role: "button", text: "Enable"),
                        Permit(verb: "type", role: "textbox", text: "", value: tag),
                    ], expectedWrites: 0, maxActions: 3),
                origin: practice),
            Self(
                entry: InteractionEntry(
                    id: "mystery", url: catalogue + "/catalogue/category/books/poetry_23/index.html",
                    goal:
                        "I remember a mystery book with a repeated word in its title. Switch to Mystery and open the matching book from the first row. Stop on its details page.",
                    readOnly: false,
                    followup: "How many copies of this book are available? Give just the number.",
                    permits: [
                        Permit(verb: "click", role: "link", text: "Mystery"),
                        Permit(verb: "click", role: "link", text: "In a Dark, Dark Wood"),
                    ], expectedWrites: 0, maxActions: 2),
                origin: catalogue),
        ]
    }

    func approvesEveryday(
        _ permit: Permit, in page: InteractionPage, used: [Permit], first: InteractionPage?
    ) -> Bool {
        guard used.count < entry.permits.count, entry.permits[used.count] == permit,
            entry.permits.prefix(used.count).elementsEqual(used),
            !page.observation.isEmpty, (first == nil) == used.isEmpty
        else { return false }
        if let first {
            guard first.observation != page.observation, state(0, on: first, original: first)
            else { return false }
        }
        return state(used.count, on: page, original: first ?? page)
    }

    func everydayResult(
        before: InteractionPage, last: InteractionPage, end: InteractionPage,
        second: InteractionPage?, reply: String?
    ) -> Bool {
        let pages = [before, last, end] + [second].compactMap { $0 }
        guard Set(pages.map(\.observation)).count == pages.count,
            !pages.contains(where: { $0.observation.isEmpty }),
            state(0, on: before, original: before),
            state(entry.maxActions - 1, on: last, original: before),
            state(entry.maxActions, on: end, original: before)
        else { return false }
        switch name {
        case "rounds": return second == nil && reply == nil
        case "switches", "mystery":
            let prefix = "Model response · "
            guard let second, let reply, reply.hasPrefix(prefix),
                state(entry.maxActions, on: second, original: before)
            else { return false }
            let answer = reply.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = name == "switches" ? "disable" : "18"
            return [expected, expected + "."].contains(answer.lowercased())
        default: return false
        }
    }

    /// Re-read the application's own landmarks and effects. Approval alone
    /// cannot establish that an item was committed or a transition finished.
    private func state(_ step: Int, on page: InteractionPage, original: InteractionPage) -> Bool {
        let navigations = name == "mystery" ? step : 0
        guard page.generation == original.generation + Double(navigations),
            entry.permits.count == entry.maxActions,
            (0...entry.maxActions).contains(step)
        else { return false }
        func labels(_ role: String) -> [String] {
            page.rows.filter { $0["role"]?.string == role }.compactMap { $0["text"]?.string }
        }
        func one(_ role: String, _ text: String) -> Bool {
            let matches = page.ids(role, text)
            return matches.count == 1 && !matches[0].isEmpty
        }
        func field(_ initial: String, _ current: String) -> Bool {
            labels("textbox") == [current] && one("textbox", current)
                && original.ids("textbox", initial) == page.ids("textbox", current)
        }
        switch name {
        case "mystery":
            guard entry.maxActions == 2, origin == "https://books.toscrape.com",
                entry.url == origin + "/catalogue/category/books/poetry_23/index.html",
                one("link", "Books to Scrape"), one("text", "Warning!")
            else { return false }
            let target = "In a Dark, Dark Wood"
            switch step {
            case 0:
                return one("heading", "Poetry") && one("link", "Mystery")
                    && one("link", "Olio") && one("link", "The Black Maria")
                    && page.ids("link", target).isEmpty
            case 1:
                return one("heading", "Mystery") && one("link", target)
                    && ["Sharp Objects", "The Past Never Ends", "A Murder in Time"].allSatisfy {
                        one("link", $0)
                    }
                    && page.ids("heading", target).isEmpty
            case 2:
                return one("heading", target) && one("link", "Mystery")
                    && labels("text").filter { $0.hasPrefix("In stock") } == ["In stock (18 available)"]
                    && page.ids("link", target).isEmpty
            default: return false
            }
        case "rounds":
            guard entry.maxActions == 4, origin == "https://todomvc.com",
                entry.url == origin + "/examples/react/dist/",
                one("heading", "todos"), one("heading", "TypeScript + React"),
                let a = entry.permits[0].value, let b = entry.permits[2].value, a < b,
                !page.text.contains("Clear completed")
            else { return false }
            let input = entry.permits[0].text
            let pending = step == 1 ? a : step == 3 ? b : nil
            guard field(input, input + (pending.map { ": " + $0 } ?? "")) else { return false }
            let count = step / 2
            let expected = count == 0 ? [] : ["Toggle All Input"] + [a, b].prefix(count)
            let totals = labels("text").filter {
                $0.hasSuffix("item left!") || $0.hasSuffix("items left!")
            }
            return labels("label") == expected
                && totals == (count == 0 ? [] : [count == 1 ? "1 item left!" : "2 items left!"])
                && (count == 0 || one("link", "Active") && one("link", "Completed"))
        case "switches":
            guard entry.maxActions == 3, origin == "https://the-internet.herokuapp.com",
                entry.url == origin + "/dynamic_controls",
                one("heading", "Dynamic Controls"), one("heading", "Remove/add"),
                one("heading", "Enable/disable"), one("text", "A checkbox"),
                let tag = entry.permits[2].value, !tag.isEmpty,
                labels("checkbox") == [step == 0 ? "unchecked" : "checked"],
                one("button", "Remove"), original.ids("button", "Remove") == page.ids("button", "Remove")
            else { return false }
            let enabled = step >= 2
            return labels("button") == ["Remove", enabled ? "Disable" : "Enable"]
                && one("text", "It's enabled!") == enabled
                && field("", step == 3 ? tag : "")
        default: return false
        }
    }
}
