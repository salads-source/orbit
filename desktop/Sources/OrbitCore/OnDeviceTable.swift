import Foundation

/// Local arithmetic for a small, rectangular table in an authorised view.
/// Only create conditional hints from one explicit bound, never from a number
/// found in a page. The planner still interprets the user's requested column.
enum VisibleTable {
    struct Quantity: Comparable, Sendable {
        enum Unit: Int { case number, clock }
        let unit: Unit
        let value: Int

        init?(_ text: String) {
            let raw = text.trimmingCharacters(in: .whitespaces)
            if raw.wholeMatch(of: /-?[0-9]{1,12}/) != nil, let number = Int(raw) {
                unit = .number
                value = number
            } else if raw.wholeMatch(of: /(?:[01]?[0-9]|2[0-3]):[0-5][0-9]/) != nil {
                let pair = raw.split(separator: ":").compactMap { Int($0) }
                guard pair.count == 2 else { return nil }
                unit = .clock
                value = pair[0] * 60 + pair[1]
            } else {
                return nil
            }
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.unit.rawValue, lhs.value) < (rhs.unit.rawValue, rhs.value)
        }
    }

    struct Bound {
        let threshold: Quantity
        let comparison: String
        let literal: String

        init?(_ input: String) {
            let words = input.lowercased()
            // Whole literal only. A decimal, unit suffix, interval, formatted
            // number or AM/PM time is outside this conservative grammar.
            let pattern =
                /(?:\b(at least|at most|no more than|no less than|more than|less than|fewer than|greater than|over|under|above|below|before|after)\s+|(>=|<=|≥|≤|>|<)\s*)(-?(?:[0-9]{1,2}:[0-9]{2}|[0-9]{1,12}))(?![\w%:]|[.,\-][0-9]|\s*(?:am|pm)\b)/
            let matches = words.matches(of: pattern)
            guard matches.count == 1, let match = matches.first,
                let op = match.output.1 ?? match.output.2,
                let value = Quantity(String(match.output.3))
            else { return nil }
            switch op {
            case "at least", "no less than", ">=", "≥": comparison = "≥"
            case "at most", "no more than", "<=", "≤": comparison = "≤"
            case "more than", "greater than", "over", "above", "after", ">": comparison = ">"
            case "less than", "fewer than", "under", "below", "before", "<": comparison = "<"
            default: return nil
            }
            threshold = value
            literal = String(match.output.3)
        }

        func includes(_ candidate: Quantity) -> Bool {
            guard candidate.unit == threshold.unit else { return false }
            switch comparison {
            case "≥": return candidate >= threshold
            case "≤": return candidate <= threshold
            case ">": return candidate > threshold
            case "<": return candidate < threshold
            default: return false
            }
        }
    }

    struct Column {
        let index: Int
        let values: [Quantity]
    }

    static func columns(_ grid: [[LocalInput.Control]]) -> [Column] {
        guard let header = grid.first, (3...17).contains(grid.count),
            grid.allSatisfy({ $0.count == header.count })
        else { return [] }
        return header.indices.compactMap { index in
            let values = grid.dropFirst().compactMap { Quantity($0[index].text) }
            guard values.count == grid.count - 1, let first = values.first,
                values.allSatisfy({ $0.unit == first.unit })
            else { return nil }
            return Column(index: index, values: values)
        }
    }

    static func order(_ column: Column, rows: [Int]) -> String {
        let order = Dictionary(grouping: rows, by: { column.values[$0].value })
        return order.keys.sorted().compactMap { key in
            order[key]?.map { "row \($0 + 1)" }.joined(separator: " = ")
        }.joined(separator: " < ")
    }

    static func hints(_ grid: [[LocalInput.Control]], bound: Bound) -> [String] {
        let columns = columns(grid)
        let comparable = columns.filter { $0.values.first?.unit == bound.threshold.unit }
        guard comparable.count == 1, let filter = comparable.first else { return [] }
        let qualified = filter.values.indices.filter { bound.includes(filter.values[$0]) }
        guard qualified.count < filter.values.count else { return [] }
        let indices = qualified.map { String($0 + 1) }.joined(separator: ", ")
        let caption =
            "If column #\(grid[0][filter.index].number) \(bound.comparison) \(bound.literal), eligible visible rows: "
        guard !qualified.isEmpty else { return [caption + "none."] }
        var result = [caption + indices + ". Exclude the other rows from this comparison."]
        for column in columns {
            let number = grid[0][column.index].number
            result.append(
                "Ascending among these rows for column #\(number): " + order(column, rows: qualified))
        }
        return result
    }
}

extension LocalInput {
    static func orderedColumns(_ grid: [[Control]]) -> [String] {
        VisibleTable.columns(grid).compactMap { column in
            guard Set(column.values.map(\.value)).count > 1 else { return nil }
            return "Ascending order for column #\(grid[0][column.index].number): "
                + VisibleTable.order(column, rows: Array(column.values.indices))
        }
    }

    var completeTable: [[Control]]? {
        answeringFromRead ? Self.singleTable(controls) : nil
    }

    static func singleTable(_ controls: [Control]) -> [[Control]]? {
        guard let start = controls.firstIndex(where: { $0.role == "columnheader" }),
            !controls.prefix(start).contains(where: {
                ["cell", "gridcell", "rowheader"].contains($0.role)
            }),
            let grid = Self.alignedGrid(controls[start...]),
            !controls.dropFirst(start + grid.reduce(0, { $0 + $1.count })).contains(where: {
                ["cell", "gridcell", "columnheader", "rowheader"].contains($0.role)
            })
        else { return nil }
        return grid
    }

    var tableHints: [String] {
        guard let grid = completeTable, let bound = VisibleTable.Bound(instruction) else { return [] }
        return VisibleTable.hints(grid, bound: bound)
    }
}
