import Foundation
import OrbitCore

/// A usage count cannot identify the source of a particular proposed input.
/// Check the engine's attribution before approval and count only events that
/// actually reached the recorder. Receipts and task grading are separate.
struct TrialAttribution {
    let count: Int
    let ordered: Int

    private struct Event: Decodable {
        let source: DecisionSource?
    }

    static func requirePlanner(_ source: DecisionSource?) throws {
        guard source == .model || source == .orderedModel else {
            throw OrbitOpenAICheck.Failure.approval
        }
    }

    init(events: Data, live: Bool) throws {
        let lines = events.split(separator: 10)
        count = lines.count
        var constrained = 0
        let decoder = JSONDecoder()
        for line in lines {
            let event = try decoder.decode(Event.self, from: line)
            if live { try Self.requirePlanner(event.source) }
            if event.source == .orderedModel { constrained += 1 }
        }
        ordered = constrained
    }

    var proposals: String {
        guard count > 0 else { return "No input attempt was recorded." }
        var text =
            count == 1
            ? "One input attempt came from a model proposal."
            : "\(count) input attempts came from model proposals."
        if ordered == count {
            text += " Orbit constrained each proposal to the next requested step."
        } else if ordered > 0 {
            text += " For \(ordered) of these, Orbit constrained the model to the next requested step."
        }
        return text
    }

    var scripted: String {
        if count == 0 { return "The script stopped before any input was recorded." }
        return count == 1
            ? "One input attempt came from a scripted command."
            : "\(count) input attempts came from scripted commands."
    }
}

#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    extension TrialAttribution {
        /// Exercise the live approval rule on synthetic evidence only.
        static func checkOffline() throws {
            let empty = try Self(events: Data(), live: true)
            let mixed = try Self(
                events: Data("{\"source\":\"model\"}\n{\"source\":\"ordered_model\"}\n".utf8),
                live: true)
            guard empty.count == 0, empty.ordered == 0, mixed.count == 2, mixed.ordered == 1,
                mixed.proposals.contains("constrained")
            else { throw OrbitOpenAICheck.Failure.evidence }
            let denied: [DecisionSource?] = [
                nil, .mock, .command, .workflow, .verifier, .apple, .startup, .cues, .other,
            ]
            for source in denied {
                let record = try JSONEncoder().encode(["source": source])
                guard (try? Self(events: record, live: true)) == nil else {
                    throw OrbitOpenAICheck.Failure.evidence
                }
            }
        }
    }
#endif
