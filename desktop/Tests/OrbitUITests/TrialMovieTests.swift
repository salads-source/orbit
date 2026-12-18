import AVFoundation
import AppKit
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor final class TrialMovieTests: XCTestCase {
    private let size = CGSize(width: 620, height: 420)

    private struct Canvas: View {
        let color: Color
        var body: some View {
            color.overlay(alignment: .top) { Color.green.frame(height: 20) }
        }
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func panel() -> NSPanel {
        _ = NSApplication.shared
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: Canvas(color: .red))
        return panel
    }

    func testEncodesOnlyTheChangingViewAtRealTimes() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "trial.mp4")
        let panel = panel()
        defer { panel.contentView = nil }
        let host = try XCTUnwrap(panel.contentView as? NSHostingView<Canvas>)
        XCTAssertFalse(panel.isVisible)
        let movie = try TrialMovie(url: url, size: size)
        defer { movie.cancel() }
        try movie.sample(host)
        host.rootView = Canvas(color: .blue)
        try await Task.sleep(for: .milliseconds(180))
        try movie.sample(host)
        try await movie.finish()
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        let track = try XCTUnwrap(tracks.first)
        let descriptions = try await track.load(.formatDescriptions)
        let description = try XCTUnwrap(descriptions.first)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_H264)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times = [Double]()
        var red = [Bool]()
        while let sample = output.copyNextSampleBuffer() {
            times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            let pixel = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            XCTAssertEqual(CVPixelBufferGetWidth(pixel), 1240)
            XCTAssertEqual(CVPixelBufferGetHeight(pixel), 840)
            CVPixelBufferLockBaseAddress(pixel, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel))
                .assumingMemoryBound(to: UInt8.self)
            let top = 12 * CVPixelBufferGetBytesPerRow(pixel) + 620 * 4
            XCTAssertGreaterThan(bytes[top + 1], max(bytes[top], bytes[top + 2]))
            let center = 420 * CVPixelBufferGetBytesPerRow(pixel) + 620 * 4
            XCTAssertGreaterThan(abs(Int(bytes[center + 2]) - Int(bytes[center])), 100)
            red.append(bytes[center + 2] > bytes[center])
        }
        XCTAssertEqual(red, [true, false])
        XCTAssertGreaterThan(try XCTUnwrap(times.last), 0.15)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["trial.mp4"])
    }

    func testCancelsOnReplacementAndPreservesExistingOutput() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "keep.mp4")
        let panel = panel()
        defer { panel.contentView = nil }
        let host = try XCTUnwrap(panel.contentView)
        do {
            let abandoned = try TrialMovie(url: url, size: size)
            try abandoned.sample(host)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let movie = try TrialMovie(url: url, size: size)
        try movie.sample(host)
        let other = NSHostingView(rootView: Color.green)
        other.frame = host.frame
        XCTAssertThrowsError(try movie.sample(other))
        movie.cancel()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let raced = try TrialMovie(url: url, size: size)
        try raced.sample(host)
        try Data([7, 8]).write(to: url)
        do {
            try await raced.finish()
            XCTFail("Overwrote a file created during the trial")
        } catch {}
        XCTAssertThrowsError(try TrialMovie(url: url, size: size))
        XCTAssertEqual(try Data(contentsOf: url), Data([7, 8]))
    }
}
