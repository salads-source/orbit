import AVFoundation
import Darwin
import Foundation
import OrbitCore
import UniformTypeIdentifiers

/// Pin one local file during the grant. AVFoundation only sees a bounded
/// immutable copy, so replacing the original cannot redirect later reads.
final class LocalAudioFile: Sendable {
    static let limit = 32 * 1024 * 1024
    static let invalid = UserIssue(
        "Choose one supported audio file on this Mac, up to 32 MiB. Links and cloud placeholders stay closed."
    )
    let url: URL
    private let folder: DocumentFolder
    private let descriptor: Int32
    private let identity: stat

    init(_ url: URL) throws {
        let name = url.lastPathComponent
        guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
            name.filter({ $0 == "." }).count == 1, !name.hasPrefix("."), !name.hasPrefix("~"),
            !name.contains(":"), !name.contains("\\"),
            !url.path.unicodeScalars.contains(where: {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
            }),
            LocalAudioRequest.formats.contains(url.pathExtension.lowercased())
        else { throw Self.invalid }
        folder = try DocumentFolder(url.deletingLastPathComponent())
        // O_EVTONLY checks flags before opening a potentially dataless file for reading.
        let metadata = open(url.path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard metadata >= 0 else { throw Self.invalid }
        defer { close(metadata) }
        var info = stat()
        guard fstat(metadata, &info) == 0, info.st_dev == folder.device,
            info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o6111 == 0,
            info.st_uid == getuid(), info.st_nlink == 1,
            info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0,
            (12...Int64(Self.limit)).contains(info.st_size),
            (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false
        else { throw Self.invalid }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.invalid }
        var current = stat()
        guard fstat(fd, &current) == 0, Self.same(info, current) else {
            close(fd)
            throw DocumentFolder.stale
        }
        descriptor = fd
        identity = current
        self.url = url
    }

    deinit { close(descriptor) }

    private static func same(_ original: stat, _ current: stat) -> Bool {
        original.st_dev == current.st_dev && original.st_ino == current.st_ino
            && original.st_size == current.st_size && current.st_nlink == 1
            && original.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec
            && original.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
            && original.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec
            && original.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec
    }

    func validate() throws {
        guard try DocumentFolder(folder.url) == folder else { throw DocumentFolder.stale }
        let fd = open(url.path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw DocumentFolder.stale }
        defer { close(fd) }
        var current = stat()
        guard fstat(fd, &current) == 0, Self.same(identity, current) else {
            throw DocumentFolder.stale
        }
    }

    func read() throws -> LocalAudioBytes {
        try validate()
        let size = Int(identity.st_size)
        var bytes = Data(count: size)
        let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, size, 0) }
        guard count == size else { throw DocumentFolder.stale }
        try validate()
        let ext = url.pathExtension.lowercased()
        let kind = bytes[8..<12]
        switch ext {
        case "wav":
            guard bytes.starts(with: "RIFF".utf8), kind.elementsEqual("WAVE".utf8) else {
                throw Self.invalid
            }
        case "aif", "aiff":
            guard bytes.starts(with: "FORM".utf8),
                kind.elementsEqual("AIFF".utf8) || kind.elementsEqual("AIFC".utf8)
            else { throw Self.invalid }
        case "mp3":
            guard bytes.starts(with: "ID3".utf8) || (bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0)
            else { throw Self.invalid }
        case "m4a":
            guard bytes[4..<8].elementsEqual("ftyp".utf8),
                kind.elementsEqual("M4A ".utf8) || kind.elementsEqual("isom".utf8)
                    || kind.elementsEqual("mp42".utf8)
            else { throw Self.invalid }
        default: throw Self.invalid
        }
        guard let type = UTType(filenameExtension: ext), type.conforms(to: .audio) else {
            throw Self.invalid
        }
        return LocalAudioBytes(bytes: bytes, type: type.identifier, ext: ext)
    }
}

/// The private URL has no network handler, file path or user metadata.
/// Only the selected byte range can be served by this loader.
final class LocalAudioBytes: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    private let bytes: Data
    private let type: String
    private let url: URL
    private let queue = DispatchQueue(label: "local-audio.loader")

    init(bytes: Data, type: String, ext: String) {
        self.bytes = bytes
        self.type = type
        url = URL(string: "orbit-audio://local/" + UUID().uuidString + "." + ext)!
    }

    @MainActor func asset() -> AVURLAsset {
        let asset = AVURLAsset(
            url: url,
            options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
                AVURLAssetAllowsCellularAccessKey: false,
                AVURLAssetAllowsExpensiveNetworkAccessKey: false,
                AVURLAssetAllowsConstrainedNetworkAccessKey: false,
            ])
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard request.request.url == url else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = type
            info.contentLength = Int64(bytes.count)
            info.isByteRangeAccessSupported = true
        }
        if let range = request.dataRequest {
            let start = max(range.requestedOffset, range.currentOffset)
            guard start >= 0, start <= bytes.count, range.requestedOffset >= 0,
                range.requestedLength >= 0
            else { return false }
            let count =
                range.requestsAllDataToEndOfResource
                ? bytes.count - Int(start)
                : min(
                    bytes.count - Int(start), range.requestedLength - Int(start - range.requestedOffset))
            guard count >= 0 else { return false }
            if count > 0 {
                range.respond(with: bytes.subdata(in: Int(start)..<(Int(start) + count)))
            }
        }
        request.finishLoading()
        return true
    }
}
