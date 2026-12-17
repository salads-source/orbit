import Foundation
import OrbitCore

/// The subset of a recorded dispatch supplied by the test supervisor.
/// Timestamps and screen coordinates come from the recorder independently.
package struct InteractionDispatch: Codable, Equatable {
    private let verb, label: String
    private let value: String?
    private let source: DecisionSource

    package init(_ permit: InteractionPermit, source: DecisionSource) {
        verb = permit.verb
        label = permit.text
        value = permit.value
        self.source = source
    }

    package static func matches(_ events: Data, approvals: [Self]) -> Bool {
        let lines = events.split(separator: 10)
        guard lines.count == approvals.count else { return false }
        let decoder = JSONDecoder()
        return zip(lines, approvals).allSatisfy { line, approval in
            (try? decoder.decode(Self.self, from: line)) == approval
        }
    }
}
