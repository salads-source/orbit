import Darwin
import Foundation
import OrbitCore

/// Stage a private copy in a user-chosen local directory. Final publication
/// is a same-directory exclusive rename. A human-created file always wins.
final class PDFExport: Sendable {
    private let directory: DocumentFolder
    private let parent: Int32
    private let temporary: String
    private let name: String
    private let inode: ino_t
    private let stamp: timespec
    private let size: Int64
    private static let failed = UserIssue(
        "Couldn’t save a new copy. Choose a different local filename. No existing file was replaced.")

    private init(
        _ directory: DocumentFolder, _ parent: Int32, _ temporary: String, _ name: String, _ info: stat
    ) {
        self.directory = directory
        self.parent = parent
        self.temporary = temporary
        self.name = name
        inode = info.st_ino
        stamp = info.st_ctimespec
        size = info.st_size
    }

    deinit {
        var live = stat()
        if fstatat(parent, temporary, &live, AT_SYMLINK_NOFOLLOW) == 0,
            live.st_ino == inode, live.st_dev == directory.device,
            live.st_size == size, live.st_ctimespec.tv_sec == stamp.tv_sec,
            live.st_ctimespec.tv_nsec == stamp.tv_nsec
        {
            _ = unlinkat(parent, temporary, 0)
        }
        Darwin.close(parent)
    }

    static func stage(_ data: Data, at url: URL) throws -> PDFExport {
        let name = url.lastPathComponent
        guard url.isFileURL, (url.host ?? "").isEmpty, url.fragment == nil, url.query == nil,
            !name.hasPrefix("."), !name.hasPrefix("~"), !name.contains(":"), !name.contains("\\"),
            name.rangeOfCharacter(from: .controlCharacters) == nil,
            url.pathExtension.lowercased() == "pdf", name.utf8.count <= 220,
            data.starts(with: "%PDF-".utf8), data.count <= PDFSource.maxBytes
        else { throw failed }
        let directory = try DocumentFolder(url.deletingLastPathComponent())
        let parent = open(directory.url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw failed }
        var transferred = false
        defer { if !transferred { Darwin.close(parent) } }
        guard try directory.confirms(parent) else { throw failed }
        let temporary = ".reader-\(UUID().uuidString).tmp"
        let fd = openat(parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw failed }
        defer {
            if !transferred {
                var a = stat(), b = stat()
                if fstat(fd, &a) == 0, fstatat(parent, temporary, &b, AT_SYMLINK_NOFOLLOW) == 0,
                    a.st_ino == b.st_ino, a.st_dev == b.st_dev
                {
                    _ = unlinkat(parent, temporary, 0)
                }
            }
            Darwin.close(fd)
        }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw failed }
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if n == -1 && errno == EINTR { continue }
                guard n > 0 else { throw failed }
                offset += n
            }
        }
        var info = stat()
        guard fsync(fd) == 0, fstat(fd, &info) == 0, info.st_size == data.count,
            info.st_nlink == 1, info.st_dev == directory.device, info.st_uid == getuid()
        else { throw failed }
        var verified = Data(count: data.count)
        let read = verified.withUnsafeMutableBytes { pread(fd, $0.baseAddress, data.count, 0) }
        guard read == data.count, verified == data else { throw failed }
        transferred = true
        return PDFExport(directory, parent, temporary, name, info)
    }

    func publish() throws {
        var info = stat()
        guard try directory.confirms(parent),
            fstatat(parent, temporary, &info, AT_SYMLINK_NOFOLLOW) == 0,
            info.st_ino == inode, info.st_dev == directory.device, info.st_size == size,
            info.st_nlink == 1,
            info.st_ctimespec.tv_sec == stamp.tv_sec, info.st_ctimespec.tv_nsec == stamp.tv_nsec,
            renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0
        else { throw Self.failed }
        var final = stat()
        guard fstatat(parent, name, &final, AT_SYMLINK_NOFOLLOW) == 0,
            final.st_ino == inode, final.st_dev == directory.device, final.st_size == size,
            try directory.confirms(parent)
        else {
            throw UserIssue("Publication could not be confirmed. Check the folder before saving again.")
        }
    }
}
