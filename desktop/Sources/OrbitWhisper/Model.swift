import Foundation
import OrbitCore

/// The client can only download known model weights. IDs never become arbitrary paths or URLs.
struct SpeechModel: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let bytes: Int64
    let digest: String

    static let revision = "5359861c739e955e79d9a303bcbc70fb988958b1"
    static let all: [SpeechModel] = [
        .init(
            id: "tiny.en", title: "Tiny · English", bytes: 77_704_715,
            digest: "921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f"),
        .init(
            id: "tiny", title: "Tiny · Multilingual", bytes: 77_691_713,
            digest: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21"),
        .init(
            id: "base.en", title: "Base · English", bytes: 147_964_211,
            digest: "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002"),
        .init(
            id: "base", title: "Base · Multilingual", bytes: 147_951_465,
            digest: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe"),
        .init(
            id: "small.en", title: "Small · English", bytes: 487_614_201,
            digest: "c6138d6d58ecc8322097e0f987c32f1be8bb0a18532a3f88f734d1bbf9c41e5d"),
        .init(
            id: "small", title: "Small · Multilingual", bytes: 487_601_967,
            digest: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"),
    ]

    static func lookup(_ id: String) throws -> SpeechModel {
        guard let model = all.first(where: { $0.id == id }) else { throw WhisperError.unknownModel }
        return model
    }

    var file: String { "ggml-\(id).bin" }
    var language: String { id.hasSuffix(".en") ? "en" : "auto" }
    var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    var remote: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/\(Self.revision)/\(file)")!
    }
}

enum WhisperError: LocalizedError {
    case unknownModel, missingRuntime, missingModel, invalidModel, untrustedDownload, storage,
        download, noSpeech, duration, transcription, deadline

    var errorDescription: String? {
        switch self {
        case .unknownModel: "Select a supported Whisper model."
        case .missingRuntime:
            "The Whisper helper is missing. Run make whisper and rebuild \(Brand.name)."
        case .missingModel: "Download this model in Voice settings first."
        case .invalidModel: "The model failed verification. Remove it and download it again."
        case .untrustedDownload: "The download location or file size did not match the selected model."
        case .storage: "Check disk space and access to the speech models folder."
        case .download: "The model download failed. Check the connection and try again."
        case .noSpeech: "No clear speech was detected."
        case .duration: "Keep each voice instruction under two minutes."
        case .transcription: "The local Whisper helper could not transcribe this instruction."
        case .deadline: "Transcription timed out. Try a smaller model or shorter instruction."
        }
    }
}
