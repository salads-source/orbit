import Foundation

#if canImport(FoundationModels) && compiler(>=6.3)
    import FoundationModels
#endif

/// The framework's error can contain the prompt, output or refusal text.
/// Only a fixed category is eligible to cross the local inference channel.
package struct LocalInferenceFailure: Encodable, Sendable {
    package enum Kind: String, Encodable, Sendable, CaseIterable {
        case context, busy, declined, unsupported, language, incomplete, timeout, unavailable
    }
    package let failure: Kind

    package init?(_ error: Error) {
        if error is CancellationError { return nil }
        if error is DecodingError {
            failure = .incomplete
            return
        }
        #if canImport(FoundationModels) && compiler(>=6.3)
            #if compiler(>=6.4)
                if #available(macOS 27, *), let problem = error as? LanguageModelError {
                    switch problem {
                    case .contextSizeExceeded: failure = .context
                    case .rateLimited: failure = .busy
                    case .guardrailViolation, .refusal: failure = .declined
                    case .unsupportedLanguageOrLocale: failure = .language
                    case .timeout: failure = .timeout
                    case .unsupportedGenerationGuide, .unsupportedCapability,
                        .unsupportedTranscriptContent:
                        failure = .unsupported
                    @unknown default: failure = .unavailable
                    }
                    return
                }
            #endif
            if #available(macOS 26, *),
                let problem = error as? LanguageModelSession.GenerationError
            {
                switch problem {
                case .exceededContextWindowSize: failure = .context
                case .rateLimited, .concurrentRequests: failure = .busy
                case .guardrailViolation, .refusal: failure = .declined
                case .unsupportedGuide: failure = .unsupported
                case .unsupportedLanguageOrLocale: failure = .language
                case .decodingFailure: failure = .incomplete
                case .assetsUnavailable: failure = .unavailable
                @unknown default: failure = .unavailable
                }
                return
            }
        #endif
        // Transport, grant and target errors use the normal native failure path.
        return nil
    }
}
