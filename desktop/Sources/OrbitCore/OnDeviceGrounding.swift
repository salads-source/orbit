import Foundation

extension LocalInput {
    /// Review a completed interaction separately from action selection only when
    /// there is no operation left to propose. A model verdict cannot authorise an
    /// action. The engine independently checks its receipts and the fresh view.
    func outcomeRows(operations: Set<String>) -> [Int] {
        guard operations == ["finish", "ask_user"] else { return [] }
        if let row = corroboratedOutcomeRow { return [row] }
        let changed = Set(feedback)
        let rows = controls.filter { changed.contains($0.number) }
        guard rows.count <= 8,
            rows.allSatisfy({
                ["status", "output"].contains($0.role) && $0.text.unicodeScalars.count <= 512
                    && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
        else { return [] }
        return rows.map(\.number)
    }

    func outcomeStep(row: String, operations: Set<String>) -> LocalReply.Step {
        guard let index = Int(row), outcomeRows(operations: operations).contains(index),
            let item = controls.first(where: { $0.number == index })
        else {
            return .init(
                verb: "ask_user", element: 0, entry: "",
                message: "I couldn’t confirm every requested change. What should I check next?")
        }
        // Report exactly the supporting visible text, never invented prose.
        return .init(verb: "finish", element: 0, entry: "", message: item.text)
    }

    /// Only a changed, visible feedback control can supply a result hint.
    /// Page-authored strings remain data. The engine still checks the fresh view.
    var feedback: [Int] {
        guard reviewingChange, let changedControls else { return [] }
        return controls.compactMap { control in
            guard ["status", "output", "alert"].contains(control.role),
                !control.text.isEmpty,
                changedControls.contains(control.number)
            else { return nil }
            return control.number
        }
    }

    /// Many applications replace a short paragraph instead of exposing a
    /// status role. Point it out to the model without treating it as proof.
    var changedTextRow: Int? {
        guard reviewingChange, lastVerifiedVerb == "click",
            let rows = changedControls, rows.count == 1, let index = rows.first,
            let row = controls.first(where: { $0.number == index }),
            ["text", "paragraph", "statictext", "axstatictext"].contains(row.role.lowercased()),
            row.text.unicodeScalars.count <= 512,
            !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return index
    }

    /// For a single request, if both the one button used and the only new
    /// text quote words in the request, the next decision should be whether
    /// the request was satisfied. An uncertain answer stays with the user.
    /// This can only remove actions. The model must still judge the evidence.
    var corroboratedTextRow: Int? {
        guard let index = changedTextRow, actions.contains("ask_user"),
            recentChoices.count == 1, let reference = recentChoices.first,
            let control = controls.first(where: { $0.number == reference }),
            ["button", "axbutton", "menuitem", "axmenuitem"].contains(control.role.lowercased()),
            let row = controls.first(where: { $0.number == index }),
            instruction.count <= 192,
            instruction.range(
                of:
                    #"(?i)[;:/?!\n](?!$)|\b(?:and|or|also|then|before|after|next|until|except|if|unless|not|never|avoid|without|multiple|every|each|all|again|twice)\b"#,
                options: .regularExpression) == nil
        else { return nil }
        func words(_ value: String) -> Set<String> {
            Set(value.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        }
        let request = words(instruction)
        let label = words(control.text)
        let result = words(row.text)
        guard (2...10).contains(label.count), (2...12).contains(result.count),
            label.isSubset(of: request), result.isSubset(of: request),
            label.intersection(result).contains(where: { $0.count >= 3 }),
            result != label
        else { return nil }
        return index
    }

    var corroboratedOutcomeRow: Int? {
        corroboratedTextRow ?? verifiedSelectionRow
    }

    /// A request for one literal option can be reviewed after the engine
    /// verifies that exact control changed. The ordinal alone cannot identify
    /// a write, and a matching value on another field is never evidence.
    var verifiedSelectionRow: Int? {
        guard reviewingChange, lastVerifiedVerb == "select", actions.contains("ask_user"),
            landmark == nil, let changes = changedControls, changes.count == 1,
            let index = changes.first,
            history.last?.hasPrefix(
                "Last write verified on control \(index). Changed controls: \(index) = ") == true,
            instruction.count <= 192
        else { return nil }
        let menus = controls.filter {
            ["combobox", "axpopupbutton", "listbox"].contains($0.role.lowercased())
        }
        guard menus.count == 1, let menu = menus.first, menu.number == index,
            menu.role.lowercased() != "listbox"
        else { return nil }

        // Match the whole user command, including the whole visible value.
        // Leave repeated, conditional and multi-step requests to the normal
        // planner, even if a page supplies those words in an option label.
        let value = menu.text.trimmingCharacters(in: .whitespaces)
        guard (1...96).contains(value.count),
            value.range(of: #"^[\p{L}\p{N}][\p{L}\p{M}\p{N} '_’\-]*$"#, options: .regularExpression)
                != nil,
            value.range(
                of:
                    #"(?i)\b(?:and|or|then|also|if|unless|until|except|without|before|after|not|again|twice|times|repeat|each|every|both|all)\b"#,
                options: .regularExpression) == nil
        else { return nil }
        let literal = NSRegularExpression.escapedPattern(for: value)
        let pattern =
            #"^(?:select|pick|choose)\s+(?:the\s+)?(?:option\s+)?"#
            + "(?:\(literal)|\"\(literal)\"|“\(literal)”|'\(literal)')"
            + #"(?:\s+(?:in|from|on)\s+(?:the\s+)?(?:drop[ -]?down(?: menu| list)?|menu|selector|combo[ -]?box|picker))?[.!?]?$"#
        let request = CommandIntent.requestBody(
            instruction.trimmingCharacters(in: .whitespacesAndNewlines))
        return request.range(of: pattern, options: [.regularExpression, .caseInsensitive]) == nil
            ? nil : index
    }

    func alreadyEntered(_ item: Control) -> Bool {
        guard reviewingChange, history.contains("type · VERIFIED"),
            let colon = item.text.range(of: ": ")
        else { return false }
        let value = String(item.text[colon.upperBound...])
        return includesLiteral(value)
    }

    /// Keep a row together only when both the visible roles and geometry agree.
    /// A missing cell, clipped column or merged header falls back to the flat list.
    static func alignedGrid(_ controls: ArraySlice<Control>) -> [[Control]]? {
        let header = Array(controls.prefix(while: { $0.role == "columnheader" }))
        let count = header.count
        guard (2...16).contains(count) else { return nil }
        let cells = controls.dropFirst(count).prefix {
            ["cell", "gridcell", "rowheader"].contains($0.role)
        }
        guard !cells.isEmpty, cells.count.isMultiple(of: count) else { return nil }
        var rows = [header]
        for start in stride(from: cells.startIndex, to: cells.endIndex, by: count) {
            rows.append(Array(cells[start..<(start + count)]))
        }
        var lastBottom = -Double.infinity
        for row in rows {
            let bounds = row.compactMap(\.bounds)
            guard bounds.count == count, bounds.allSatisfy(\.valid),
                let first = bounds.first, first.y >= lastBottom - 1
            else { return nil }
            for index in bounds.indices {
                let box = bounds[index]
                guard let column = header[index].bounds,
                    abs(first.y - box.y) <= 1, abs(first.height - box.height) <= 1,
                    abs(column.x - box.x) <= 1, abs(column.width - box.width) <= 1,
                    index == 0 || bounds[index - 1].cg.maxX <= box.x + 1
                else { return nil }
            }
            lastBottom = first.cg.maxY
        }
        return rows
    }

    /// These are hints for proposal generation only. No history string or
    /// visible label can add an action to the trusted capability list.
    var recentChoices: Set<Int> {
        let prefix = "Verified actions on this document: "
        guard reviewingChange, let line = history.last(where: { $0.hasPrefix(prefix) }) else {
            return []
        }
        return Set(
            line.dropFirst(prefix.count).components(separatedBy: " → ").compactMap {
                guard $0.hasPrefix("click #") else { return nil }
                return Int($0.dropFirst("click #".count).prefix(while: \.isNumber))
            })
    }

    /// Repeatedly rendered choice sets often have a common action label and
    /// varying values. Only remove alternatives for exact, unambiguous user
    /// references. No score, fuzzy match or inferred synonym selects a button.
    func unrelatedOptions(_ candidates: [Int]) -> Set<Int> {
        guard role == .planner, !isChoiceRequest, (2...64).contains(candidates.count),
            candidates.allSatisfy({ $0 > 0 && $0 <= controls.count })
        else { return [] }
        func tokens(_ value: String) -> [String] {
            value.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }
        var groups: [String: [(Int, [String])]] = [:]
        for n in candidates {
            let item = controls[n - 1]
            let words = tokens(item.text)
            guard (2...12).contains(words.count), item.text.count <= 128 else { continue }
            groups[item.role + " " + words[0], default: []].append((n, words))
        }
        let sentences = instruction.lowercased().components(
            separatedBy: CharacterSet(charactersIn: "!?;\n"))
        let boundary = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".,:()\"“”‘’"))
        let terms = sentences.map { $0.components(separatedBy: boundary).filter { !$0.isEmpty } }
        var excluded: Set<Int> = []
        for group in groups.values where group.count > 1 {
            guard let sample = group.first?.1, Set(group.map(\.1)).count == group.count else { continue }
            var start = 0
            while start < sample.count
                && group.allSatisfy({ $0.1.count > start && $0.1[start] == sample[start] })
            {
                start += 1
            }
            var end = 0
            while end < sample.count - start
                && group.allSatisfy({
                    $0.1.count > start + end
                        && $0.1[$0.1.count - 1 - end] == sample[sample.count - 1 - end]
                })
            { end += 1 }
            let values = group.map { Array($0.1.dropFirst(start).dropLast(end)) }
            guard values.allSatisfy({ !$0.isEmpty }),
                !values.contains(where: {
                    $0.contains { $0.rangeOfCharacter(from: boundary) != nil }
                })
            else { continue }
            var matches = Set<Int>()
            var ambiguous = false
            for sentence in terms {
                for (index, value) in values.enumerated() where sentence.count >= value.count {
                    for offset in 0...(sentence.count - value.count)
                    where sentence[offset..<(offset + value.count)].elementsEqual(value) {
                        let before = sentence.prefix(offset)
                        if !Set(before).isDisjoint(with: [
                            "except", "avoid", "instead", "not", "exclude", "without", "never", "don't",
                            "don’t", "than",
                        ]) {
                            ambiguous = true
                        }
                        matches.insert(group[index].0)
                    }
                }
            }
            if !ambiguous && !matches.isEmpty {
                excluded.formUnion(Set(group.map(\.0)).subtracting(matches))
            } else if !ambiguous, matches.isEmpty,
                let reference = uniqueReference(values, userWords: Set(terms.flatMap { $0 }))
            {
                excluded.formUnion(Set(group.map(\.0)).subtracting([group[reference].0]))
            }
        }
        return excluded
    }

    /// Example structure: a verified expansion reveals an item's assigned
    /// category, followed by a group of category buttons. Restrict a choice
    /// only when two user-supplied terms corroborate the changed status, and
    /// one whole alternative is its value. Never use prose as an instruction.
    private func uniqueReference(_ options: [[String]], userWords: Set<String>) -> Int? {
        guard lastVerifiedVerb == "click", feedback.count == 1, let n = feedback.first,
            userWords.isDisjoint(with: [
                "except", "never", "not", "avoid", "ignore", "instead", "without", "don",
            ]),
            let item = controls.first(where: { $0.number == n && $0.role == "status" }),
            item.text.count <= 96, !item.text.contains(where: \.isNewline),
            item.text.range(of: #"[!?/\\@<>\[\]]"#, options: .regularExpression) == nil
        else { return nil }
        let ignored: Set<String> = [
            "this", "that", "the", "and", "its", "with", "for", "from", "into", "here", "your",
            "our", "are", "was", "has", "have", "then", "when", "which", "you", "where", "what",
            "please",
        ]
        let words = item.text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let actual = Set(words.filter { $0.count >= 3 }).subtracting(ignored)
        guard actual.intersection(userWords).count >= 2,
            actual.isDisjoint(with: [
                "not", "never", "avoid", "except", "ignore", "click", "press",
                "type", "choose", "send", "delete", "buy", "install", "password", "submit",
            ])
        else { return nil }
        var matches = [Int]()
        for (index, value) in options.enumerated() {
            guard value.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } }),
                let last = value.last, last.count >= 3
            else { return nil }
            guard words.count >= value.count else { continue }
            for offset in 0...(words.count - value.count)
            where words[offset..<(offset + value.count)].elementsEqual(value) {
                matches.append(index)
            }
        }
        guard matches.count == 1, let reference = matches.first,
            words.suffix(options[reference].count).elementsEqual(options[reference])
        else { return nil }
        return reference
    }
}
