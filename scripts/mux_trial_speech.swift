// Mux only synthetic say clips from a private trial folder. No audio input device.
import AVFoundation
import Foundation

enum Failure: Error { case usage, directory, input, wav, timing, video, encoder, output }
struct Voice: Decodable {
    let file: String
    let time: Double
}
struct FirstFrame: Decodable { let time: Double }

/// The descriptor is pinned to the recording directory. Never follow links
/// or reopen an unchecked path when reading the clip or its manifest.
func load(_ folder: Int32, _ name: String) throws -> Data {
    let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Failure.input }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
        info.st_nlink == 1, (1...2_000_000).contains(info.st_size),
        let data = try file.read(upToCount: Int(info.st_size)), data.count == info.st_size
    else { throw Failure.input }
    return data
}

/// Read the exact linear PCM format written by say --data-format=LEI16@16000.
/// Ignore non-audio chunks, including the alignment padding in a macOS WAV.
func samples(_ file: Data) throws -> Data.SubSequence {
    func number(_ offset: Int) -> Int {
        file.withUnsafeBytes {
            Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
    }
    guard file.count >= 44, file.prefix(4) == Data("RIFF".utf8),
        file[8..<12] == Data("WAVE".utf8), number(4) + 8 == file.count
    else { throw Failure.wav }
    var format = false
    var pcm: Data.SubSequence?
    var position = 12
    while position + 8 <= file.count {
        let size = number(position + 4)
        let start = position + 8
        let end = start + size
        guard end <= file.count else { throw Failure.wav }
        let tag = file[position..<(position + 4)]
        if tag == Data("fmt ".utf8) {
            // PCM tag 1, mono, 16 kHz, 32000 bytes/sec, block size 2, 16 bits.
            let expected: [UInt8] = [1, 0, 1, 0, 128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0]
            guard !format, file[start..<end].starts(with: expected) else { throw Failure.wav }
            format = true
        } else if tag == Data("data".utf8) {
            guard pcm == nil, size > 0, size.isMultiple(of: 2) else { throw Failure.wav }
            pcm = file[start..<end]
        }
        position = end + size % 2
    }
    guard position == file.count, format, let pcm else { throw Failure.wav }
    return pcm
}

func encode(_ root: URL, duration: Double, to output: URL) throws -> Int {
    let rate = 16_000
    let folder = open(root.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
    guard folder >= 0 else { throw Failure.directory }
    defer { close(folder) }
    var info = stat()
    guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
    else { throw Failure.directory }
    let decoder = JSONDecoder()
    guard let first = try load(folder, "frames.jsonl").split(separator: 10).first else {
        throw Failure.input
    }
    let zero = try decoder.decode(FirstFrame.self, from: first).time
    let lines = try load(folder, "speech.jsonl").split(separator: 10)
    let events = try lines.map { try decoder.decode(Voice.self, from: $0) }.sorted { $0.time < $1.time }
    let length = Int((duration * Double(rate)).rounded())
    guard !events.isEmpty,
        let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
            channels: 1, interleaved: false),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)),
        let channel = buffer.int16ChannelData?[0]
    else { throw Failure.encoder }
    buffer.frameLength = buffer.frameCapacity
    channel.initialize(repeating: 0, count: length)
    var end = 0
    for event in events {
        guard event.file.range(of: #"^[0-9]+\.wav\z"#, options: .regularExpression) != nil else {
            throw Failure.input
        }
        let offset = event.time - zero
        guard (0..<duration).contains(offset) else { throw Failure.timing }
        let start = Int((offset * Double(rate)).rounded())
        let clip = try samples(load(folder, event.file))
        guard start >= end, start + clip.count / 2 <= length else { throw Failure.timing }
        clip.withUnsafeBytes { bytes in
            UnsafeMutableRawPointer(channel + start).copyMemory(
                from: bytes.baseAddress!, byteCount: bytes.count)
        }
        end = start + clip.count / 2
    }
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000,
    ]
    let audio = try AVAudioFile(
        forWriting: output, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
    try audio.write(from: buffer)
    return events.count
}

func mux(_ root: URL, _ source: URL, _ output: URL) async throws {
    let fm = FileManager.default
    guard output.pathExtension.lowercased() == "mp4", !fm.fileExists(atPath: output.path) else {
        throw Failure.output
    }
    let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard source.pathExtension.lowercased() == "mp4", attributes.isRegularFile == true,
        attributes.isSymbolicLink != true
    else { throw Failure.video }
    let video = AVURLAsset(url: source)
    let tracks = try await video.load(.tracks)
    let duration = try await video.load(.duration)
    let active = duration.seconds - 1.75
    guard tracks.count == 1, let picture = tracks.first, picture.mediaType == .video,
        active > 0, active <= 180.001,
        try await picture.load(.naturalSize) == CGSize(width: 1536, height: 960),
        let format = try await picture.load(.formatDescriptions).first,
        CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264
    else { throw Failure.video }
    let stage = output.deletingLastPathComponent().appending(path: ".speech-\(UUID().uuidString)")
    try fm.createDirectory(
        at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: stage) }
    let m4a = stage.appending(path: "commands.m4a")
    let mp4 = stage.appending(path: "mux.mp4")
    let count = try encode(root, duration: active, to: m4a)
    let speech = AVURLAsset(url: m4a)
    let movie = AVMutableComposition()
    guard let track = try await speech.loadTracks(withMediaType: .audio).first,
        let v = movie.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
        let a = movie.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw Failure.encoder }
    let audioLength = try await speech.load(.duration)
    guard abs(audioLength.seconds - active) < 0.07 else { throw Failure.encoder }
    try v.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: picture, at: .zero)
    try a.insertTimeRange(CMTimeRange(start: .zero, duration: audioLength), of: track, at: .zero)
    guard let session = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough)
    else { throw Failure.encoder }
    if #available(macOS 15, *) {
        try await session.export(to: mp4, as: .mp4)
    } else {
        session.outputURL = mp4
        session.outputFileType = .mp4
        await session.export()
        guard session.status == .completed else { throw Failure.encoder }
    }
    let result = AVURLAsset(url: mp4)
    guard try await result.load(.duration) == duration,
        try await result.loadTracks(withMediaType: .audio).count == 1,
        try await result.loadTracks(withMediaType: .video).count == 1
    else { throw Failure.output }
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mp4.path)
    try fm.moveItem(at: mp4, to: output)
    print("Added \(count) synthetic commands. Video track passed through unchanged.")
}

do {
    let arguments = CommandLine.arguments
    guard arguments.count == 4 else { throw Failure.usage }
    try await mux(URL(filePath: arguments[1]), URL(filePath: arguments[2]), URL(filePath: arguments[3]))
} catch {
    let reason = (error as? Failure).map { String(describing: $0) } ?? "media or file error"
    FileHandle.standardError.write(
        Data("Could not add speech (\(reason)). Expected TAKE_DIRECTORY SILENT.mp4 OUTPUT.mp4\n".utf8))
    exit(1)
}
