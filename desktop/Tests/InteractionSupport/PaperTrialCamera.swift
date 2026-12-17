#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import AppKit
    import PDFKit
    import SwiftUI
    import OrbitCore
    @testable import OrbitUI

    /// Captures only this test Studio's real SwiftUI bar and the PDFKit
    /// selection within its reader. No display, file picker or microphone.
    @MainActor final class PaperTrialCamera {
        private let studio: Studio
        private let holder: NSWindow
        private let bar: NSView
        private let stage: URL
        private let out: URL
        private let live: Bool
        private var frames = Data(), events = Data()
        private var count = 0
        private let start = ContinuousClock.now
        private let wall = Date().timeIntervalSince1970
        private let issue = UserIssue("Could not capture the synthetic command session.")

        private var stamp: Double {
            let elapsed = start.duration(to: .now).components
            return wall + Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
        }

        init?(_ session: OfficeTrial.Session) throws {
            guard let path = ProcessInfo.processInfo.environment["ORBIT_NATIVE_TAKE_ROOT"] else {
                return nil
            }
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            let project = session.project
            var info = stat()
            guard session.studio.isTesting, session.origin.isEmpty,
                folder.resolvingSymlinksInPath().path == path,
                folder.deletingLastPathComponent().path == project.appending(path: ".local").path,
                folder.lastPathComponent.hasPrefix("takes-"),
                lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                info.st_mode & 0o077 == 0,
                session.root.path.hasPrefix("/private/tmp/orbit-office-")
            else { throw UserIssue("Use a newly created private recording folder.") }
            self.live = !session.simulated
            studio = session.studio
            stage = session.root.appending(path: "Recorded")
            out = folder.appending(path: "native-session")
            guard !FileManager.default.fileExists(atPath: out.path) else {
                throw UserIssue("Choose a new recording folder.")
            }
            try FileManager.default.createDirectory(
                at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            _ = NSApplication.shared
            let surface = CommandBar(studio)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .dark)
            let hosted = NSHostingView(rootView: surface)
            holder = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 646, height: 300),
                styleMask: .borderless, backing: .buffered, defer: false)
            holder.isReleasedWhenClosed = false
            holder.appearance = NSAppearance(named: .darkAqua)
            holder.contentView = hosted
            bar = hosted
        }

        func frame(_ verb: String? = nil, _ label: String = "", hold: Int = 740) async throws {
            try await Task.sleep(for: .milliseconds(100))
            guard count < 96, !holder.isVisible, studio.isTesting, studio.connection == .online,
                !studio.microphoneActive, !studio.live.windowEnabled, !studio.live.lookupAllowed,
                studio.problem == nil, studio.snapshot.bindings.isEmpty,
                studio.snapshot.tasks.allSatisfy({ $0.target == "files" })
            else { throw issue }
            let size = bar.fittingSize
            guard abs(size.width - 646) < 2, (120...740).contains(size.height) else {
                throw UserIssue("Command content fell outside the recording bounds.")
            }
            holder.setContentSize(size)
            bar.layoutSubtreeIfNeeded()
            guard let image = bar.bitmapImageRepForCachingDisplay(in: bar.bounds),
                let output = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 1080, pixelsHigh: 800, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0),
                let graphics = NSGraphicsContext(bitmapImageRep: output)
            else { throw issue }
            bar.cacheDisplay(in: bar.bounds, to: image)
            var pdf: NSImage?
            if studio.reader.pinned {
                guard let grant = studio.reader.grant,
                    grant.file.url.path.hasPrefix("/private/tmp/orbit-office-"),
                    grant.window.displays(page: studio.reader.page),
                    let current = grant.window.view.currentPage
                else { throw issue }
                pdf = current.thumbnail(of: NSSize(width: 918, height: 1106), for: .cropBox)
            }

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            NSColor(srgbRed: 0.095, green: 0.131, blue: 0.145, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 1080, height: 800).fill()
            if let pdf {
                let factor = min(446 / pdf.size.width, 684 / pdf.size.height)
                let rect = NSRect(
                    x: 20, y: 400 - (pdf.size.height * factor / 2),
                    width: pdf.size.width * factor, height: pdf.size.height * factor)
                pdf.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            }
            let width = pdf == nil ? min(884, size.width * 740 / size.height) : 582
            let height = width * size.height / size.width
            let rect = NSRect(
                x: pdf == nil ? 540 - width / 2 : 482, y: 400 - height / 2,
                width: width, height: height)
            NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).addClip()
            let drawn = image.draw(
                in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
            let time = stamp
            guard drawn,
                let jpeg = output.representation(using: .jpeg, properties: [.compressionFactor: 0.96])
            else { throw issue }
            let name = String(format: "%05d.jpg", count + 1)
            try jpeg.write(to: stage.appending(path: name), options: .withoutOverwriting)
            try frames.append(line(["time": time, "file": name]))
            if let verb {
                try events.append(
                    line([
                        "time": time, "verb": verb, "label": label,
                        "x": 0, "y": 0, "width": 0, "height": 0,
                    ]))
            }
            count += 1
            // Hold each genuine checkpoint long enough to read the controls.
            // This presentation dwell is not a measure of agent latency.
            try await Task.sleep(for: .milliseconds(hold))
        }

        func finish(_ passed: Bool, verifiedReplies: Int) throws {
            defer { holder.contentView = nil; holder.close() }
            guard count > 0, (0...2).contains(verifiedReplies), !passed || verifiedReplies == 2
            else { throw issue }
            let responder = live ? "Luna" : "The offline transport"
            let decision: String
            switch verifiedReplies {
            case 0:
                decision = "No \(live ? "model" : "synthetic") response passed its independent checks."
            case 1:
                decision = "\(responder) supplied a verified venue answer. No passage was verified."
            default:
                decision =
                    "\(responder) supplied the verified venue answer and the passage for the highlight."
            }
            let notes: [String: String] = [
                "kind": live ? "mixed" : "script",
                "decision": decision,
                "limits":
                    "The harness supplied each instruction and approval. Local tools handle navigation, file work and muted playback. "
                    + (live
                        ? "Only approved synthetic page text was eligible for model review."
                        : "The test scripted both expected replies. No remote planner ran.")
                    + " Offscreen Mac views include deliberate reading holds.",
                "result": passed
                    ? "The exported highlight was checked against the delivery sentence. The original stayed unchanged, playback advanced and paused, a temporary file moved and undo restored it in the same Live session."
                    : "The walkthrough stopped before all independent checks passed.",
            ]
            let info: [String: Any] = [
                "title": "From a briefing to playback and file recovery",
                "goal":
                    "Review a PDF, mark a deadline, play and pause a recording, then move a file and undo the change.",
                "site": "Local fixture",
                "model": live ? "GPT-6 Luna + local tools" : "Offline rehearsal",
                "native": true, "commandSession": true, "evidence": notes, "passed": passed,
                "ended": stamp,
            ]
            try frames.write(to: stage.appending(path: "frames.jsonl"))
            try events.write(to: stage.appending(path: "events.jsonl"))
            try JSONSerialization.data(withJSONObject: info).write(
                to: stage.appending(path: "take.json"))
            try FileManager.default.moveItem(at: stage, to: out)
        }

        private func line(_ item: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: item) + Data([10])
        }
    }
#endif
