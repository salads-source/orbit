import AVFAudio

/// Synthetic audio for opt-in speech tests. Never opens an input device.
public enum SyntheticVoice {
    enum Failure: Error { case unavailable, format }

    public static func samples(_ utterance: String, at url: URL) throws -> [Int16] {
        let speaker = Process()
        speaker.executableURL = URL(filePath: "/usr/bin/say")
        speaker.arguments = [
            "-v", "Samantha", "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@16000",
            utterance,
        ]
        try speaker.run()
        speaker.waitUntilExit()
        guard speaker.terminationStatus == 0 else { throw Failure.unavailable }
        let wav = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = wav.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
            wav.length > 0 && wav.length <= 30 * 16_000,
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(wav.length))
        else { throw Failure.format }
        try wav.read(into: buffer)
        guard let pcm = buffer.int16ChannelData?[0] else { throw Failure.format }
        return Array(UnsafeBufferPointer(start: pcm, count: Int(buffer.frameLength)))
    }
}
