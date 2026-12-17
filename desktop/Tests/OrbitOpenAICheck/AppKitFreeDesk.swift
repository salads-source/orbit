#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import AppKit
    import InteractionSupport
    import OrbitAccessibility
    import OrbitCore

    /// A private, never-presented NSWindow with its own action targets. Every
    /// visible field and button remains available in every state. In particular
    /// there is no workflow index, form completion gate or answer-aware validation.
    @MainActor final class AppKitFreeDesk: NSObject {
        typealias Failure = OrbitOpenAICheck.Failure
        typealias Draft = AppKitFreeInventory.Draft

        private let window: NSWindow
        private let inventory = AppKitFreeInventory()
        private let code = NSTextField(), copies = NSTextField(), desk = NSTextField()
        private let rows = (0..<4).map { _ in NSTextField(labelWithString: "Choose a branch") }
        private let status = NSTextField(labelWithString: "No branch, priority or transport selected")
        private let notice = NSTextField(labelWithString: "Draft not saved")
        private var controls = [NSControl]()
        private var roles = [String]()
        private var branch = "", priority = "", transport = ""
        private var firstSaved: Draft?
        private var saved: Draft?
        private(set) var saveCount = 0
        private var lastButton: NSButton?
        private var presses = 0
        private(set) var writes = [Action.Verb]()
        var goal: String { inventory.goal }
        private var draft: Draft {
            Draft(
                branch: branch, priority: priority, transport: transport,
                code: code.stringValue, copies: copies.stringValue, destination: desk.stringValue)
        }

        // These checks are read only by the grader and recording summary. No
        // answer, correctness flag or hint is shown to the planner.
        var firstSaveCorrect: Bool? { firstSaved.map(inventory.matches) }
        var finalSaveCorrect: Bool? { saved.map(inventory.matches) }

        var grade: String {
            let result = inventory.grade(saved ?? Draft())
            let first = firstSaveCorrect.map(String.init) ?? "na"
            let final = finalSaveCorrect.map(String.init) ?? "na"
            return "saved=\(saved != nil) current=\(saved == draft) item=\(result.item) "
                + "amount=\(result.amount) delivery=\(result.delivery) saves=\(saveCount) "
                + "first_save_correct=\(first) final_save_correct=\(final)"
        }
        var correct: Bool {
            guard let saved, saved == draft, notice.stringValue == confirmation(saved) else {
                return false
            }
            return inventory.matches(saved)
        }

        override init() {
            _ = NSApplication.shared
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 606),
                styleMask: [.titled], backing: .buffered, defer: false)
            super.init()
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            for name in inventory.branches {
                button("View \(name)", role: "branch")
            }
            add(status)
            rows.forEach { add($0) }
            let fields = [
                (code, "Catalog code", "code"), (copies, "Copies", "quantity"),
                (desk, "Receiving desk", "destination"),
            ]
            for (field, label, role) in fields.shuffled() {
                field.placeholderString = label
                field.cell?.setAccessibilityLabel(label)
                add(NSTextField(labelWithString: label))
                add(field, role: role)
            }
            for name in inventory.priorities { button(name, role: "priority") }
            for name in inventory.transports { button(name, role: "transport") }
            for name in ["Save local draft", "Clear fields"].shuffled() {
                button(name, role: name == "Clear fields" ? "clear" : "save")
            }
            add(notice)
            window.contentView?.layoutSubtreeIfNeeded()
        }

        private func add(_ control: NSControl, role: String = "label") {
            let index = controls.count
            control.frame = NSRect(x: 16, y: 566 - index * 27, width: 588, height: 24)
            control.cell?.setAccessibilityIdentifier("stock-\(index)")
            window.contentView?.addSubview(control)
            controls.append(control)
            roles.append(role)
        }

        private func button(_ label: String, role: String) {
            add(NSButton(title: label, target: self, action: #selector(pressed(_:))), role: role)
        }

        private func confirmation(_ snapshot: Draft) -> String {
            "Saved locally · \(snapshot.branch) · \(snapshot.code) · \(snapshot.copies) copies · "
                + "\(snapshot.priority) · \(snapshot.transport) · \(snapshot.destination)"
        }

        @objc private func pressed(_ sender: NSButton) {
            guard let index = controls.firstIndex(where: { $0 === sender }) else { return }
            switch roles[index] {
            case "branch":
                branch = String(sender.title.dropFirst("View ".count))
                guard let items = inventory.records[branch], items.count == rows.count else { return }
                for (label, item) in zip(rows, items) { label.stringValue = item.text }
            case "priority": priority = sender.title
            case "transport": transport = sender.title
            case "save":
                let snapshot = draft
                if firstSaved == nil { firstSaved = snapshot }
                saved = snapshot
                saveCount += 1
                notice.stringValue = confirmation(snapshot)
            case "clear":
                code.stringValue = ""
                copies.stringValue = ""
                desk.stringValue = ""
            default: return
            }
            status.stringValue =
                "Branch \(branch.isEmpty ? "unset" : branch) · priority "
                + "\(priority.isEmpty ? "unset" : priority) · transport \(transport.isEmpty ? "unset" : transport)"
            presses += 1
            lastButton = sender
        }

        func inspect() throws -> AppKitFrame {
            guard let content = window.contentView, content.subviews.count == controls.count,
                zip(content.subviews, controls).allSatisfy({ $0 === $1 })
            else { throw Failure.target }
            let titles = try controls.map { control -> String in
                if let button = control as? NSButton { return button.title }
                guard let field = control as? NSTextField else { throw Failure.target }
                return field.stringValue.isEmpty ? field.placeholderString ?? "" : field.stringValue
            }
            return try AppKitFrame(window: window, prefix: "stock", controls: controls, expected: titles)
        }

        private func index(for id: String) throws -> Int {
            guard let index = controls.firstIndex(where: { $0.cell?.accessibilityIdentifier() == id }),
                id == "stock-\(index)", controls[index].window === window
            else { throw Failure.target }
            return index
        }

        func role(_ id: String) throws -> String { roles[try index(for: id)] }

        /// Only the exact reviewed verb, element and value can reach this point.
        /// Restrict the *mechanism* to this instance's NSCells, with no references
        /// to the goal or expected selection.
        func dispatch(_ action: Action, frame: AppKitFrame, gate: NativeGate, epoch: Int) throws
            -> Receipt
        {
            guard !window.isVisible, let id = action.target?.id,
                let cell = controls[try index(for: id)].cell, cell.isAccessibilityEnabled(),
                let item = frame.view.elements.first(where: { $0.id == id }),
                item.role == cell.accessibilityRole()?.rawValue
            else { throw Failure.approval }
            try gate.check(epoch)
            switch action.action {
            case .click:
                guard cell.accessibilityRole() == .button, let button = cell.controlView as? NSButton,
                    button.target === self, button.action == #selector(pressed(_:)),
                    cell.isAccessibilitySelectorAllowed(#selector(NSCell.accessibilityPerformPress))
                else { throw Failure.approval }
                let before = presses
                _ = cell.accessibilityPerformPress()
                guard presses == before + 1, lastButton === button else { throw Failure.evidence }
            case .type:
                guard let value = action.value, cell.accessibilityRole() == .textField,
                    let field = cell.controlView as? NSTextField, field.isEditable,
                    cell.isAccessibilitySelectorAllowed(#selector(NSCell.setAccessibilityValue(_:)))
                else { throw Failure.approval }
                cell.setAccessibilityValue(value)
                guard field.stringValue == value, cell.accessibilityValue() as? String == value
                else { throw Failure.evidence }
            default: throw Failure.approval
            }
            writes.append(action.action)
            guard try inspect().view.fingerprint != frame.view.fingerprint else {
                // A duplicate click can fire the handler without changing
                // anything. Keep the attempt in the diary, never retry it.
                return Receipt(.inconclusive, "The AppKit control did not change this view.")
            }
            return Receipt(.verified, "AppKit control readback")
        }

        func rehearsal() -> [String] { inventory.rehearsal() }

        /// Render only the hidden content owned by this exercise. Do not
        /// accept a window, view or screen identifier from the caller.
        func bitmap() throws -> NSBitmapImageRep {
            _ = try inspect()
            guard !window.isVisible, let content = window.contentView,
                content.bounds.size == NSSize(width: 620, height: 606),
                let pixels = content.bitmapImageRepForCachingDisplay(in: content.bounds)
            else { throw Failure.target }
            content.layoutSubtreeIfNeeded()
            content.cacheDisplay(in: content.bounds, to: pixels)
            return pixels
        }
    }
#endif
