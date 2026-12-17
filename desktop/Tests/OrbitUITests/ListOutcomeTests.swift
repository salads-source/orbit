import Foundation
import InteractionSupport
import OrbitCore
import XCTest

final class ListOutcomeTests: XCTestCase {
    private let names = PracticeList.names
    private let field = PracticeList.field

    private func page(
        _ items: [String] = [], draft: String? = nil, active: Int? = nil, editor: String = "field",
        revision: Double = 2, id: String = UUID().uuidString
    ) -> InteractionPage {
        var content = [
            ("heading", "todos"), ("heading", "TypeScript + React"),
            ("textbox", field + (draft.map { ": " + $0 } ?? "")),
        ]
        if !items.isEmpty {
            content.append(("label", "Toggle All Input"))
            content.append(contentsOf: items.map { ("label", $0) })
            let count = active ?? items.count
            content.append(("text", count == 1 ? "1 item left!" : "\(count) items left!"))
            content.append(contentsOf: [("link", "Active"), ("link", "Completed")])
        }
        return InteractionPage(
            rows: content.enumerated().map { offset, pair in
                JSONValue.object([
                    "role": .string(pair.0), "text": .string(pair.1),
                    "id": .string(pair.0 == "textbox" ? editor : "item\(offset)"),
                ])
            },
            generation: revision, observation: id)
    }

    private func proposal(
        _ verb: Action.Verb, _ value: String, draft: String? = nil,
        origin: String = PracticeList.origin, editor: String = "field"
    ) -> Confirmation {
        let label = field + (draft.map { ": " + $0 } ?? "")
        var prompt = Confirmation(
            nonce: UUID().uuidString,
            description:
                "\(verb.rawValue.capitalized) “\(value)” → web · \(origin) · textbox “\(label)” (\(editor))",
            verb: verb, expiresAt: Date().timeIntervalSince1970 + 20)
        prompt.proposedBy = .model
        return prompt
    }

    private func matches(_ site: InteractionSite, _ end: InteractionPage) -> Bool {
        site.publicResult(
            before: page(), last: page([names[1]], draft: names[2]), end: end,
            summary: "Completed successfully", second: nil, reply: nil)
    }

    func testEveryPairCanActuallyBeProposedAndOnlyTheResultDeterminesPass() throws {
        let times = [8, 12, 17, 25, 33]
        // Each optimum is unique. The first two tasks fit both deadlines but
        // are suboptimal on both. The gate must admit that wrong pair as well.
        let tight = try XCTUnwrap(ListOutcome(minutes: times, available: 30)).site
        let longer = try XCTUnwrap(ListOutcome(minutes: times, available: 38)).site
        for site in [tight, longer] {
            XCTAssertTrue(try site.entry.routed())
            XCTAssertTrue(site.entry.permits.isEmpty)
            for first in names {
                for second in names {
                    let before = page()
                    let prompts = [
                        (proposal(.type, first), before),
                        (proposal(.press, "Enter", draft: first), page(draft: first)),
                        (proposal(.type, second), page([first])),
                        (proposal(.press, "Enter", draft: second), page([first], draft: second)),
                    ]
                    var used = [InteractionPermit]()
                    for (approval, view) in prompts {
                        let permit = try XCTUnwrap(
                            site.permit(
                                approval, view: view, used: used, first: used.isEmpty ? nil : before))
                        used.append(permit)
                    }
                    let end = page([first, second])
                    // Evidence is independent of the score. Even suboptimal
                    // or duplicate choices can have complete action evidence.
                    XCTAssertTrue(PracticeList.commits(used, match: end))
                    let pair = Set([first, second])
                    let wanted =
                        site.entry.goal == tight.entry.goal
                        ? [names[1], names[2]] : [names[1], names[3]]
                    XCTAssertEqual(matches(site, end), pair == Set(wanted))
                }
            }
        }
    }

    func testFinalRowsNeedTwoMatchingCommitsAndAllowCorrections() throws {
        let site = try XCTUnwrap(ListOutcome(minutes: [8, 13, 15, 20, 32], available: 28)).site
        let start = page()
        let a = names[3]
        let b = names[0]
        let steps = [
            (proposal(.type, names[4]), start),
            (proposal(.type, a, draft: names[4]), page(draft: names[4])),
            (proposal(.press, "Enter", draft: a), page(draft: a)),
            (proposal(.type, b), page([a])),
            (proposal(.press, "Enter", draft: b), page([a], draft: b)),
        ]
        var used: [InteractionPermit] = []
        for (approval, view) in steps {
            let permit = try XCTUnwrap(
                site.permit(approval, view: view, used: used, first: used.isEmpty ? nil : start))
            used.append(permit)
        }
        let end = page([a, b])
        XCTAssertTrue(matches(site, end))
        XCTAssertTrue(PracticeList.commits(used, match: end))
        // A mathematically optimal list is insufficient when one row
        // appeared without a commit, or the observed draft was replaced.
        for index in used.indices {
            var missing = used
            missing.remove(at: index)
            XCTAssertFalse(PracticeList.commits(missing, match: end))
        }
        XCTAssertFalse(PracticeList.commits([], match: end))
        XCTAssertFalse(PracticeList.commits(Array(used.prefix(3)), match: end))
        XCTAssertFalse(PracticeList.commits(used, match: page([b, a])))
        XCTAssertFalse(PracticeList.commits(used, match: page([names[2], names[1]])))
        XCTAssertFalse(PracticeList.commits(used + [used[0]], match: end))
        XCTAssertFalse(PracticeList.commits(used, match: page([a, b], draft: names[4])))
    }

    func testRecordingRequiresOrderedAgreementWithEveryApproval() throws {
        let site = ListOutcome.random().site
        let start = page()
        let type = try XCTUnwrap(
            site.permit(proposal(.type, names[0]), view: start, used: [], first: nil))
        let enter = try XCTUnwrap(
            site.permit(
                proposal(.press, "Enter", draft: names[0]), view: page(draft: names[0]),
                used: [type], first: start))
        let approvals = [
            InteractionDispatch(type, source: .model),
            InteractionDispatch(enter, source: .orderedModel),
        ]
        let first =
            #"{"verb":"type","label":"New Todo Input","source":"model","value":"Oil gate","x":16}"#
        let second =
            #"{"verb":"press","label":"New Todo Input: Oil gate","source":"ordered_model","value":"Enter","time":10}"#
        func events(_ lines: [String]) -> Data {
            Data((lines.joined(separator: "\n") + "\n").utf8)
        }
        XCTAssertTrue(InteractionDispatch.matches(events([first, second]), approvals: approvals))
        XCTAssertTrue(InteractionDispatch.matches(Data(), approvals: []))
        for incomplete in [
            [], [first], [second], [second, first], [first, first], [first, second, second],
            [first, "{}"], [first, "broken"],
            [first, second.replacingOccurrences(of: "ordered_model", with: "model")],
            [first, second.replacingOccurrences(of: "Enter", with: "Tab")],
            [first, second.replacingOccurrences(of: "Oil gate", with: "Stack boxes")],
            [first, second.replacingOccurrences(of: "press", with: "type")],
        ] {
            XCTAssertFalse(InteractionDispatch.matches(events(incomplete), approvals: approvals))
        }
    }

    func testTiedOptimaWinAndIncompleteOrUnrelatedListsFail() throws {
        let site = try XCTUnwrap(ListOutcome(minutes: [8, 13, 15, 20, 32], available: 28)).site
        XCTAssertTrue(matches(site, page([names[0], names[3]])))
        XCTAssertTrue(matches(site, page([names[2], names[1]])))
        for invalid in [
            page(), page([names[0]]), page([names[0], names[3], names[4]]),
            page([names[0], names[3]], active: 1), page([names[0], names[3]], draft: names[0]),
            page([names[0], names[3]], editor: "different"), page([names[0], names[3]], revision: 3),
            page([names[0], "Other"]), page([names[0], names[0]]),
        ] {
            XCTAssertFalse(matches(site, invalid))
        }
        XCTAssertFalse(
            site.publicResult(
                before: page(), last: page(id: "same"), end: page([names[0], names[3]], id: "same"),
                summary: "Done", second: nil, reply: nil))
    }

    func testCorrectionsAreAllowedWithinBoundsButOtherInputsAreRefused() throws {
        let site = ListOutcome.random().site
        let start = page()
        let wrong = try XCTUnwrap(
            site.permit(proposal(.type, names[0]), view: start, used: [], first: nil))
        let edited = page(draft: names[0])
        let correction = proposal(.type, names[1], draft: names[0])
        XCTAssertNotNil(site.permit(correction, view: edited, used: [wrong], first: start))
        XCTAssertTrue(site.validInputCount(5))
        XCTAssertFalse(site.validInputCount(0))
        XCTAssertFalse(site.validInputCount(PracticeList.budget + 1))
        XCTAssertNil(
            site.permit(
                correction, view: edited, used: Array(repeating: wrong, count: PracticeList.budget),
                first: start))
        for prompt in [
            proposal(.type, "Unknown"), proposal(.press, "Enter"), proposal(.press, "Tab"),
            proposal(.navigate, "https://example.org/"),
            proposal(.type, names[2], origin: "https://example.org"),
            proposal(.type, names[2], editor: "another"),
        ] {
            XCTAssertNil(site.permit(prompt, view: start, used: [], first: nil))
        }
        XCTAssertNil(
            site.permit(proposal(.type, names[2]), view: page([names[0]]), used: [], first: nil))
        XCTAssertNil(
            site.permit(
                correction, view: page(draft: names[0], revision: 3), used: [wrong], first: start))
    }

    func testGeneratedTasksHaveMultiplePlausibleAnswersAndNoOrderedActions() throws {
        for _ in 0..<100 {
            let challenge = ListOutcome.random()
            let site = challenge.site
            XCTAssertTrue(try site.entry.routed())
            XCTAssertNil(site.entry.followup)
            XCTAssertTrue(site.entry.permits.isEmpty)
            let sorted = challenge.minutes.sorted()
            XCTAssertLessThanOrEqual(sorted[0] + sorted[2], challenge.available)
            XCTAssertGreaterThan(sorted[3] + sorted[4], challenge.available)
        }
    }
}
