import Foundation

/// Randomized synthetic office data. Only the two source texts and the
/// command belong in requests. The grading data stays with the test driver.
public struct OfficeDay: Sendable {
    public static let filename = "Workshop roster.csv"
    private let people = Array(["Nora", "Malik", "Hugo", "Iris"].shuffled().prefix(3))
    private var workshops = ["Drawing", "Weaving", "Pottery"].shuffled()
    private let rooms = ["Juniper", "Cedar", "Hawthorn"].shuffled()
    private let days = ["Tuesday", "Wednesday", "Thursday"].shuffled()
    private let person = Int.random(in: 0..<3)
    private let schedule = ["Drawing", "Weaving", "Pottery"].shuffled()

    public init() {}

    public var roster: String {
        (["Attendee,Workshop,Old room"]
            + people.indices.map {
                "\(people[$0]),\(workshops[$0]),Birch"
            }).joined(separator: "\n")
    }

    public var notice: String {
        let lines = schedule.indices.map {
            "<p>\(schedule[$0]) meets on \(days[$0]) in \(rooms[$0]) Room.</p>"
        }.joined()
        return "<!doctype html><title>Studio</title><h1>Revised workshop notice</h1>\(lines)"
    }

    public func command(_ url: String) -> String {
        "Read my workshop roster file on this Mac and the revised workshop notice at \(url), then draft a short message to \(people[person]) naming their workshop and its new room and day."
    }

    public mutating func changeAssignment() {
        workshops.swapAt(person, (person + 1) % people.count)
    }

    public var expected: [String] {
        let course = workshops[person]
        let slot = schedule.firstIndex(of: course)!
        return [people[person], course, rooms[slot], days[slot]]
    }

    /// Merely quoting all the rows cannot satisfy this check. The obsolete
    /// room, competing assignments and uncertainty all count as a miss.
    public func grade(_ draft: String) -> Bool {
        gradeReason(draft) == "passed"
    }

    func gradeReason(_ draft: String) -> String {
        let words = Set(draft.lowercased().split { !$0.isLetter }.map(String.init))
        let required = Set(expected.map { $0.lowercased() })
        let choices =
            people + workshops + rooms + days + ["Monday", "Friday", "Saturday", "Sunday", "Birch"]
        let disallowed = Set(choices.map { $0.lowercased() }).subtracting(required)
        guard words.isDisjoint(with: disallowed) else { return "conflicting_facts" }
        guard words.isSuperset(of: required) else { return "missing_fact" }
        guard words.isDisjoint(with: ["maybe", "unknown", "unclear", "sent", "not", "unsure"]),
            !draft.contains("["), !draft.contains("://"), !draft.contains("@")
        else { return "uncertain_or_external" }
        return "passed"
    }
}
