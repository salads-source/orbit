import AppKit
import OrbitCore
import OrbitIPC

/// Developer target only. A camera with no desktop, display, process,
/// arbitrary view, file or upload APIs. Accept exactly one synthetic desk.
@MainActor final class AppKitTrialCamera {
    typealias Failure = OrbitOpenAICheck.Failure
    private let fixture: AppKitDispatchDesk
    private let live: Bool
    private let folder: URL
    private let destination: URL
    private var frames = Data()
    private var events = Data()
    private var count = 0
    private let surface = NSRect(x: 0, y: 0, width: 1_080, height: 800)
    private let content = NSRect(x: 80, y: 120, width: 920, height: 560)

    init(root: URL, fixture: AppKitDispatchDesk, live: Bool) throws {
        let config = EngineConfiguration.local(testDirectory: root)
        let local = config.projectRoot.appending(path: ".local")
        guard !config.bundled, root.path.hasPrefix("/private/tmp/orbit-desk-"),
            local.resolvingSymlinksInPath().path == local.standardizedFileURL.path
        else { throw Failure.settings }
        self.live = live
        self.fixture = fixture
        self.folder = root.appending(path: "native")
        self.destination = local.appending(path: "takes-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try snapshot()
    }

    private func line(_ entry: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: entry) + Data([10])
    }

    private func snapshot() throws {
        guard count < 4 else { throw Failure.evidence }
        let pixels = try fixture.bitmap()
        guard
            let output = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(surface.width), pixelsHigh: Int(surface.height),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: output)
        else { throw Failure.evidence }
        let name = String(format: "%05d.jpg", count + 1)
        let stamp = Date().timeIntervalSince1970
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.controlBackgroundColor.setFill()
        surface.fill()
        NSColor.windowBackgroundColor.setFill()
        let shell = NSBezierPath(
            roundedRect: content.insetBy(dx: -16, dy: -16), xRadius: 24, yRadius: 24)
        shell.fill()
        NSColor.separatorColor.setStroke()
        shell.stroke()
        let drawn = pixels.draw(
            in: content, from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        NSGraphicsContext.restoreGraphicsState()
        guard drawn,
            let bytes = output.representation(using: .jpeg, properties: [.compressionFactor: 0.95])
        else { throw Failure.evidence }
        try bytes.write(to: folder.appending(path: name), options: [.withoutOverwriting])
        try frames.append(line(["time": stamp, "file": name]))
        count += 1
    }

    func record(_ prior: AppKitFrame, action: Action, at time: Double, source: DecisionSource?) throws {
        guard prior.view.width == 460, prior.view.height == 280,
            let item = prior.view.elements.first(where: { $0.id == action.target?.id }),
            !item.sensitive, let rect = item.bounds, rect.valid,
            action.action == .click || (action.action == .type && action.value == fixture.fieldValue)
        else { throw Failure.evidence }
        var entry: [String: Any] = [
            "time": time, "verb": action.action.rawValue, "label": item.text,
            "x": content.minX + 2 * rect.x, "y": content.minY + 2 * rect.y,
            "width": rect.width * 2, "height": rect.height * 2,
        ]
        entry["source"] = source?.rawValue
        if action.action == .type { entry["value"] = action.value }
        try events.append(line(entry))
        try snapshot()
    }

    func finish(passed: Bool) throws {
        let attempts = try TrialAttribution(events: events, live: live)
        guard attempts.count == fixture.writes.count, count == attempts.count + 1,
            !passed || attempts.count == fixture.steps.count
        else { throw Failure.evidence }
        let evidence = [
            "kind": live ? "restricted" : "script",
            "decision": live ? attempts.proposals : attempts.scripted,
            "limits": "The test required the exact pickup code, then Show times, then a slot. "
                + (live ? "Any of the five slots could be selected." : "The script supplied the slot.")
                + " Only offscreen AppKit controls were used. No booking was made.",
            "result": passed
                ? "The fixture confirmed the requested code and matching available slot."
                : "The test stopped without verifying the whole pickup task.",
        ]
        let info: [String: Any] = [
            "title": "Choose an available pickup time", "site": "Local fixture",
            "model": live ? "GPT-6 Luna" : "Mock · Offline",
            "goal": live
                ? fixture.goal(live: true)
                : "Rehearse the code, lookup and exact slot with three scripted commands.",
            "native": true, "evidence": evidence,
            "ended": Date().timeIntervalSince1970, "passed": passed,
        ]
        try frames.write(to: folder.appending(path: "frames.jsonl"))
        try events.write(to: folder.appending(path: "events.jsonl"))
        try JSONSerialization.data(withJSONObject: info).write(to: folder.appending(path: "take.json"))
        try FileManager.default.moveItem(at: folder, to: destination)
        FileHandle.standardError.write(Data("ORBIT_APPKIT_TAKE \(destination.lastPathComponent)\n".utf8))
    }
}
