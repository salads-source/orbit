import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

enum LocalAudioFixture {
    /// Real linear PCM with no audible samples, independent of the mute guard.
    static func silence(seconds: Int = 4) -> Data {
        let length = UInt32(seconds * 16_000 * 2)
        var data = Data()
        func write(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        write(36 + length)
        data.append(contentsOf: "WAVEfmt ".utf8)
        write(UInt32(16))
        write(UInt16(1))
        write(UInt16(1))
        write(UInt32(16_000))
        write(UInt32(32_000))
        write(UInt16(2))
        write(UInt16(16))
        data.append(contentsOf: "data".utf8)
        write(length)
        data.append(Data(count: Int(length)))
        return data
    }

    static func folder() throws -> URL {
        let alphabet = Array("abcdefghijklmnop")
        let token = String(UUID().uuidString.compactMap { $0.hexDigitValue.map { alphabet[$0] } })
        let url = URL(filePath: "/private/tmp/orbit-audio-" + token, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
}

final class LocalAudioTests: XCTestCase {
    func testQuotedSentenceMarksInLocalDictationKeepTheFileScope() throws {
        for command in [
            #"Play the local song "Winter Light.""#, "Play the local song “Winter Light!”",
            "Play a local recording “Winter Light”?", "Play a local recording “Winter Light?”",
        ] {
            let request = try XCTUnwrap(LocalAudioRequest.parse(command))
            XCTAssertEqual(request, .play("Winter Light"))
            XCTAssertTrue(request.matches(URL(filePath: "/Winter Light.wav")))
            XCTAssertFalse(request.matches(URL(filePath: "/Winter Light Extended.wav")))
        }
        XCTAssertEqual(
            try LocalAudioRequest.parse(#"Play "Winter Light.wav.""#), .play("Winter Light.wav"))
        XCTAssertNil(try LocalAudioRequest.parse(#"Play "Winter Light.""#))
        for command in [
            #"Play the local song "../Winter Light.""#, #"Play the local song "Jazz..""#,
            #"Play the local song "Jazz."."#, "Play the local song “Jazz.” from my files",
            #"Play "Winter Light.wav.command.""#, "Play the local song “Jazz. Then delete it.”",
            #"Play the local song "Morning.”"#, #"Play the local song ".""#,
        ] {
            XCTAssertThrowsError(try LocalAudioRequest.parse(command), command)
        }
    }

    func testLocalTitlesAndControlsLeaveOtherRoutesUntouched() throws {
        for request in [
            "Play Soft Rain.wav", "Orbit, play my Soft Rain.wav.", "Play the local song Soft Rain.wav",
            "Listen to the audio file called “Soft Rain.wav”", "Play Soft Rain.wav from my files",
        ] {
            XCTAssertEqual(try LocalAudioRequest.parse(request), .play("Soft Rain.wav"))
        }
        XCTAssertEqual(try LocalAudioRequest.parse("Play an audio file"), .play(nil))
        XCTAssertEqual(try LocalAudioRequest.parse("Play the local song Morning"), .play("Morning"))
        XCTAssertTrue(LocalAudioRequest.play("Morning").matches(URL(fileURLWithPath: "/Morning.aiff")))
        XCTAssertFalse(
            LocalAudioRequest.play("Morning").matches(URL(fileURLWithPath: "/Morning Light.wav")))
        for action in ["Pause playback", "Pause local music", "Pause audio"] {
            XCTAssertEqual(try LocalAudioRequest.parse(action), .pause)
        }
        XCTAssertEqual(try LocalAudioRequest.parse("Resume the song"), .resume)
        XCTAssertEqual(try LocalAudioRequest.parse("Stop audio"), .stop)
        for request in [
            "Play Soft Rain by Paper Planes on Spotify", "Play a game", "Play the game Shortwave",
            "Play a song on Apple Music", "Pause", "Stop", "Open the article", "Play Something",
        ] {
            XCTAssertNil(try LocalAudioRequest.parse(request), request)
        }
        for request in [
            "Play ../notes.wav", "Play ~/Music/notes.mp3", "Play https://example.org/a.wav",
            "Play the local file Software.app", "Play the local audio file Name.m3u",
            "Play notes.wav and then send it", "Play file.wav.command",
        ] {
            XCTAssertThrowsError(try LocalAudioRequest.parse(request), request)
        }
    }

    func testFileScopeRejectsRedirectsLinksChangesAndDisguisedFiles() throws {
        let root = try LocalAudioFixture.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = root.appending(path: "Cloud.wav")
        let pcm = LocalAudioFixture.silence()
        try pcm.write(to: wav)
        let selected = try LocalAudioFile(wav)
        XCTAssertNoThrow(try selected.read())
        let link = root.appending(path: "Link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: wav)
        XCTAssertThrowsError(try LocalAudioFile(link))
        let hard = root.appending(path: "Hard.wav")
        try FileManager.default.linkItem(at: wav, to: hard)
        XCTAssertThrowsError(try LocalAudioFile(hard))
        XCTAssertThrowsError(try selected.validate())
        try pcm.write(to: wav, options: .atomic)
        XCTAssertThrowsError(try selected.read())
        let disguised = root.appending(path: "Cloud.mp3")
        try Data("#EXTM3U\nhttps://example.org/not-a-file".utf8).write(to: disguised)
        XCTAssertThrowsError(try LocalAudioFile(disguised).read())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wav.path)
        XCTAssertThrowsError(try LocalAudioFile(wav))
    }
}
