import Foundation
import OrbitCore

/// A local draft, never an instruction to the planner. Only a reviewed FileRequest
/// can reach the file manager, which independently resolves and checks every path.
struct FileInstruction: Equatable, Sendable {
    let operation: FileOperation
    let source: String
    let destination: String
    let text: String

    init(_ instruction: String) throws {
        let line = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.utf8.count <= 8192, let space = line.firstIndex(of: " ") else {
            throw Self.syntax
        }
        let body = String(line[line.index(after: space)...]).trimmingCharacters(in: .whitespaces)
        switch line[..<space].lowercased() {
        case "move", "rename":
            let (from, to) = try Self.split(body, at: " to ")
            source = try Self.path(from)
            destination = try Self.path(to)
            guard source != destination else { throw UserIssue("Choose a different destination.") }
            guard destination.lowercased() != "orbit trash" else {
                throw UserIssue("Use Trash followed by the file name to move it to Orbit Trash.")
            }
            operation = .move
            text = ""
        case "trash":
            operation = .trash
            source = try Self.path(body)
            destination = ""
            text = ""
        case "create", "replace":
            let (name, content) = try Self.split(body, at: " with text ")
            guard !content.isEmpty else { throw Self.syntax }
            operation = line[..<space].lowercased() == "create" ? .create : .edit
            source = operation.needsSource ? try Self.path(name) : ""
            destination = operation.needsDestination ? try Self.path(name) : ""
            text = content
        default:
            throw Self.syntax
        }
    }

    private static var syntax: UserIssue {
        UserIssue(
            "Enter one move, rename, create, replace or trash instruction. See the examples below.")
    }

    private static func split(_ value: String, at separator: String) throws -> (String, String) {
        var start = value.startIndex
        if value.first == "\"" {
            guard let close = value.dropFirst().firstIndex(of: "\"") else { throw syntax }
            start = value.index(after: close)
        }
        guard
            let cut = value.range(
                of: separator, options: .caseInsensitive, range: start..<value.endIndex)
        else { throw syntax }
        return (String(value[..<cut.lowerBound]), String(value[cut.upperBound...]))
    }

    private static func path(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let quoted = trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count > 1
        let name = quoted ? String(trimmed.dropFirst().dropLast()) : trimmed
        if !quoted
            && [" to ", " and then ", " with text "].contains(where: {
                name.range(of: $0, options: .caseInsensitive) != nil
            })
        {
            throw UserIssue("Put double quotes around each file name to make the paths clear.")
        }
        guard !name.isEmpty, !name.hasPrefix("~"), !name.contains("\""),
            !name.contains("\\"), !name.contains(":"),
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
            })
        else {
            throw UserIssue("Use a path inside the chosen folder, such as Archive/notes.txt.")
        }
        return name
    }

    func request(folder: String, task: String) -> FileRequest {
        FileRequest(
            folder: folder, task: task, operation: operation, source: source,
            destination: destination, text: text)
    }
}
