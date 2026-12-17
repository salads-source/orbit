import AVFoundation
// Render only dedicated trial captures. No desktop capture, browser access or audio.
// xcrun swift scripts/render_trial.swift TAKE_DIRECTORY OUTPUT.mp4
import AppKit

struct Frame: Decodable {
    let file: String
    let time: Double
}
struct Event: Decodable {
    enum Verb: String, Decodable {
        case type, click, press, select, read, open, scroll, highlight, export
        case play, pause, resume, stop, rename, undo, move, close
    }
    let time: Double
    let verb: Verb
    let label: String
    let source: String?
    let value: String?
    let x, y, width, height: CGFloat
}
struct Take: Decodable {
    let title, goal, site, model: String
    let autonomousDirections: Bool?
    let native: Bool?
    let commandSession: Bool?
    let passed: Bool
    let ended: Double
}
enum Failure: Error { case usage, input, frame, output, encoder, timeout }

let fm = FileManager.default
let width = 1536
let height = 960
let fps = 12
let page = CGRect(x: 24, y: 80, width: 1080, height: 800)
let accent = NSColor(srgbRed: 0.34, green: 0.81, blue: 0.76, alpha: 1)
let white = NSColor(white: 0.97, alpha: 1)
let muted = NSColor(white: 0.74, alpha: 1)
let hairline = NSColor(white: 1, alpha: 0.14)
let rail: CGFloat = 1136
let column: CGFloat = 374

func stamp(_ elapsed: Double) -> String {
    // Epoch subtraction can turn an exact tenth into 0.09999990.
    let tenths = Int((max(0, elapsed) + 0.000_001) * 10)
    return String(format: "%02d:%02d.%01d", tenths / 600, (tenths / 10) % 60, tenths % 10)
}

@discardableResult
func text(
    _ value: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ size: CGFloat,
    _ color: NSColor = white, _ weight: NSFont.Weight = .regular, lines: Int = 1, mono: Bool = false
) -> CGFloat {
    let clean = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
    style.lineSpacing = 2
    let font =
        mono
        ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        : NSFont.systemFont(ofSize: size, weight: weight)
    let label = NSAttributedString(
        string: clean,
        attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: style,
        ])
    let limit = NSSize(
        width: w, height: (ceil(font.ascender - font.descender + font.leading) + 2) * CGFloat(lines))
    let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
    let h = ceil(label.boundingRect(with: limit, options: options).height)
    label.draw(with: NSRect(origin: NSPoint(x: x, y: y), size: limit), options: options)
    return h
}

func mark(_ context: CGContext) {
    context.saveGState()
    context.translateBy(x: 42, y: 40)
    context.rotate(by: -0.66)
    context.setStrokeColor(accent.withAlphaComponent(0.5).cgColor)
    context.setLineWidth(2)
    context.strokeEllipse(in: CGRect(x: -12, y: -12, width: 24, height: 24))
    context.setStrokeColor(accent.cgColor)
    context.strokeEllipse(in: CGRect(x: -17, y: -7.5, width: 34, height: 15))
    context.setFillColor(accent.cgColor)
    context.fillEllipse(in: CGRect(x: -4, y: -4, width: 8, height: 8))
    context.fillEllipse(in: CGRect(x: 14, y: -3, width: 6, height: 6))
    context.restoreGState()
}

struct Replay {
    let folder: URL
    let take: Take
    let frames: [Frame]
    let events: [Event]
    let syntheticSpeech: Bool
    var start: Double { frames[0].time }
    var duration: Double { take.ended - start }

    init(_ directory: URL) throws {
        folder = directory
        func data(_ name: String) throws -> Data {
            let url = directory.appending(path: name)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw Failure.input }
            return try Data(contentsOf: url)
        }
        let decoder = JSONDecoder()
        syntheticSpeech = fm.fileExists(atPath: directory.appending(path: "speech.jsonl").path)
        take = try decoder.decode(Take.self, from: data("take.json"))
        frames = try data("frames.jsonl").split(separator: 10).map {
            try decoder.decode(Frame.self, from: $0)
        }
        events = try data("events.jsonl").split(separator: 10).map {
            try decoder.decode(Event.self, from: $0)
        }
        .sorted { $0.time < $1.time }
        guard let first = frames.first, let last = frames.last, last.time <= take.ended,
            take.ended - first.time < 86_400,
            zip(frames, frames.dropFirst()).allSatisfy({ $0.time <= $1.time }),
            events.allSatisfy({ $0.time >= first.time && $0.time <= take.ended })
        else { throw Failure.input }
    }

    func image(_ file: String) throws -> CGImage {
        let url = folder.appending(path: file)
        guard file.range(of: #"^[0-9]+\.jpg$"#, options: .regularExpression) != nil else {
            throw Failure.frame
        }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            image.width == Int(page.width), image.height == Int(page.height)
        else { throw Failure.frame }
        return image
    }

    func paint(_ buffer: CVPixelBuffer, _ image: CGImage, index: Int, time: Double, final: Bool) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure.encoder }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(buffer),
            let c = CGContext(
                data: address, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { throw Failure.encoder }
        c.setFillColor(NSColor(srgbRed: 0.078, green: 0.092, blue: 0.108, alpha: 1).cgColor)
        c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        c.draw(image, in: page)  // The page has equal top and bottom margins.
        c.translateBy(x: 0, y: CGFloat(height))
        c.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
        mark(c)
        text("Orbit", 71, 24, 90, 24, white, .semibold)
        text(take.title, 170, 25, 930, 22, white, .medium)
        text(
            take.native == true ? "APPKIT REPLAY" : "BROWSER REPLAY", rail, 30, 210, 15, accent,
            .semibold)
        text(stamp(time - start), 1408, 25, 106, 22, white, .medium, mono: true)
        text(take.native == true ? "MAC APP" : "SITE", rail, 87, column, 14, muted, .semibold)
        text(take.site, rail, 110, column, 20, white, .medium)
        text("MODEL", rail, 156, column, 14, muted, .semibold)
        text(take.model, rail, 179, column, 20, white, .medium)
        text(
            take.commandSession == true ? "SESSION OUTLINE" : "TEST GOAL", rail, 225, column, 14, muted,
            .semibold)
        let h = text(take.goal, rail, 249, column, 20, white, .regular, lines: 8)
        let top = 286 + h
        c.setFillColor(hairline.cgColor)
        c.fill(CGRect(x: rail, y: top, width: column, height: 1))
        text(
            take.commandSession == true ? "CHECKED RESULTS" : "DISPATCHED ACTIONS", rail, top + 25,
            column, 14, muted, .semibold)
        let seen = events.prefix { $0.time <= time }
        if seen.isEmpty {
            text(
                take.commandSession == true ? "Waiting for first result" : "No action dispatched yet",
                rail, top + 61, column, 17, muted)
        }
        let rows = max(1, Int((page.maxY - top - 55) / 75))
        for (i, event) in seen.suffix(rows).enumerated() {
            let y = top + 57 + CGFloat(i * 75)
            let current = event.time == seen.last?.time
            text(
                stamp(event.time - start), rail, y + 2, 88, 16, current ? accent : muted, .medium,
                mono: true)
            var verb = event.verb.rawValue.capitalized
            if [.type, .select, .press].contains(event.verb), let value = event.value, !value.isEmpty {
                verb += " “\(value)”"
            }
            text(verb, rail + 90, y, column - 90, 19, current ? accent : white, .semibold)
            let sources = [
                "model": "Model", "ordered_model": "Ordered step", "cues": "Local tracking",
                "command": "Local command", "apple": "On-device", "workflow": "Workflow", "mock": "Mock",
            ]
            let who = event.source.flatMap { sources[$0] }
            let label = who.map { event.verb == .press ? $0 : $0 + " · " + event.label } ?? event.label
            text(label, rail + 90, y + 26, column - 90, 17, muted)
        }
        // Annotate only the last captured view of the target. Its coordinates
        // are meaningless on a new page, even a single tick after a navigation.
        let nextFrame = index + 1 < frames.count ? frames[index + 1].time : .infinity
        if !final, take.commandSession != true,
            let e = events.first(where: {
                $0.time >= frames[index].time && $0.time < nextFrame
                    && $0.time >= time - 0.30 && $0.time <= time + 0.38
            }), e.width > 0, e.height > 0
        {
            let box = CGRect(x: page.minX + e.x, y: page.minY + e.y, width: e.width, height: e.height)
            if box.intersects(page) {
                c.saveGState()
                c.clip(to: page)
                let border = CGPath(
                    roundedRect: box.insetBy(dx: -4, dy: -4),
                    cornerWidth: 7, cornerHeight: 7, transform: nil)
                c.addPath(border)
                c.setStrokeColor(NSColor.black.withAlphaComponent(0.72).cgColor)
                c.setLineWidth(6)
                c.strokePath()
                c.addPath(border)
                c.setStrokeColor(accent.cgColor)
                c.setLineWidth(3)
                c.strokePath()
                c.restoreGState()
            }
        }
        let cut = final && duration > 180 ? "   ·   Cut from 03:00 to final frame" : ""
        let detail: String
        if take.commandSession == true {
            detail =
                take.model == "Offline rehearsal"
                ? "Offscreen Mac views   ·   Scripted instructions, approvals and model responses   ·   Muted audio"
                : "Offscreen Mac views   ·   Scripted instructions and approvals   ·   Text-only model review   ·   Muted audio"
        } else if take.native == true {
            detail =
                "Offscreen AppKit controls   ·   State captured after each action   ·   Test approvals"
        } else if take.autonomousDirections == true {
            if events.isEmpty {
                detail = "Isolated practice   ·   No direction was dispatched"
            } else if take.model.contains("Luna") {
                detail =
                    "Isolated practice   ·   Luna checks the start   ·   Local tracking for later keys"
            } else {
                detail =
                    "Isolated practice   ·   Fixed offline start   ·   Local tracking for later keys"
            }
        } else if syntheticSpeech {
            detail = "Recorded page frames   ·   Generated speech   ·   Test driver chose the directions"
        } else if !events.isEmpty && events.allSatisfy({ $0.verb == .press }) {
            detail =
                "Recorded page frames   ·   Verified key dispatches   ·   See gallery for decision source"
        } else {
            detail =
                "Recorded page frames   ·   Dispatch targets outlined   ·   Approvals by the test harness"
        }
        text(
            detail + cut,
            24, 909, 1080, 17, muted)
        if final {
            let tint = take.passed ? accent : NSColor(srgbRed: 1, green: 0.68, blue: 0.46, alpha: 1)
            text(
                take.passed ? "Harness passed" : "Harness failed", rail, 905, column, 22, tint, .semibold
            )
        }
    }

    func render(to output: URL) throws {
        guard output.pathExtension.lowercased() == "mp4", !fm.fileExists(atPath: output.path)
        else { throw Failure.output }
        let temp = output.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: temp) }
        let writer = try AVAssetWriter(outputURL: temp, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 5_500_000, AVVideoMaxKeyFrameIntervalKey: fps * 2,
                    AVVideoExpectedSourceFrameRateKey: fps,
                ],
            ])
        guard writer.canAdd(input) else { throw Failure.encoder }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            ])
        writer.add(input)
        guard writer.startWriting() else { throw Failure.encoder }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw Failure.encoder }
        let ticks = Int(ceil(min(duration, 180) * Double(fps)))
        var index = 0
        var pageImage = try image(frames[0].file)
        let total = ticks + 21
        for tick in 0..<total {
            try autoreleasepool {
                let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing, ContinuousClock.now < deadline else {
                        throw Failure.timeout
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                let final = tick >= ticks
                let now = final ? take.ended : start + Double(tick) / Double(fps)
                var next = index
                while next + 1 < frames.count && frames[next + 1].time <= now { next += 1 }
                if next != index {
                    pageImage = try image(frames[next].file)
                    index = next
                }
                var pixel: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess,
                    let pixel
                else { throw Failure.encoder }
                try paint(pixel, pageImage, index: index, time: now, final: final)
                let pts = CMTime(value: Int64(tick), timescale: CMTimeScale(fps))
                guard adaptor.append(pixel, withPresentationTime: pts) else { throw Failure.encoder }
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(total), timescale: CMTimeScale(fps)))
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 30) == .success, writer.status == .completed else {
            throw Failure.encoder
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        try fm.moveItem(at: temp, to: output)
        let kind = take.commandSession == true ? "checkpoints" : "dispatches"
        print("Rendered \(total) frames at \(fps) fps. \(events.count) \(kind).")
    }
}

do {
    guard CommandLine.arguments.count == 3 else { throw Failure.usage }
    let replay = try Replay(URL(filePath: CommandLine.arguments[1]))
    try replay.render(to: URL(filePath: CommandLine.arguments[2]))
} catch {
    let reason =
        (error as? Failure).map { String(describing: $0) } ?? "invalid recording or inaccessible files"
    FileHandle.standardError.write(
        Data("Could not render replay (\(reason)). Expected TAKE_DIRECTORY OUTPUT.mp4\n".utf8))
    exit(1)
}
