import Foundation
import OSLog
// Concurrency-safety: the framework's session and request types are not Sendable and `translations(from:)` runs off the
// main actor. The session is used only by the one `.translationTask` closure that received it, in sequence
// (`prepareTranslation()`, then this call), and is never stored or shared; nothing else touches it or these requests while
// the call is awaited.
@preconcurrency import Translation

/// `TextTranslating` over the session SwiftUI hands to `.translationTask`. Valid only inside that closure: never stored.
@MainActor
struct AppleSessionTranslator: TextTranslating {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    let session: TranslationSession

    func translate(_ texts: [String]) async throws -> TranslatedBatch {
        guard !texts.isEmpty else {
            Self.log.debug("Apple translation skipped: no strings were asked")
            return TranslatedBatch(texts: [], sourceLanguage: nil)
        }
        // A loop, not `map`: a closure inherits the main actor, which would tie the requests to it.
        var requests: [TranslationSession.Request] = []
        for (offset, text) in texts.enumerated() {
            requests.append(TranslationSession.Request(sourceText: text, clientIdentifier: String(offset)))
        }
        let responses = try await session.translations(from: requests)
        let out = try TextTranslationAnswers.assemble(responses.map { (id: $0.clientIdentifier, text: $0.targetText) }, asked: texts)
        return TranslatedBatch(texts: out, sourceLanguage: TranslationLanguage.bareTag(responses.first?.sourceLanguage.languageCode?.identifier))
    }
}

/// `LanguageAvailability`, asked without a session.
@MainActor
struct AppleTranslationAvailability: TranslationAvailabilityChecking {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    func status(source: String?, target: String, sample: String) async -> TranslationPairStatus {
        let availability = LanguageAvailability()
        let targetLanguage = Locale.Language(identifier: target)
        let status: LanguageAvailability.Status
        if let source {
            status = await availability.status(from: Locale.Language(identifier: source), to: targetLanguage)
        } else {
            do { status = try await availability.status(for: sample, to: targetLanguage) }
            catch {
                // Undetectable: only a tap tries.
                Self.log.debug("Apple translation availability could not detect the source language: \(error.localizedDescription)")
                return .needsDownload
            }
        }
        switch status {
        case .installed: return .installed
        case .supported: return .needsDownload
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }
}
