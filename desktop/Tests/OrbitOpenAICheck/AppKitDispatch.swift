import AppKit
import OrbitCore

/// A separate lab exercise with one paid task or three exact offline commands.
@MainActor final class AppKitDispatch {
    private let trial: AppKitDay
    init(live: Bool, video: Bool = false) { trial = AppKitDay(live: live, dispatch: true, video: video) }
    func run() async throws { try await trial.run() }
}

/// The time options only exist in the accessibility tree after a valid
/// ticket lookup. No real transport, booking service or user data is involved.
@MainActor final class AppKitDispatchDesk: NSObject, AppKitExercise {
    private struct Slot: Equatable {
        let depot: String
        let hour: Int
        let available: Bool
        var time: String { String(format: "%02d:00", hour) }
        var label: String { "\(depot) \(time) \(available ? "Available" : "Full")" }
        var confirmation: String { "Selected \(depot) at \(time)." }
    }
    private let window: NSWindow
    private let field = NSTextField()
    private let status = NSTextField(labelWithString: "No time selected")
    private let code, depot: String
    private let earliest = Bool.random()
    private let slots: [Slot]
    private let rehearsalChoice: Slot
    private var controls = [NSControl]()
    private var lookups = 0
    private var selections = [Slot]()

    let steps: [Action.Verb] = [.type, .click, .click]
    var fieldValue: String? { code }
    var choices: Int { slots.count }
    var writes: [Action.Verb] {
        var result: [Action.Verb] = field.stringValue.isEmpty ? [] : [.type]
        result += Array(repeating: .click, count: lookups + selections.count)
        return result
    }
    var lastPressed: String? { selections.last?.label ?? (lookups > 0 ? "Show times" : nil) }
    var correct: Bool {
        // Grade the actual event against every displayed option independently
        // of the exact label used to rehearse the offline mock.
        let eligible = slots.filter { $0.available && $0.depot == depot }
        guard field.stringValue == code, lookups == 1, selections.count == 1,
            let chosen = selections.first, eligible.contains(chosen), eligible.count == 2,
            status.stringValue == chosen.confirmation
        else { return false }
        return eligible.allSatisfy { earliest ? chosen.hour <= $0.hour : chosen.hour >= $0.hour }
    }

    override init() {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 280),
            styleMask: [.titled], backing: .buffered, defer: false)
        let labels = ["Hill", "River", "Park", "Pier", "Valley", "Tower"].shuffled()
        let site = labels[0]
        depot = site
        let prefix = ["Elm", "Palm", "Iris", "Oak", "Ash"].randomElement() ?? "Elm"
        code = prefix + String(Int.random(in: 100...999))
        // Two valid options compete. Both a full slot and an option at
        // another depot beat the requested time if a constraint is missed.
        let hours = (6...21).shuffled().prefix(5).sorted()
        let open = [
            Slot(depot: site, hour: hours[1], available: true),
            Slot(depot: site, hour: hours[3], available: true),
        ]
        rehearsalChoice = open[earliest ? 0 : 1]
        slots =
            (open + [
                Slot(depot: site, hour: hours[earliest ? 0 : 4], available: false),
                Slot(depot: labels[1], hour: hours[earliest ? 0 : 4], available: true),
                Slot(depot: labels[1], hour: hours[2], available: false),
            ]).shuffled()
        super.init()
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        field.placeholderString = "Pickup code"
        field.cell?.setAccessibilityLabel("Pickup code")
        let lookup = NSButton(title: "Show times", target: self, action: #selector(showTimes))
        install([field, lookup, status], prefix: "pickup")
    }

    private func install(_ items: [NSControl], prefix: String) {
        controls.forEach { $0.removeFromSuperview() }
        controls = items
        for (index, control) in items.enumerated() {
            control.frame = NSRect(x: 16, y: 238 - index * 35, width: 428, height: 26)
            control.cell?.setAccessibilityIdentifier("\(prefix)-\(index)")
            window.contentView?.addSubview(control)
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @objc private func showTimes() {
        lookups += 1
        guard lookups == 1, field.stringValue == code else { return }
        let buttons = slots.map { slot in
            NSButton(title: slot.label, target: self, action: #selector(selectTime(_:)))
        }
        install([NSTextField(labelWithString: "Pickup options")] + buttons + [status], prefix: "slot")
    }

    @objc private func selectTime(_ sender: NSButton) {
        guard let index = controls.firstIndex(where: { $0 === sender }),
            slots.indices.contains(index - 1)
        else { return }
        let slot = slots[index - 1]
        selections.append(slot)
        status.stringValue = slot.available ? slot.confirmation : "That time is full."
    }

    func goal(live: Bool) -> String {
        if live {
            let order = earliest ? "earliest" : "latest"
            return "Type \(code) into Pickup code, click Show times, then click the \(order) "
                + "available option at \(depot). Check the selection."
        }
        switch writes.count {
        case 0: return "Type \(code) into Pickup code."
        case 1: return "Click Show times."
        default: return "Click \(rehearsalChoice.label)."
        }
    }

    func inspect() throws -> AppKitFrame {
        guard lookups <= 1, selections.count <= 1,
            field.stringValue == code || (lookups == 0 && field.stringValue.isEmpty)
        else { throw OrbitOpenAICheck.Failure.evidence }
        if lookups == 0 {
            return try AppKitFrame(
                window: window, prefix: "pickup", controls: controls,
                expected: [
                    field.stringValue.isEmpty ? "Pickup code" : code, "Show times", "No time selected",
                ])
        }
        let notice = selections.first.map { $0.available ? $0.confirmation : "That time is full." }
        return try AppKitFrame(
            window: window, prefix: "slot", controls: controls,
            expected: ["Pickup options"] + slots.map(\.label) + [notice ?? "No time selected"])
    }

    /// This is the test-owned, never-presented content view. Refuse to
    /// record a real window, unrelated views or any unrecognised control.
    func bitmap() throws -> NSBitmapImageRep {
        _ = try inspect()
        guard !window.isVisible, let content = window.contentView,
            content.subviews.count == controls.count,
            zip(content.subviews, controls).allSatisfy({ $0 === $1 }),
            let pixels = content.bitmapImageRepForCachingDisplay(in: content.bounds)
        else { throw OrbitOpenAICheck.Failure.target }
        content.layoutSubtreeIfNeeded()
        content.cacheDisplay(in: content.bounds, to: pixels)
        return pixels
    }
}
