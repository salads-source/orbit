#if ORBIT_ENGINE_TEST
    import AppKit
    import OrbitCore
    import OrbitIPC
    import XCTest

    @testable import OrbitAccessibility

    /// A real AppKit interface in the test process. Never order the window on
    /// screen or use a global event, application lookup or AX client request.
    /// This tests the controls' NSAccessibility implementations, not macOS TCC
    /// or the cross-process NativeSession bridge.
    @MainActor final class ReadingRoom: NSObject {
        static let target = "native:org.orbit.test.readingroom"
        let window: NSWindow
        let field = NSTextField()
        let result = NSTextField(labelWithString: "No shelf selected")
        private(set) var lookups = 0
        private(set) var resets = 0

        override init() {
            _ = NSApplication.shared
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 190),
                styleMask: [.titled], backing: .buffered, defer: false)
            super.init()
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            field.placeholderString = "Collection"
            field.cell?.setAccessibilityLabel("Collection")
            let find = NSButton(title: "Find shelf", target: self, action: #selector(findShelf))
            let clear = NSButton(title: "Reset", target: self, action: #selector(reset))
            let note = NSTextField(labelWithString: "Blue bookmark")
            for (index, item) in [field, find, clear, result, note].enumerated() {
                item.frame = NSRect(x: 16, y: 150 - 34 * index, width: 230, height: 26)
                item.cell?.setAccessibilityIdentifier("row-\(index)")
                window.contentView?.addSubview(item)
            }
            window.contentView?.layoutSubtreeIfNeeded()
        }

        @objc private func findShelf() {
            lookups += 1
            let shelves = ["Botany": "Fern alcove", "Architecture": "East gallery"]
            result.stringValue = shelves[field.stringValue] ?? "Unknown collection"
        }

        @objc private func reset() {
            resets += 1
            field.stringValue = ""
            result.stringValue = "No shelf selected"
        }

        struct Inspection {
            let view: RawView
            let controls: [String: NSCell]
            func named(_ label: String) throws -> Element {
                let matches = view.elements.filter { $0.text == label }
                guard matches.count == 1 else { throw UserIssue("Ambiguous AppKit label \(label)") }
                return matches[0]
            }
        }

        func inspect() throws -> Inspection {
            let content = try XCTUnwrap(window.contentView)
            let children = try XCTUnwrap(content.accessibilityChildren()).compactMap {
                $0 as? NSCell
            }
            guard children.count == 5, !window.isKeyWindow, !window.isVisible,
                children.allSatisfy({ $0.controlView?.window === window && $0.isAccessibilityElement() })
            else { throw UserIssue("The private fixture window changed.") }
            var controls: [String: NSCell] = [:]
            let elements = try children.map { cell in
                let role = try XCTUnwrap(cell.accessibilityRole()).rawValue
                let name = cell.accessibilityIdentifier()
                let id = NativeIdentity.identifier(
                    [Self.target, role, name].joined(separator: "\u{1f}"), stable: true)
                let frame = window.convertFromScreen(cell.accessibilityFrame())
                guard !name.isEmpty, controls[id] == nil, content.bounds.contains(frame) else {
                    throw UserIssue("Missing AppKit identity or bounds")
                }
                controls[id] = cell
                let label = cell.accessibilityTitle() ?? cell.accessibilityLabel() ?? ""
                let value = cell.accessibilityValue() as? String ?? ""
                let bounds = Rect(
                    x: frame.minX, y: content.bounds.maxY - frame.maxY, width: frame.width,
                    height: frame.height)
                return Element(
                    id: id, role: role, text: value.isEmpty ? label : value, bounds: bounds)
            }
            let view = RawView(
                target: Self.target, generation: 1,
                fingerprint: try NativeIdentity.fingerprint(elements),
                width: Int(content.bounds.width), height: Int(content.bounds.height), scale: 1,
                origin: "", elements: elements, source: "application")
            return Inspection(view: view, controls: controls)
        }
    }

    /// Test-only adapter and reviewer for ReadingRoom. Each command is a
    /// separate real engine task with the deterministic offline provider.
    @MainActor private final class LocalControls {
        private struct Permit {
            let observation, fingerprint, id: String
            let value: String?
        }

        let room = ReadingRoom()
        private(set) var writes = [Action.Verb]()
        private var taskID: String?
        private var permit: Permit?
        private var gate: NativeGate?
        private var failure: Error?
        lazy var engine = EngineClient { [weak self] event in
            if case .native(let request) = event {
                Task { await self?.handle(request) }
            }
        }

        func perform(
            _ goal: String, on label: String? = nil, value: String? = nil,
            changeBeforeApproval: Bool = false
        ) async throws -> Agent {
            let initial = try room.inspect()
            let target = try label.map { try initial.named($0) }
            let hidden = try initial.named("Blue bookmark")
            var policy = Policy(hiddenIds: [hidden.id])
            policy.allowedTargets = [ReadingRoom.target]
            var run = Start(
                goal: goal, mode: .background, target: ReadingRoom.target,
                provider: Provider(kind: .mock),
                policy: policy, readOnly: target == nil, ttlSeconds: 30)
            run.maxRetries = 0
            run.maxSteps = 5
            let gate = NativeGate(
                mode: .background, readOnly: run.readOnly, allowVisual: false, ttl: 30,
                connected: { [engine] in engine.available })
            self.gate = gate
            defer {
                gate.cancel(revoke: true)
                self.gate = nil
                permit = nil
                taskID = nil
            }
            let id = try await engine.create(run)
            taskID = id
            var reviewed = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
                if let failure { throw failure }
                let snapshot = try await engine.snapshot()
                let task = try XCTUnwrap(snapshot.tasks.first { $0.id == id })
                guard task.mode == .background, task.target == ReadingRoom.target,
                    task.provider == "mock",
                    task.preview?["image"]?.string == nil,
                    task.preview?.formatted.contains(hidden.text) != true,
                    !task.history.joined().contains(hidden.text)
                else { throw UserIssue("Unexpected engine target or private data.") }
                if task.state.isTerminal || task.state == .paused {
                    XCTAssertEqual(reviewed, target != nil)
                    return task
                }
                guard let review = task.confirmation, !reviewed else { continue }
                let verb: Action.Verb = value == nil ? .click : .type
                let prefix = value.map { "Type “\($0)”" } ?? "Click"
                guard let target, review.verb == verb, review.routineNavigation == nil,
                    review.description
                        == "\(prefix) → \(ReadingRoom.target) · \(target.role) “\(target.text)” (\(target.id))",
                    let observation = task.preview?["observation_id"]?.string,
                    try room.inspect().view.fingerprint == initial.view.fingerprint
                else { throw UserIssue("Unexpected proposal for the local fixture.") }
                reviewed = true
                permit = Permit(
                    observation: observation, fingerprint: initial.view.fingerprint,
                    id: target.id, value: value)
                gate.permitOneAction(review)
                if changeBeforeApproval { room.field.stringValue = "Architecture" }
                try await engine.approve(id: id, nonce: review.nonce, allow: true)
            }
            throw UserIssue("The local control did not settle.")
        }

        private func handle(_ request: NativeRequest) async {
            do {
                guard request.target == ReadingRoom.target, request.mode == .background,
                    request.shareImage != true, request.image == nil
                else { throw UserIssue("Unexpected fixture request.") }
                if request.operation == .close {
                    try await engine.nativeResult(request, Empty())
                    return
                }
                for _ in 0..<20 where taskID == nil { try await Task.sleep(for: .milliseconds(5)) }
                guard request.taskId == taskID, let gate else { throw UserIssue("Unexpected task.") }
                switch request.operation {
                case .observe:
                    _ = try gate.begin()
                    try await engine.nativeResult(request, room.inspect().view)
                case .execute:
                    let result = try execute(request, gate: gate)
                    try await engine.nativeResult(request, result)
                case .close, .infer, .ocr:
                    throw UserIssue("Unsupported test request.")
                }
            } catch {
                failure = error
                try? await engine.nativeFailure(request, "The private fixture declined the action.")
            }
        }

        private func execute(_ request: NativeRequest, gate: NativeGate) throws -> Receipt {
            guard let permit, let action = request.action,
                action.observationId == permit.observation, action.target?.type == .element,
                action.target?.x == nil, action.target?.y == nil,
                action.target?.id == permit.id, action.value == permit.value,
                request.fingerprint == permit.fingerprint, request.generation == 1
            else { throw UserIssue("Unreviewed control request.") }
            self.permit = nil
            let epoch = try gate.begin(action.action, nonce: request.approvalNonce)
            let state = try room.inspect()
            guard state.view.fingerprint == permit.fingerprint, let cell = state.controls[permit.id],
                cell.isAccessibilityEnabled()
            else { throw UserIssue("The control changed during approval.") }
            try gate.check(epoch)
            writes.append(action.action)
            let changed: Bool
            switch action.action {
            case .type where cell.accessibilityRole() == .textField:
                guard let value = permit.value,
                    cell.isAccessibilitySelectorAllowed(#selector(NSCell.setAccessibilityValue(_:)))
                else { throw UserIssue("This field is not editable.") }
                cell.setAccessibilityValue(value)
                changed = room.field.stringValue == value
            case .click where cell.accessibilityRole() == .button:
                guard cell.isAccessibilitySelectorAllowed(#selector(NSCell.accessibilityPerformPress))
                else { throw UserIssue("This button cannot be pressed.") }
                let old = room.result.stringValue
                // An NSButtonCell can return false after invoking its target.
                // Never retry. Verify the widget state independently.
                _ = cell.accessibilityPerformPress()
                changed = room.result.stringValue != old
            default: throw UserIssue("Unsupported control operation.")
            }
            let after = try room.inspect()
            let verified = changed && after.view.fingerprint != state.view.fingerprint
            return Receipt(verified ? .verified : .inconclusive, "AppKit control readback")
        }
    }

    @MainActor final class LiveNativeControlsTests: XCTestCase {
        private func withEngine(_ work: @MainActor (LocalControls) async throws -> Void) async throws {
            let root = URL(fileURLWithPath: "/private/tmp/orbit-forms-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let controls = LocalControls()
            defer {
                controls.room.window.close()
                try? FileManager.default.removeItem(at: root)
            }
            do {
                _ = try await controls.engine.start(.local(testDirectory: root))
                try await work(controls)
            } catch {
                await controls.engine.shutdown()
                throw error
            }
            await controls.engine.shutdown()
        }

        func testReviewedFieldAndButtonThenMaskedRead() async throws {
            try await withEngine { controls in
                let room = controls.room
                let typed = try await controls.perform(
                    "Type Botany into Collection", on: "Collection", value: "Botany")
                XCTAssertEqual(typed.state, .completed, typed.summary)
                XCTAssertTrue(typed.history.contains("type · VERIFIED"))
                XCTAssertEqual(room.field.stringValue, "Botany")
                XCTAssertEqual(room.result.stringValue, "No shelf selected")
                let pressed = try await controls.perform("Click Find shelf", on: "Find shelf")
                XCTAssertEqual(pressed.state, .completed, pressed.summary)
                XCTAssertTrue(pressed.history.contains("click · VERIFIED"))
                XCTAssertEqual(room.result.stringValue, "Fern alcove")
                let read = try await controls.perform("Read the visible text")
                XCTAssertEqual(read.state, .completed, read.summary)
                XCTAssertTrue(read.history.contains { $0.hasPrefix("read · VERIFIED") })
                let preview = try XCTUnwrap(read.preview)
                guard case .array(let regions) = preview["masked_regions"] else {
                    return XCTFail("Missing privacy mask")
                }
                XCTAssertEqual(regions.count, 1)
                XCTAssertTrue(preview["elements"]?.formatted.contains("Fern alcove") == true)
                XCTAssertTrue(preview["elements"]?.formatted.contains("Blue bookmark") == false)
                XCTAssertEqual(controls.writes, [.type, .click])
                XCTAssertEqual(room.lookups, 1)
                XCTAssertEqual(room.resets, 0)
                XCTAssertFalse(room.window.isVisible)
            }
        }

        func testInterveningEditInvalidatesButtonApproval() async throws {
            try await withEngine { controls in
                let stale = try await controls.perform(
                    "Click Find shelf", on: "Find shelf", changeBeforeApproval: true)
                XCTAssertEqual(stale.state, .paused, stale.summary)
                XCTAssertEqual(stale.metrics["conflicts"]?.double, 1)
                XCTAssertTrue(controls.writes.isEmpty)
                XCTAssertEqual(controls.room.field.stringValue, "Architecture")
                XCTAssertEqual(controls.room.result.stringValue, "No shelf selected")
                XCTAssertEqual(controls.room.lookups, 0)
                XCTAssertEqual(controls.room.resets, 0)
            }
        }
    }
#endif
