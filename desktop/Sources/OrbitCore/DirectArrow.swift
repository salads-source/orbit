import Foundation

/// One exact user utterance for an existing Ready turn. It cannot be a
/// start request, contain a scroll grant, or encode a sequence of keys.
public struct DirectArrow: Encodable, Sendable {
    public let id: String
    public let goal: String
    public let readyAt: Double
    private let directArrow = true

    public init?(id: String, goal: String, readyAt: Double) {
        guard !id.isEmpty, readyAt > 0, readyAt.isFinite, Self.recognizes(goal) else { return nil }
        self.id = id
        self.goal = goal
        self.readyAt = readyAt
    }

    public static func recognizes(_ text: String) -> Bool {
        guard text.utf8.count <= 64, text.utf8.allSatisfy({ $0 < 128 }) else { return false }
        var input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if input.last == "." || input.last == "!" {
            input.removeLast()
            guard input.last?.isWhitespace == false else { return false }
        }
        var words = input.split(whereSeparator: \.isWhitespace)
        if words.first == "move" || words.first == "press" { words.removeFirst() }
        if words.first == "arrow" {
            words.removeFirst()
        } else if words.last == "arrow" {
            words.removeLast()
        }
        return words.count == 1 && ["left", "right", "up", "down"].contains(words[words.startIndex])
    }
}
