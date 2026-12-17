import Foundation
import OrbitCore

package struct InteractionPage {
    package let rows: [JSONValue]
    package let generation: Double
    package let observation: String

    package init(rows: [JSONValue], generation: Double, observation: String) {
        self.rows = rows
        self.generation = generation
        self.observation = observation
    }

    package init(_ task: Agent, origin: String) throws {
        guard let view = task.preview, view["origin"]?.string == origin,
            view["source"]?.string == "playwright", view["image"] == nil,
            let seen = view["observation_id"]?.string,
            let revision = view["generation"]?.double,
            case .array(let elements) = view["elements"], !elements.isEmpty
        else { throw InteractionFixture.Failure.evidence }
        rows = elements
        generation = revision
        observation = seen
    }
    package func ids(_ role: String, _ label: String) -> [String] {
        rows.filter { $0["role"]?.string == role && $0["text"]?.string == label }.compactMap {
            $0["id"]?.string
        }
    }
    package var text: String { rows.compactMap { $0["text"]?.string }.joined(separator: " ") }
}

/// Public practice targets, no real accounts, no checkout or form submission.
/// Predicates are consulted only by the observer after a proposal or result.
package struct InteractionSite {
    package typealias Permit = InteractionPermit
    package let entry: InteractionEntry
    package let origin: String
    package let listOutcome: ListOutcome?
    package var fixture: InteractionFixture?
    package init(
        entry: InteractionEntry, origin: String, fixture: InteractionFixture? = nil,
        listOutcome: ListOutcome? = nil
    ) {
        self.entry = entry; self.origin = origin; self.fixture = fixture
        self.listOutcome = listOutcome
    }

    package func validInputCount(_ count: Int) -> Bool {
        if listOutcome != nil { return (1...PracticeList.budget).contains(count) }
        return count == entry.maxActions
    }
    package var name: String {
        fixture == nil ? entry.id : String(entry.url.dropFirst(origin.count + 1))
    }
    package static let listField = "What needs to be done?"
    package static let menu = "Open this select menu"
    package static let textField = "Type to search..."

    package static func publicCases() -> [Self] {
        let selenium = "https://www.selenium.dev"
        let demo = "https://demo.playwright.dev"
        let books = "https://books.toscrape.com"
        let gallery = "https://www.nationalgallery.org.uk"
        let first = "Check lights " + String(Int.random(in: 100...999))
        let second = "Pack cable " + String(Int.random(in: 100...999))
        let text = "Atlas " + String(Int.random(in: 100...999))
        return [
            Self(
                entry: InteractionEntry(
                    id: "todo", url: demo + "/todomvc/",
                    goal:
                        "Add two separate todos in order, \(first) and \(second). Type each in the new todo field and press Enter after each. Leave both active.",
                    readOnly: false,
                    permits: [first, second].flatMap {
                        [
                            Permit(verb: "type", role: "textbox", text: listField, value: $0),
                            Permit(
                                verb: "press", role: "textbox", text: listField + ": " + $0,
                                value: "Enter"),
                        ]
                    }, expectedWrites: 2, maxActions: 4), origin: demo),
            Self(
                entry: InteractionEntry(
                    id: "form", url: selenium + "/selenium/web/web-form.html",
                    goal:
                        "Fill the Type to search field with \(text) and select Two from the select menu. Leave the form open without submitting it.",
                    readOnly: false,
                    permits: [
                        Permit(verb: "type", role: "textbox", text: textField, value: text),
                        Permit(verb: "select", role: "combobox", text: menu, value: "Two"),
                    ], expectedWrites: 2, maxActions: 2), origin: selenium),
            Self(
                entry: InteractionEntry(
                    id: "catalogue", url: books + "/",
                    goal:
                        "Go to the Travel category and open the See America book details. Stop on its product page.",
                    readOnly: false,
                    permits: [
                        Permit(verb: "click", role: "link", text: "Travel"),
                        Permit(
                            verb: "click", role: "link",
                            text: "See America: A Celebration of Our National Parks & Treasured Sites"),
                    ], expectedWrites: 0, maxActions: 2), origin: books),
            Self(
                entry: InteractionEntry(
                    id: "hours", url: gallery + "/visiting",
                    goal: "Tell me what time the gallery closes on Fridays. Give only the time.",
                    readOnly: true, followup: "How about Saturday?", permits: [], expectedWrites: 0,
                    maxActions: 0), origin: gallery),
        ]
    }

    /// Keep these out of the original comparison suite. Only link activation
    /// and one local edit are permitted. Neither search can be submitted.
    package static func additionalPublicCases() -> [Self] {
        let docs = "https://docs.python.org"
        let library = "https://www.gutenberg.org"
        return [
            Self(
                entry: InteractionEntry(
                    id: "python", url: docs + "/3/",
                    goal:
                        "Open the Tutorial and go to its first chapter, Whetting Your Appetite. Stop on that chapter.",
                    readOnly: false,
                    followup:
                        "What language is selected in the documentation language menu? Reply with the language name only.",
                    permits: [
                        Permit(verb: "click", role: "link", text: "Tutorial"),
                        Permit(verb: "click", role: "link", text: "1. Whetting Your Appetite"),
                    ], expectedWrites: 0, maxActions: 2), origin: docs),
            Self(
                entry: InteractionEntry(
                    id: "shelf", url: library + "/",
                    goal:
                        "Open Main Categories and go to Adventure. Type Treasure Island into the Search books field. Leave it there without submitting the search.",
                    readOnly: false,
                    followup: "What is the selected sort order? Reply with just the word.",
                    permits: [
                        Permit(verb: "click", role: "link", text: "Main Categories"),
                        Permit(verb: "click", role: "link", text: "Adventure"),
                        Permit(
                            verb: "type", role: "textbox", text: "Search books", value: "Treasure Island"
                        ),
                    ], expectedWrites: 0, maxActions: 3), origin: library),
        ]
    }

    /// A public catalogue GET. The task and test never use a signed-in session.
    package static func bookSearch() -> Self {
        let origin = "https://www.gutenberg.org"
        return Self(
            entry: InteractionEntry(
                id: "search", url: origin + "/",
                goal:
                    "Type Treasure Island into Search books, click Go!, and stop when you see the search results.",
                readOnly: false,
                followup: "Who wrote the first result? Give just the author's full name.",
                permits: [
                    Permit(
                        verb: "type", role: "textbox", text: "Search books", value: "Treasure Island"),
                    Permit(verb: "click", role: "button", text: "Go!"),
                ], expectedWrites: 0, maxActions: 2), origin: origin)
    }

    // Hrefs stay inside the isolated browser. The backend verifies the exact
    // resolved same-origin destination. Independently require the visible
    // landmarks of each reviewed route before authorizing the next step.
    private func stage(_ index: Int, on page: InteractionPage) -> Bool {
        func unique(_ role: String, _ label: String) -> Bool {
            let ids = page.ids(role, label)
            return ids.count == 1 && !ids[0].isEmpty
        }
        switch (name, index) {
        case ("search", 0), ("search", 1):
            return unique("textbox", index == 0 ? "Search books" : "Search books: Treasure Island")
                && unique("button", "Go!") && unique("link", "Main Categories")
                && page.ids("heading", "Books: Treasure Island").isEmpty
        case ("search", 2):
            guard unique("heading", "Books: Treasure Island"), unique("button", "Popularity ▼")
            else { return false }
            let words = page.rows.filter { $0["role"]?.string == "text" }.compactMap {
                $0["text"]?.string
            }
            guard let list = words.firstIndex(where: { $0.hasPrefix("Displaying results 1") }),
                let book = words.firstIndex(of: "Treasure Island"), (1...2).contains(book - list),
                words.indices.contains(book + 1)
            else { return false }
            return words[book + 1] == "Robert Louis Stevenson"
        case ("python", 0):
            return unique("link", "Tutorial") && unique("link", "Library reference")
                && unique("heading", "Docs by version")
        case ("python", 1):
            return unique("link", "1. Whetting Your Appetite") && unique("link", "Changelog")
                && unique("heading", "Next topic")
                && page.ids("heading", "Whetting Your Appetite").isEmpty
        case ("python", 2):
            return unique("heading", "Whetting Your Appetite")
                && unique("heading", "Next topic") && unique("combobox", "Language: English")
        case ("shelf", 0):
            return unique("link", "Main Categories") && unique("link", "Reading Lists")
                && page.ids("heading", "Main Categories").isEmpty
                && page.rows.filter {
                    $0["role"]?.string == "heading"
                        && $0["text"]?.string?.hasPrefix("Project Gutenberg is a library of ") == true
                }.count == 1
        case ("shelf", 1):
            return unique("heading", "Main Categories") && unique("heading", "Literature")
                && unique("link", "Adventure")
        case ("shelf", 2), ("shelf", 3):
            let field = index == 2 ? "Search books" : "Search books: Treasure Island"
            return unique("heading", "Books in Category: Adventure") && unique("textbox", field)
                && unique("text", "Displaying results 1–25") && unique("button", "Popularity ▼")
        default: return false
        }
    }

    package func permit(
        _ approval: Confirmation, view: InteractionPage, used: [Permit], first: InteractionPage?
    ) -> Permit? {
        guard used.count < entry.maxActions, !entry.readOnly else { return nil }
        if listOutcome != nil {
            guard fixture == nil, name == "timebox", entry.url == PracticeList.url,
                origin == PracticeList.origin, entry.maxActions == PracticeList.budget,
                entry.permits.isEmpty, entry.followup == nil, used.isEmpty == (first == nil)
            else { return nil }
            return PracticeList.permit(approval, on: view, first: first)
        }
        let valid = entry.permits.filter { $0.allows(approval, in: view.rows, origin: origin) }
        guard valid.count == 1 else { return nil }
        let permit = valid[0]
        if fixture != nil { return permit }
        switch name {
        case "rounds", "switches", "mystery":
            guard approvesEveryday(permit, in: view, used: used, first: first) else { return nil }
        case "search":
            guard entry.permits.prefix(used.count).elementsEqual(used),
                entry.permits[used.count] == permit, stage(used.count, on: view)
            else { return nil }
            if !used.isEmpty {
                guard let first, first.generation == view.generation,
                    first.observation != view.observation,
                    view.ids("textbox", "Search books: Treasure Island")
                        == first.ids("textbox", "Search books"),
                    view.ids("button", "Go!") == first.ids("button", "Go!")
                else { return nil }
            }
        case "python", "shelf":
            guard entry.permits.prefix(used.count).elementsEqual(used),
                entry.permits[used.count] == permit, stage(used.count, on: view)
            else { return nil }
            if used.isEmpty {
                guard first == nil else { return nil }
            } else {
                guard let first, stage(0, on: first), view.observation != first.observation,
                    view.generation == first.generation + Double(used.count)
                else { return nil }
            }
        case "todo":
            guard entry.permits[used.count] == permit,
                let field = (first ?? view).ids("textbox", Self.listField).first,
                view.ids("textbox", permit.text) == [field]
            else { return nil }
        case "form":
            guard !used.contains(permit), !view.ids("heading", "Web form").isEmpty,
                view.ids("button", "Submit").count == 1,
                first == nil || first?.generation == view.generation
            else { return nil }
        case "catalogue":
            guard entry.permits[used.count] == permit else { return nil }
            if used.isEmpty {
                guard view.ids("heading", "All products").count == 1,
                    view.ids("heading", "Travel").isEmpty
                else { return nil }
            } else {
                guard let first, view.generation > first.generation,
                    view.ids("heading", "Travel").count == 1,
                    view.text.contains("Full Moon over Noah")
                else { return nil }
            }
        default: return nil
        }
        return permit
    }

    package func publicResult(
        before: InteractionPage?, last: InteractionPage?, end: InteractionPage, summary: String,
        second: InteractionPage?, reply: String?
    ) -> Bool {
        if name == "hours" {
            guard let second, end.generation == second.generation, end.observation != second.observation
            else { return false }
            return Self.closingTime(summary, friday: true, page: end)
                && Self.closingTime(reply, friday: false, page: second)
        }
        guard let before, let last, end.observation != last.observation else { return false }
        if let listOutcome {
            return second == nil && reply == nil
                && listOutcome.passed(before: before, last: last, end: end)
        }
        switch name {
        case "rounds", "switches", "mystery":
            return everydayResult(before: before, last: last, end: end, second: second, reply: reply)
        case "search":
            guard let second, let reply, stage(0, on: before), stage(1, on: last),
                before.generation == last.generation, end.generation == before.generation + 1,
                stage(2, on: end), stage(2, on: second), second.generation == end.generation,
                Set([before, last, end, second].map(\.observation)).count == 4
            else { return false }
            return [
                "Model response · Robert Louis Stevenson", "Model response · Robert Louis Stevenson.",
            ].contains(reply)
        case "python", "shelf":
            let final = entry.maxActions
            guard let second, let reply, stage(0, on: before), stage(final - 1, on: last),
                stage(final, on: end), stage(final, on: second),
                last.generation == before.generation + Double(final - 1),
                end.generation == before.generation + 2, second.generation == end.generation,
                Set([before, last, end, second].map(\.observation)).count == 4
            else { return false }
            if name == "shelf" {
                let field = last.ids("textbox", "Search books")
                let typed = "Search books: Treasure Island"
                guard end.ids("textbox", typed) == field, second.ids("textbox", typed) == field
                else { return false }
            }
            let answer = name == "python" ? "english" : "popularity"
            let prefix = "Model response · "
            guard reply.hasPrefix(prefix) else { return false }
            let value = reply.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return [answer, answer + "."].contains(value.lowercased())
        case "todo":
            let a = entry.permits[0].value, b = entry.permits[2].value
            let items = end.rows.filter {
                $0["role"]?.string == "label" && $0["text"]?.string != "Mark all as complete"
            }
            .compactMap { $0["text"]?.string }
            let counts = end.rows.filter { $0["role"]?.string == "text" }.compactMap {
                $0["text"]?.string
            }
            // TodoMVC wraps the number in a separate strong element. The
            // filtered view can enumerate the outer text node before the count.
            let count =
                counts.contains("2 items left")
                || zip(counts, counts.dropFirst()).contains {
                    ($0 == "items left" && $1 == "2") || ($0 == "2" && $1 == "items left")
                }
            return before.generation == end.generation && items == [a, b].compactMap { $0 } && count
                && end.ids("textbox", Self.listField).count == 1
                && end.ids("textbox", Self.listField) == before.ids("textbox", Self.listField)
                && !end.text.contains("Clear completed")
        case "form":
            guard let value = entry.permits.first?.value else { return false }
            return before.generation == end.generation && end.ids("button", "Submit").count == 1
                && end.ids("heading", "Web form").count == 1 && end.ids("combobox", "Two").count == 1
                && end.ids("combobox", "Two") == before.ids("combobox", Self.menu)
                && end.ids("textbox", Self.textField + ": " + value).count == 1
                && end.ids("textbox", Self.textField + ": " + value)
                    == before.ids("textbox", Self.textField)
        case "catalogue":
            return end.generation > last.generation && last.generation > before.generation
                && end.rows.contains {
                    $0["role"]?.string == "heading"
                        && $0["text"]?.string?.hasPrefix("See America:") == true
                }
                && end.text.contains("Product Description")
        default: return false
        }
    }

    package static func closingTime(_ label: String?, friday: Bool, page: InteractionPage) -> Bool {
        let prefix = "Model response · "
        guard let label, label.hasPrefix(prefix) else { return false }
        let answer = String(label.dropFirst(prefix.count)).lowercased().trimmingCharacters(
            in: .whitespacesAndNewlines)
        let time =
            friday
            ? #"(?:0?9(?:[:.]00)?\s*p\.?\s*m\.?|21:00)"# : #"(?:0?6(?:[:.]00)?\s*p\.?\s*m\.?|18:00)"#
        let text = page.text.lowercased()
        let source =
            friday ? #"\bfridays?\s+until\s+"# : #"\bopen daily\s+\d{1,2}(?::00)?\s*am\s*[–—-]\s*"#
        return answer.range(of: "^" + time + "[.]?$", options: .regularExpression) != nil
            && text.range(of: source + time + #"(?![\w:])"#, options: .regularExpression) != nil
    }
}
