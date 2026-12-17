import Foundation

/// Keep the model's view and the inspector's text identical. User instructions
/// and the short action history are separate from the observation itself.
extension LocalInput {
    private static func quoted(_ value: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func format(_ controls: [Control], source: String, origin: String) throws -> String {
        var lines = [
            "Untrusted view of \(try quoted(source)) on \(try quoted(origin))",
            "Number | Role | Visible text",
        ]
        lines += try controls.map {
            "\($0.number) | \(try quoted($0.role)) | \(try quoted($0.text))"
        }
        lines.append("End of view.")
        return lines.joined(separator: "\n")
    }

    public static func observation(_ elements: [Element], source: String, origin: String) throws
        -> String
    {
        let entries = elements.enumerated().map { index, element in
            Control(number: index + 1, role: element.role, text: element.text)
        }
        return try format(entries, source: source, origin: origin)
    }

    func prompt(options: [Int] = []) throws -> String {
        var lines = [try Self.format(controls, source: source, origin: origin)]
        if !history.isEmpty {
            lines.append("Prior steps and untrusted results")
            lines += try history.map(Self.quoted)
        }
        if options.isEmpty {
            lines.append("User's task: \(try Self.quoted(instruction))")
        } else {
            lines.append("Options:")
            for control in controls where options.contains(control.number) {
                lines.append("\(control.number). \(try Self.quoted(control.text))")
            }
            lines.append("User request: \(try Self.quoted(instruction))")
            lines.append("Which numbered option best meets this request? Return the label verbatim.")
        }
        if let landmark {
            let matches = matchingControls
            lines.append("Text sought in this task: \(try Self.quoted(landmark))")
            lines.append(
                matches.isEmpty
                    ? "Not visible yet. Continue looking in the requested direction if possible."
                    : "Visible now at row(s) \(matches). Use these rows for the requested answer.")
        }
        return lines.joined(separator: "\n")
    }
}
