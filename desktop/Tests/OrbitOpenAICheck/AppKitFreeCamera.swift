#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import AppKit
    import OrbitCore
    import OrbitIPC

    /// Optional developer recording. ORBIT_NATIVE_TAKE_ROOT names an existing
    /// private folder directly below .local. Offline tests may also use a
    /// disposable /private/tmp/orbit-takes-* directory. No desktop capture.
    @MainActor final class AppKitFreeCamera {
        typealias Failure = OrbitOpenAICheck.Failure
        private let fixture: AppKitFreeDesk
        private let live: Bool
        private let stage, destination: URL
        private var frames = Data(), events = Data()
        private var count = 0
        private let surface = NSRect(x: 0, y: 0, width: 1_080, height: 800)
        private let scale: CGFloat = 1.2
        private var content: NSRect {
            let size = NSSize(width: 620 * scale, height: 606 * scale)
            return NSRect(
                x: (surface.width - size.width) / 2, y: (surface.height - size.height) / 2,
                width: size.width, height: size.height)
        }
        private let wall = Date().timeIntervalSince1970
        private let clock = ContinuousClock.now
        var timestamp: Double {
            let elapsed = clock.duration(to: .now).components
            return wall + Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
        }

        init?(root: URL, fixture: AppKitFreeDesk, live: Bool) throws {
            guard let path = ProcessInfo.processInfo.environment["ORBIT_NATIVE_TAKE_ROOT"] else {
                return nil
            }
            let config = EngineConfiguration.local(testDirectory: root)
            let local = config.projectRoot.appending(path: ".local")
            let base = URL(filePath: path, directoryHint: .isDirectory)
            let parent = base.deletingLastPathComponent()
            let temporary =
                !live && parent.path == "/private/tmp"
                && base.lastPathComponent.hasPrefix("orbit-takes-")
            guard !config.bundled, root.path.hasPrefix("/private/tmp/orbit-inventory-"),
                path.hasPrefix("/"), !base.pathComponents.contains(".."),
                parent.path == local.path || temporary
            else { throw Failure.settings }
            self.live = live
            self.fixture = fixture
            stage = root.appending(path: "capture")
            destination = base.appending(path: "native-inventory")
            try checkDestination()
            try FileManager.default.createDirectory(
                at: stage,
                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        private func checkDestination() throws {
            let base = destination.deletingLastPathComponent()
            var attrs = stat()
            // Foundation may rewrite canonical /private/tmp as the symlink
            // /tmp on macOS. Compare the actual filesystem path here.
            guard let canonical = realpath(base.path, nil) else { throw Failure.settings }
            defer { free(canonical) }
            guard String(cString: canonical) == base.path,
                lstat(base.path, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFDIR,
                attrs.st_uid == geteuid(), attrs.st_mode & 0o777 == 0o700,
                lstat(destination.path, &attrs) == -1, errno == ENOENT
            else { throw Failure.settings }
        }

        private func line(_ entry: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: entry) + Data([10])
        }

        func begin() throws {
            guard count == 0, fixture.writes.isEmpty else { throw Failure.evidence }
            try snapshot()
        }

        private func snapshot() throws {
            guard count < 11 else { throw Failure.evidence }
            let pixels = try fixture.bitmap()
            guard
                let output = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(surface.width),
                    pixelsHigh: Int(surface.height),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                let context = NSGraphicsContext(bitmapImageRep: output)
            else { throw Failure.evidence }
            let name = String(format: "%05d.jpg", count + 1)
            let stamp = timestamp
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.controlBackgroundColor.setFill()
            surface.fill()
            NSColor.windowBackgroundColor.setFill()
            let shell = NSBezierPath(
                roundedRect: content.insetBy(dx: -14, dy: -14), xRadius: 20, yRadius: 20)
            shell.fill()
            NSColor.separatorColor.setStroke()
            shell.stroke()
            let drawn = pixels.draw(
                in: content, from: .zero, operation: .sourceOver, fraction: 1,
                respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
            guard drawn,
                let data = output.representation(using: .jpeg, properties: [.compressionFactor: 0.95])
            else { throw Failure.evidence }
            try data.write(to: stage.appending(path: name), options: [.withoutOverwriting])
            try frames.append(line(["time": stamp, "file": name]))
            count += 1
        }

        func record(_ prior: AppKitFrame, action: Action, at time: Double, source: DecisionSource?)
            throws
        {
            guard count == fixture.writes.count, fixture.writes.last == action.action,
                prior.view.width == 620, prior.view.height == 606,
                let item = prior.view.elements.first(where: { $0.id == action.target?.id }),
                !item.sensitive, let rect = item.bounds, rect.valid,
                action.action == .click || action.action == .type
            else { throw Failure.evidence }
            var event: [String: Any] = [
                "time": time, "verb": action.action.rawValue, "label": item.text,
                "x": content.minX + scale * rect.x, "y": content.minY + scale * rect.y,
                "width": scale * rect.width, "height": scale * rect.height,
            ]
            event["source"] = source?.rawValue
            if action.action == .type {
                guard let value = action.value,
                    value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 -]{0,31}/) != nil
                else { throw Failure.evidence }
                event["value"] = value
            }
            try events.append(line(event))
            try snapshot()
        }

        private var saveSummary: String {
            guard let first = fixture.firstSaveCorrect, let final = fixture.finalSaveCorrect else {
                return "No draft was saved."
            }
            if fixture.saveCount == 1 {
                return first ? "The only save matched the request." : "The only save was incorrect."
            }
            let initial = first ? "The first save matched." : "The first save was incorrect."
            let last = final ? "The final save matched." : "The final save was incorrect."
            return "The draft was saved \(fixture.saveCount) times. \(initial) \(last)"
        }

        private func evidence(_ passed: Bool, attempts: TrialAttribution) -> [String: String] {
            let decision: String
            if live {
                decision = attempts.proposals
            } else {
                decision = attempts.scripted
            }
            let limits =
                "One hidden AppKit inventory with randomized records. The harness allowed clicks and short text on its own controls only. "
                + (live
                    ? "The test set one goal. It did not require a specific input order or approve only correct values."
                    : "The script supplied each instruction, including deliberate mistakes. No remote planner ran.")
            let result: String
            if passed {
                result =
                    "The saved branch, eligible title, exact shortage, priority, transport and receiving desk all matched the request."
            } else {
                result = "The run ended before all verification checks passed."
            }
            return [
                "kind": live ? (attempts.ordered > 0 ? "restricted" : "model") : "script",
                "decision": decision, "limits": limits,
                "result": saveSummary + " " + result,
            ]
        }

        func finish(passed: Bool) throws {
            let attempts = try TrialAttribution(events: events, live: live)
            guard count > 0, count == fixture.writes.count + 1,
                attempts.count == fixture.writes.count, !passed || attempts.count > 0
            else { throw Failure.evidence }
            let offlineGoal =
                ProcessInfo.processInfo.environment["ORBIT_NATIVE_REPEAT_CHECK"] == "1"
                ? "Rehearse two scripted save requests on an unchanged draft."
                : "Rehearse a scripted correction and local save with separate mock commands."
            let info: [String: Any] = [
                "title": "Prepare a library restock draft", "site": "Local fixture",
                "model": live ? "GPT-6 Luna" : "Mock · Offline",
                "goal": live ? fixture.goal : offlineGoal,
                "native": true, "ended": timestamp, "passed": passed,
                "evidence": evidence(passed, attempts: attempts),
            ]
            try frames.write(to: stage.appending(path: "frames.jsonl"), options: [.withoutOverwriting])
            try events.write(to: stage.appending(path: "events.jsonl"), options: [.withoutOverwriting])
            try JSONSerialization.data(withJSONObject: info).write(
                to: stage.appending(path: "take.json"),
                options: [.withoutOverwriting])
            try checkDestination()
            try FileManager.default.moveItem(at: stage, to: destination)
            FileHandle.standardError.write(Data("ORBIT_APPKIT_FREE_TAKE native-inventory\n".utf8))
        }
    }
#endif
