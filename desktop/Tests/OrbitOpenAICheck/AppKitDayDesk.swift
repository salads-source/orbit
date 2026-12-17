import AppKit
import InteractionSupport
import OrbitCore

/// A fresh in-process archive exercise. Only the controls below can supply
/// observations or receive input. Never order or activate this window.
@MainActor final class AppKitDayDesk: NSObject, AppKitExercise {
    typealias Failure = OrbitOpenAICheck.Failure
    static let target = FixtureChannel.target
    private struct Assignment {
        let record, drawer: String
        var label: String { "\(record) records belong in drawer \(drawer)." }
    }

    private let window: NSWindow
    private let records: [Assignment]
    private let ticket: Assignment
    private let drawers: [String]
    private var controls = [NSControl]()
    private let status = NSTextField(labelWithString: "Ready to file one record")
    private var pressed = [String]()
    let steps: [Action.Verb] = [.click]
    let fieldValue: String? = nil
    var writes: [Action.Verb] { pressed.map { _ in .click } }
    var lastPressed: String? { pressed.last.map(button) }
    var choices: Int { drawers.count }
    var correct: Bool {
        pressed == [ticket.drawer] && status.stringValue == confirmation(ticket.drawer)
    }

    override init() {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 380),
            styleMask: [.titled], backing: .buffered, defer: false)
        // The requested record, mapping and button positions vary independently.
        // One drawer has no assignment at all.
        let names = ["Botany", "Ceramics", "Geology", "Textiles", "History", "Maps"].shuffled()
        let bins = ["Amber", "Cobalt", "Lilac", "Slate", "Jade", "Indigo", "Copper"].shuffled()
        let rows = zip(names, bins).prefix(4).map { Assignment(record: $0, drawer: $1) }
        records = rows
        ticket = rows[Int.random(in: rows.indices)]
        drawers = bins.prefix(rows.count + 1).shuffled()
        super.init()
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        for row in records { add(NSTextField(labelWithString: row.label)) }
        for drawer in drawers {
            add(NSButton(title: button(drawer), target: self, action: #selector(file(_:))))
        }
        add(status)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func add(_ control: NSControl) {
        let index = controls.count
        control.frame = NSRect(x: 18, y: 340 - index * 35, width: 404, height: 26)
        control.cell?.setAccessibilityIdentifier("desk-\(index)")
        controls.append(control)
        window.contentView?.addSubview(control)
    }

    private func button(_ drawer: String) -> String { "File in \(drawer)" }
    private func confirmation(_ drawer: String) -> String { "Record filed in drawer \(drawer)." }

    func goal(live: Bool) -> String {
        if !live { return "Click \(button(ticket.drawer))." }
        return "Click the button for the drawer assigned to \(ticket.record) records. "
            + "Check the filing confirmation."
    }

    @objc private func file(_ sender: NSButton) {
        guard let index = controls.firstIndex(where: { $0 === sender }),
            drawers.indices.contains(index - records.count)
        else { return }
        let drawer = drawers[index - records.count]
        pressed.append(drawer)
        status.stringValue = confirmation(drawer)
    }

    func inspect() throws -> AppKitFrame {
        guard pressed.count <= 1 else { throw Failure.evidence }
        let expected =
            records.map(\.label) + drawers.map(button)
            + [pressed.first.map(confirmation) ?? "Ready to file one record"]
        return try AppKitFrame(window: window, prefix: "desk", controls: controls, expected: expected)
    }
}
