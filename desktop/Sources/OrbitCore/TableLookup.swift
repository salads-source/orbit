import Foundation

#if canImport(FoundationModels) && compiler(>=6.3)
    import FoundationModels
#endif

/// A read-only table operator. The model identifies the comparison, ranking
/// and requested field. Swift performs arithmetic on visible cells and returns
/// a literal value only when a single row remains. There are no sheet writes,
/// formulas, paths, selectors, model-supplied values or script expressions.
struct TableLookup {
    let header: [LocalInput.Control]
    let rows: [[LocalInput.Control]]
    let limit: VisibleTable.Quantity
    let literal: String
    let constrained: VisibleTable.Column
    let ordered: [VisibleTable.Column]
    let operators: [String]
    let fields: [String]

    init?(_ view: LocalInput) {
        guard let grid = view.completeTable, let title = grid.first,
            view.instruction.range(
                of:
                    #"\b(?:first|last|fastest|slowest|highest|lowest|largest|smallest|least|greatest|most|earliest|latest|cheapest|shortest|longest|maximum|minimum|soonest)\b"#,
                options: [.regularExpression, .caseInsensitive]) != nil,
            Set(title.map { $0.text.lowercased() }).count == title.count,
            title.allSatisfy({ !$0.text.isEmpty && $0.text.count <= 60 })
        else { return nil }
        let inputs = view.instruction.matches(
            of:
                /(?:^|[^\w.,:\-])([0-9]{1,2}:[0-9]{2}|-?[0-9]{1,12})(?![\w%:]|[.,\-][0-9]|\s*(?:[aApP][mM])\b)/
        )
        guard inputs.count == 1, let input = inputs.first,
            let limit = VisibleTable.Quantity(String(input.output.1))
        else { return nil }
        let columns = VisibleTable.columns(grid)
        let eligible = columns.filter { $0.values.first?.unit == limit.unit }
        guard eligible.count == 1, let constrained = eligible.first else { return nil }
        let others = columns.filter { $0.index != constrained.index }
        guard !others.isEmpty else { return nil }
        self.limit = limit
        self.constrained = constrained
        literal = String(input.output.1)
        header = title
        let wanted = Self.requestedField(view.instruction, headers: title)
        fields = (wanted.map { [$0] } ?? title).map { "#\($0.number)" }
        ordered = others
        rows = Array(grid.dropFirst())
        if let known = VisibleTable.Bound(view.instruction) {
            operators = [known.comparison]
        } else if view.instruction.range(
            of: #"\b[0-9]+(?:\s+[\p{L}-]+){0,2}\s+or (?:more|above|greater|higher)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            operators = ["≥"]
        } else if view.instruction.range(
            of: #"\b[0-9]+(?:\s+[\p{L}-]+){0,2}\s+or (?:less|below|fewer|lower)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            operators = ["≤"]
        } else {
            operators = ["≥", "≤", ">", "<", "="]
        }
    }

    /// A request for just one literal column can narrow the projection, but
    /// a word shared by multiple column names cannot select between them.
    private static func requestedField(_ text: String, headers: [LocalInput.Control]) -> LocalInput
        .Control?
    {
        func terms(_ text: String) -> [String] {
            text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        }
        let request = terms(text)
        var termsOfInterest = Set<String>()
        for (index, word) in request.enumerated() {
            if ["only", "alone"].contains(word), index > 0 {
                termsOfInterest.insert(request[index - 1])
            }
            if ["just", "only", "return", "provide", "report"].contains(word) {
                let following = request.dropFirst(index + 1).drop {
                    ["a", "an", "the", "its", "their"].contains($0)
                }
                if let next = following.first { termsOfInterest.insert(next) }
            }
        }
        let chosen = headers.filter {
            guard let last = terms($0.text).last else { return false }
            return termsOfInterest.contains(last)
        }
        return chosen.count == 1 ? chosen.first : nil
    }

    private func orderName(_ column: VisibleTable.Column, ascending: Bool) -> String {
        let unit = column.values.first?.unit == .clock
        let label = ascending ? (unit ? "earliest" : "minimum") : (unit ? "latest" : "maximum")
        return "\(label) of #\(header[column.index].number)"
    }

    var orders: [String] {
        ordered.flatMap { [orderName($0, ascending: true), orderName($0, ascending: false)] }
    }

    private static let relations = [
        "≥": "minimum required", "≤": "maximum allowed", "<": "strictly less than",
        ">": "strictly greater than", "=": "exactly equal",
    ]

    func symbol(_ meaning: String) -> String? {
        operators.first { Self.relations[$0] == meaning }
    }

    /// Deliberately decline ties or masked fields. Model prose cannot
    /// substitute for a missing, ambiguous or out-of-scope cell.
    func select(relation: String, order: String, field: String) -> String? {
        guard operators.contains(relation), fields.contains(field),
            let index = orders.firstIndex(of: order),
            let target = header.firstIndex(where: { "#\($0.number)" == field })
        else { return nil }
        let source = ordered[index / 2].values
        let qualified = rows.indices.filter {
            let value = constrained.values[$0]
            switch relation {
            case "≥": return value >= limit
            case "≤": return value <= limit
            case ">": return value > limit
            case "<": return value < limit
            case "=": return value == limit
            default: return false
            }
        }
        let values = qualified.map { source[$0] }
        guard let best = index.isMultiple(of: 2) ? values.min() : values.max() else { return nil }
        let matches = qualified.filter { source[$0] == best }
        guard matches.count == 1, let row = matches.first else { return nil }
        let value = rows[row][target].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 160, !value.localizedCaseInsensitiveContains("[redacted]"),
            !value.contains(where: \.isNewline)
        else { return nil }
        return value
    }
}

#if canImport(FoundationModels) && compiler(>=6.3)
    @available(macOS 26.4, *)
    extension TableLookup {
        var schema: DynamicGenerationSchema {
            typealias Shape = DynamicGenerationSchema
            return Shape(
                name: "TableLookup",
                properties: [
                    .init(
                        name: "relation",
                        description:
                            "Is \(literal) a minimum requirement, a maximum, or another condition on column #\(header[constrained.index].number)? Use other for a different question.",
                        schema: Shape(
                            name: "Comparison",
                            anyOf: operators.compactMap { Self.relations[$0] } + ["other"])),
                    .init(
                        name: "order",
                        description: "Choose how to rank the matching rows.",
                        schema: Shape(name: "Ranking", anyOf: orders)),
                    .init(
                        name: "field",
                        description:
                            "The COLUMN HEADER number of the requested answer, not a data cell.",
                        schema: Shape(name: "Column", anyOf: fields)),
                    .init(
                        name: "message",
                        description:
                            "For other only, answer the question using visible evidence. Otherwise leave empty.",
                        schema: Shape(type: String.self)),
                ])
        }
    }
#endif
