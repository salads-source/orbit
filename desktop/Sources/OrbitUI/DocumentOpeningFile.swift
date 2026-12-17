import AppKit
import ApplicationServices
import Darwin
import OrbitCore

/// The grant names the directory itself. Replacing it at the same path
/// must not transfer the grant to another folder on a later Live turn.
struct DocumentFolder: Equatable, Sendable {
    let url: URL
    let device: dev_t
    private let inode: ino_t
    private let created: timespec
    static let stale = UserIssue("The folder or document changed. Choose it again.")

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.device == rhs.device && lhs.inode == rhs.inode
            && lhs.created.tv_sec == rhs.created.tv_sec && lhs.created.tv_nsec == rhs.created.tv_nsec
    }

    init(_ url: URL) throws {
        let path = url.path
        guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
            path.hasPrefix("/"), path.utf8.count <= 2048, path != "/",
            !path.split(separator: "/").contains(where: {
                $0.hasPrefix(".")
                    || ["app", "bundle", "appex", "plugin", "workflow", "framework"]
                        .contains((String($0) as NSString).pathExtension.lowercased())
            }),
            path.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw Self.stale }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Self.stale }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
            try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw Self.stale }
        self.url = url
        self.device = info.st_dev
        self.inode = info.st_ino
        self.created = info.st_birthtimespec
    }

    func confirms(_ descriptor: Int32) throws -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            return false
        }
        return try Self(url) == self
    }

    func file(_ match: FileMatch, for application: DocumentOpeningRequest.Application = .preview) throws
        -> URL
    {
        let components = match.relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.count <= 7,
            components.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasPrefix("~") }),
            match.relative.rangeOfCharacter(from: .controlCharacters) == nil,
            !match.relative.contains("\\"), !match.relative.contains(":"),
            let name = components.last, name.filter({ $0 == "." }).count == 1,
            components.dropLast().allSatisfy({ !$0.contains(".") }),
            application.extensions.contains((String(name) as NSString).pathExtension.lowercased()),
            application != .textEdit || (1...16_384).contains(match.size)
        else { throw Self.stale }
        return url.appending(path: match.relative, directoryHint: .notDirectory)
    }
}

/// Hold the selected inode through dispatch and send its file reference
/// instead of reopening an arbitrary path supplied by the request.
final class DocumentOpeningFile: Sendable {
    private let descriptor: Int32
    private let folder: DocumentFolder
    private let initial: stat
    let url: URL
    let reference: URL
    let application: DocumentOpeningRequest.Application

    init(
        folder: DocumentFolder, match: FileMatch,
        application: DocumentOpeningRequest.Application = .preview
    ) throws {
        let url = try folder.file(match, for: application)
        guard try DocumentFolder(folder.url) == folder else { throw DocumentFolder.stale }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw DocumentFolder.stale }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == folder.device, info.st_uid == getuid(),
            info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o6111 == 0, info.st_nlink == 1,
            info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0,
            info.st_size == match.size, info.st_size > 0,
            abs(
                Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                    - match.modified) < 0.000_001,
            (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false,
            Self.hasSignature(fd, ext: url.pathExtension.lowercased(), size: info.st_size),
            let reference = (url as NSURL).fileReferenceURL()
        else {
            close(fd)
            throw UserIssue("The selected file changed or has an unsupported format.")
        }
        self.descriptor = fd
        self.folder = folder
        self.initial = info
        self.url = url
        self.reference = reference
        self.application = application
    }

    deinit { close(descriptor) }

    /// Read the authenticated file descriptor. Never reopen the name to get content.
    func pdfData() throws -> Data {
        guard application == .reader, url.pathExtension.lowercased() == "pdf",
            (1...8_388_608).contains(initial.st_size)
        else { throw UserIssue("Choose a local PDF up to 8 MiB.") }
        try validate()
        let size = Int(initial.st_size)
        var bytes = Data(count: size)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { throw DocumentFolder.stale }
            var offset = 0
            while offset < size {
                try Task.checkCancellation()
                let received = pread(descriptor, base.advanced(by: offset), size - offset, off_t(offset))
                if received == -1 && errno == EINTR { continue }
                guard received > 0 else { throw DocumentFolder.stale }
                offset += received
            }
        }
        try validate()
        return bytes
    }

    func validate() throws {
        guard try DocumentFolder(folder.url) == folder else { throw DocumentFolder.stale }
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw DocumentFolder.stale }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == initial.st_dev, info.st_ino == initial.st_ino,
            info.st_size == initial.st_size, info.st_nlink == 1,
            info.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec,
            info.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec,
            (reference as NSURL).filePathURL?.path == url.path
        else { throw DocumentFolder.stale }
    }

    /// Preview checks signatures. TextEdit accepts only bounded, locally
    /// validated UTF-8. No bytes are forwarded to a planner or journal.
    private static func hasSignature(_ fd: Int32, ext: String, size: Int64) -> Bool {
        if ext == "txt" || ext == "text" {
            guard (1...16_384).contains(size) else { return false }
            var bytes = Data(count: Int(size))
            let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, Int(size), 0) }
            guard count == size, let text = String(data: bytes, encoding: .utf8),
                !text.unicodeScalars.contains(where: {
                    CharacterSet.controlCharacters.contains($0) && !["\t", "\n", "\r"].contains($0)
                })
            else { return false }
            let start = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !["#!", "<", #"{\rtf"#, "%pdf-", "bplist", "begin tell", "tell application "]
                .contains(where: { start.hasPrefix($0) })
        }
        var head = [UInt8](repeating: 0, count: 8)
        guard pread(fd, &head, 8, 0) == 8 else { return false }
        switch ext {
        case "pdf":
            guard head.starts(with: "%PDF-".utf8) else { return false }
            let length = Int(min(size, 1024))
            var tail = Data(count: length)
            let count = tail.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress, length, size - Int64(length))
            }
            return count == length && tail.range(of: Data("%%EOF".utf8)) != nil
        case "png": return head == [137, 80, 78, 71, 13, 10, 26, 10]
        case "jpg", "jpeg": return head.starts(with: [255, 216, 255])
        case "gif": return head.starts(with: "GIF87a".utf8) || head.starts(with: "GIF89a".utf8)
        case "tif", "tiff":
            return head.starts(with: [73, 73, 42, 0]) || head.starts(with: [77, 77, 0, 42])
        default: return false
        }
    }
}

enum DocumentOpeningPreview {
    static let bundle = "com.apple.Preview"
    static let url = URL(filePath: "/System/Applications/Preview.app", directoryHint: .isDirectory)
    @MainActor static func send(
        _ file: DocumentOpeningFile, app: CommandApp, isolatedTest: Bool = false
    ) async throws -> pid_t {
        try await DocumentOpeningRequest.Application.preview.send(
            file, app: app, isolatedTest: isolatedTest)
    }
    static func confirms(pid: pid_t, file: DocumentOpeningFile) -> Bool {
        DocumentOpeningRequest.Application.preview.confirms(pid: pid, file: file)
    }
}

extension DocumentOpeningRequest.Application {
    var bundle: String {
        switch self {
        case .reader: Brand.bundleIdentifier
        case .preview: DocumentOpeningPreview.bundle
        case .textEdit: "com.apple.TextEdit"
        }
    }
    var url: URL {
        switch self {
        case .reader: Bundle.main.bundleURL
        case .preview: DocumentOpeningPreview.url
        case .textEdit: URL(filePath: "/System/Applications/TextEdit.app", directoryHint: .isDirectory)
        }
    }

    var formats: String {
        switch self {
        case .reader: "PDF"
        case .preview: "PDF and image"
        case .textEdit: "plain text"
        }
    }

    func matches(_ app: CommandApp) -> Bool {
        self != .reader && app.bundle == bundle && app.url.isFileURL && (app.url.host ?? "").isEmpty
            && app.url.query == nil && app.url.fragment == nil && app.url.path == url.path
    }

    @MainActor func send(
        _ file: DocumentOpeningFile, app: CommandApp, isolatedTest: Bool = false
    ) async throws -> pid_t {
        guard file.application == self, matches(app),
            try CommandEnvironment.app(at: app.url) == app
        else { throw UserIssue("Apple \(rawValue) changed. Check the app and try again.") }
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        config.activates = false
        config.promptsUserIfNeeded = false
        config.allowsRunningApplicationSubstitution = false
        if isolatedTest {
            #if DEBUG
                guard self == .preview,
                    ProcessInfo.processInfo.environment["ORBIT_PREVIEW_TEST"] == "isolated",
                    app.pid == nil,
                    NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
                else { throw UserIssue("The isolated Preview fixture is unavailable.") }
                config.createsNewApplicationInstance = true
                config.arguments = ["-ApplePersistenceIgnoreState", "YES"]
            #else
                throw UserIssue("The isolated Preview fixture is unavailable.")
            #endif
        }
        try file.validate()
        let opened = try await NSWorkspace.shared.open(
            [file.reference], withApplicationAt: app.url, configuration: config)
        guard !opened.isTerminated, opened.bundleIdentifier == bundle,
            opened.bundleURL?.path == url.path, app.pid == nil || app.pid == opened.processIdentifier
        else { throw UserIssue("Check \(rawValue) before trying again. The handoff is uncertain.") }
        return opened.processIdentifier
    }

    /// No permission prompt, window enumeration, titles or document content.
    /// Only compare the launched process's front document to the selected URL.
    func confirms(pid: pid_t, file: DocumentOpeningFile) -> Bool {
        guard file.application == self, AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
                == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return false }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.25)
        var document: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &document)
                == .success,
            let address = document as? String, let url = URL(string: address), url.isFileURL,
            (url.host ?? "").isEmpty, url.path == file.url.path
        else { return false }
        return (try? file.validate()) != nil
    }
}
