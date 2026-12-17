import Foundation
import OrbitCore

/// A folder gives this request one bounded name search. It grants no
/// playback until the user selects a particular result on the review panel.
struct LocalAudioSearch {
    struct Option: Identifiable, Equatable {
        let id = UUID()
        let file: FileMatch
    }

    let folder: DocumentFolder
    let options: [Option]
    let limited: Bool

    @MainActor static func find(
        _ root: URL, request: LocalAudioRequest, studio: Studio,
        check: @MainActor () throws -> Void
    ) async throws -> Self {
        guard case .play(let name) = request else { throw LocalAudioFile.invalid }
        let folder = try await Task.detached { try DocumentFolder(root) }.value
        try check()
        let search = FileSearch(
            folder: root.path, query: name ?? "", extensions: LocalAudioRequest.formats,
            order: .name, policy: studio.textPolicy("files"))
        let result = try await studio.client.call("search_files", search, as: FileResults.self)
        try check()
        var options = [Option]()
        for match in result.matches.prefix(32) {
            let components = match.relative.split(separator: "/", omittingEmptySubsequences: false)
            guard (1...7).contains(components.count),
                components.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasPrefix("~") }),
                components.dropLast().allSatisfy({ !$0.contains(".") }),
                components.last?.filter({ $0 == "." }).count == 1,
                !match.relative.contains(":"), !match.relative.contains("\\"),
                !match.relative.unicodeScalars.contains(where: {
                    $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                }),
                (12...Int64(LocalAudioFile.limit)).contains(match.size)
            else { continue }
            let file = root.appending(path: match.relative, directoryHint: .notDirectory)
            guard request.matches(file) else { continue }
            var permitted = true
            for name in Set([match.relative, file.lastPathComponent, file.path]) {
                let result = try? await studio.protectText(name)
                try check()
                guard result?.text == name, result?.labels == ["PUBLIC"] else {
                    permitted = false
                    break
                }
            }
            if permitted { options.append(Option(file: match)) }
        }
        guard try await Task.detached(operation: { try DocumentFolder(root) }).value == folder
        else { throw DocumentFolder.stale }
        try check()
        return Self(folder: folder, options: options, limited: result.truncated)
    }

    @MainActor func verify(_ option: Option, in studio: Studio) async throws {
        guard options.contains(option),
            try await Task.detached(operation: { try DocumentFolder(folder.url) }).value == folder
        else { throw DocumentFolder.stale }
        let request = FileCheck(
            folder: folder.url.path, relative: option.file.relative, stamp: option.file.stamp,
            excerpt: false, policy: studio.textPolicy("files"))
        _ = try await studio.client.call("inspect_file", request, as: FilteredExcerpt.self)
    }
}
