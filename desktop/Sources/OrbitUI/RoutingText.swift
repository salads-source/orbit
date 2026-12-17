import Foundation
import OrbitCore

/// Keep destinations on this Mac. An ambiguous reference invalidates the entire
/// field, including any addresses parsed before it. Never send it as plain prose.
struct RoutingText {
    enum Purpose {
        case instruction
        case evidence
    }

    let masked: String
    let addresses: [String: String]
    private let safe: Bool

    init(_ request: String, purpose: Purpose = .instruction) {
        let result = Self.protect(request, purpose: purpose)
        masked = result?.text ?? ""
        addresses = result?.references ?? [:]
        safe = result != nil
    }

    func requireSafe() throws {
        guard safe else {
            throw UserIssue(
                "Remove email addresses and folder paths. Use a complete HTTPS site without a login, query or fragment."
            )
        }
    }

    // Keep these conservative text checks in sync with suggestions_contract.py.
    private static let filename =
        #"(?i)^[\p{L}\p{N}_-]+(?:\.[0-9]+)*\.(?:pdf|pages|numbers|key|docx?|xlsx?|pptx?|txt|csv|tsv|md|markdown|zip|png|jpe?g|gif|mp[34]|mov|rtf|html?|json|py|swift|js|log|env|dmg|pkg|exe)$"#
    private static let reference =
        #"(?i)(?:[/\\@∕⁄]|%[a-f0-9]{2}|\b(?:https?|ftp|file|mailto|data|javascript):|\blocalhost\b|::|(?:[a-f0-9]{1,4}:){3}|\.[\p{L}_-]|[。｡][\p{L}\p{N}]|(?:\d{1,3}\.){3}\d+|\?[^?]*=)"#

    private static func protect(_ request: String, purpose: Purpose)
        -> (text: String, references: [String: String])?
    {
        guard request.unicodeScalars.count <= 4096,
            !request.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && !$0.properties.isWhitespace
            })
        else { return nil }
        var references = [String: String]()
        var names = [String: String]()
        let prefix = purpose == .instruction ? "destination" : "source"
        var index = 1
        var output = ""
        var cursor = request.startIndex
        for item in request.split(whereSeparator: \.isWhitespace) {
            let token = TaskOutline.unwrappedSiteToken(String(item))
            let normalized = token.precomposedStringWithCompatibilityMapping
            guard normalized.range(of: reference, options: .regularExpression) != nil else { continue }
            let plain = token.hasSuffix(".") ? String(token.dropLast()) : token
            if plain.range(of: filename, options: .regularExpression) != nil
                || ["e.g.", "i.e."].contains(token.lowercased())
            {
                continue
            }
            guard case .website(let address, nil) = try? CommandIntent.parse(token) else { return nil }
            let name: String
            if let existing = names[address] {
                name = existing
            } else {
                while request.localizedCaseInsensitiveContains("\(prefix)-\(index).invalid") {
                    index += 1
                }
                name = "\(prefix)-\(index).invalid"
                references[name] = address
                names[address] = name
                index += 1
            }
            output += request[cursor..<item.startIndex]
            let ending = token.hasSuffix(".") || token.hasSuffix("?") ? String(token.suffix(1)) : ""
            output += String(item).replacingOccurrences(of: token, with: name + ending)
            cursor = item.endIndex
        }
        output += request[cursor...]
        return (output, references)
    }
}
