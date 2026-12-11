import Foundation
@testable import YourPods

/// Prefixes each string with "nl:" and records what it was asked.
@MainActor
final class FakeTextTranslator: TextTranslating {
    private(set) var calls: [[String]] = []
    var detected: String? = "en"
    var failure: Error?
    var dropsOne = false
    /// Runs after the strings are recorded and before the fake answers, so a test can change the model, or cancel the task that
    /// is waiting, exactly while the engine is "working".
    var beforeAnswer: (@MainActor () async -> Void)?
    func translate(_ texts: [String]) async throws -> TranslatedBatch {
        calls.append(texts)
        await beforeAnswer?()
        if let failure { throw failure }
        let out = texts.map { "nl:" + $0 }
        return TranslatedBatch(texts: dropsOne ? Array(out.dropLast()) : out, sourceLanguage: detected)
    }
}

@MainActor
final class FakeTranslationAvailability: TranslationAvailabilityChecking {
    var answer: TranslationPairStatus = .installed
    private(set) var asked = 0
    /// What each question carried, in the order asked.
    private(set) var questions: [(source: String?, target: String, sample: String)] = []
    /// Runs after the question is recorded and before the fake answers (see `FakeTextTranslator.beforeAnswer`).
    var beforeAnswer: (@MainActor () async -> Void)?
    func status(source: String?, target: String, sample: String) async -> TranslationPairStatus {
        asked += 1
        questions.append((source, target, sample))
        await beforeAnswer?()
        return answer
    }
}
