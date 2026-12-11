import Foundation
import OSLog

/// Turns a list of strings into the same number of translated strings. The engine behind it is Apple's
/// session in the app and a fake in tests. Nothing above this seam names the framework.
@MainActor
protocol TextTranslating {
    /// One translated string per input, in the same order. Throws when the engine cannot answer.
    func translate(_ texts: [String]) async throws -> TranslatedBatch
}

/// What a `TextTranslating` engine answered.
struct TranslatedBatch: Sendable, Equatable {
    /// One entry per string asked, in the order asked.
    let texts: [String]
    /// The bare language tag the engine detected for the source, when it said.
    let sourceLanguage: String?
}

enum TextTranslationError: Error, Equatable {
    /// The engine answered for a different number of strings than were asked.
    case countMismatch(expected: Int, got: Int)
    /// Nothing in the source has a letter, so there was nothing to ask.
    case nothingToTranslate
}

/// Whether a source and target language pair can be translated on this device right now.
enum TranslationPairStatus: Equatable, Sendable {
    case installed
    case needsDownload
    case unsupported
}

/// Asks whether a language pair is ready without opening a translation session.
@MainActor
protocol TranslationAvailabilityChecking {
    /// `source` is the feed's language when it declared one. Without it, the engine detects the language from
    /// `sample`.
    func status(source: String?, target: String, sample: String) async -> TranslationPairStatus
}

/// Puts an engine's answers back in the order the strings were asked. Framework-free, so a table test can cover it.
enum TextTranslationAnswers {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    /// `asked` are the strings sent, each under the identifier `String(offset)`. `answers` are the engine's replies in any order,
    /// each with the identifier it echoed and its translation. An answer that names no string asked (no identifier, or one out of
    /// range) is skipped. Two answers for one string: the later wins. Throws `countMismatch` unless every string asked was
    /// answered, so a partial answer is never padded with originals.
    static func assemble(_ answers: [(id: String?, text: String)], asked: [String]) throws -> [String] {
        var out = asked
        var filled = Set<Int>()
        for answer in answers {
            guard let id = answer.id, let index = Int(id), asked.indices.contains(index) else {
                log.debug("Translation answer skipped: it names none of the strings asked")
                continue
            }
            out[index] = answer.text
            filled.insert(index)
        }
        guard filled.count == asked.count else {
            log.error("Translation answered \(filled.count) of \(asked.count) strings")
            throw TextTranslationError.countMismatch(expected: asked.count, got: filled.count)
        }
        return out
    }
}
