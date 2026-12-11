import Foundation
import OSLog

/// One episode sheet's translation: what to show, whether Translate does anything, and the job. SwiftUI owns
/// the engine: the sheet turns `request` into a session configuration whenever `requestCount` moves, and its `.translationTask`
/// hands the engine's session to `run(using:prepare:)`. Nothing here imports Apple's framework.
///
/// The sheet re-renders on every playback tick, so it reads only stored values from here: `chapterTitleOverlay` and
/// `ultraOverlay` are built when `translated` changes, and `loadRevision` says when the notes must be drawn again.
@Observable @MainActor
final class EpisodeTranslationModel {
    enum Phase: Equatable, Sendable { case idle, checking, downloading, translating, unavailable, failed }
    struct Request: Equatable, Sendable { let source: String?; let target: String }

    private(set) var phase: Phase = .idle
    /// True when the episode has text and is not already in the target. Stored, and set in `load` after `source` and `target` are
    /// set, so a view that reads it hears about the change (the model's `source` is not observed).
    private(set) var offersTranslate = false
    /// The saved translation for this episode and `target`, or the one made on this visit. Changes only in `setTranslated(_:)`.
    private(set) var translated: TranslationText?
    private(set) var isOutOfDate = false
    /// The shown translation was dropped with `translation_limit`: the bar says how to make room.
    private(set) var syncLimitReached = false
    var showOriginal = false
    private(set) var request: Request?
    private(set) var requestCount = 0
    private(set) var completedCount = 0
    private(set) var target = "en"
    /// `translated`'s chapter titles by start. Display only; the chapter list looks a row up with
    /// `TranslationOverlay.chapterTitle(for:in:)`.
    private(set) var chapterTitleOverlay: [Double: String] = [:]
    /// `translated`'s Ultra text, for the Ultra views.
    private(set) var ultraOverlay: UltraTextOverlay?
    /// Moves whenever the shown translation becomes a different one (a load found it, a job made it, it was removed or the target
    /// changed), never for an equal one read again. The sheet draws the translated notes again when this moves.
    private(set) var loadRevision = 0

    @ObservationIgnored private var library: TranslationLibrary?
    @ObservationIgnored private var ref: TranslationEpisodeRef?
    @ObservationIgnored private var source: EpisodeTextSource?
    /// Always translate, as the last `load` was told.
    @ObservationIgnored private var auto = false
    /// Which job is the model's: moves when one starts and when `remove()` withdraws it. A job that finds it moved on is stale.
    @ObservationIgnored private var job = 0
    @ObservationIgnored private let availability: any TranslationAvailabilityChecking
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let logger = Logger(subsystem: "com.yourpods", category: "translation")

    init(availability: any TranslationAvailabilityChecking = AppleTranslationAvailability(), now: @escaping () -> Date = Date.init) {
        self.availability = availability
        self.now = now
    }

    var showsTranslation: Bool { translated != nil && !showOriginal }

    /// Called whenever the sheet's text, the target or Always translate changes: adopts this episode's unbound records, reads
    /// the saved translation, and with Always translate on starts a job only for an installed pair. A load whose task was
    /// cancelled (the sheet's `.task(id:)` moved on) applies no saved translation and starts no job: the newer load owns the model.
    func load(library: TranslationLibrary?, ref: TranslationEpisodeRef?, source: EpisodeTextSource, target: String, auto: Bool) async {
        if target != self.target {
            setTranslated(nil); isOutOfDate = false; syncLimitReached = false; showOriginal = false
            // "Not available" and "didn't work" were about the old pair.
            if phase == .unavailable || phase == .failed { phase = .idle }
        }
        self.library = library; self.ref = ref; self.source = source; self.target = target; self.auto = auto
        offersTranslate = !source.isEmpty && source.sourceLanguage != target
        if let ref, let library {
            await library.adoptUnbound(for: ref)
            let stored = await library.record(for: ref, kind: .translation, lang: target)
            guard !Task.isCancelled else {
                logger.debug("Translation: a newer load replaced this one; the saved translation is not applied")
                return
            }
            if let stored {
                setTranslated(stored.record.text)
                // `current` is the hashes of the very source handed to this load, hashed as the translator hashed it.
                isOutOfDate = TranslationOverlay.isOutOfDate(stored.record, current: source.hashes)
                if isOutOfDate { logger.debug("Translation: the saved translation may be out of date") }
                // The server dropped this record for the account's translation limit.
                syncLimitReached = stored.dropCode == "translation_limit"
            } else {
                syncLimitReached = false
            }
        }
        guard auto else {
            logger.debug("Translation: Always translate is off; the listener decides")
            return
        }
        await alwaysTranslate()
    }

    /// Always translate's step: when the episode has no current translation in the target, starts a job, but only for
    /// an installed pair. `pairIsReady` skips the question when a job for this very pair has just run. A pair that needs a
    /// download waits for a tap, so no system sheet appears unprompted.
    private func alwaysTranslate(pairIsReady: Bool = false) async {
        guard let source, offersTranslate, phase == .idle, translated == nil || isOutOfDate else {
            logger.debug("Translation: Always translate has nothing to do here")
            return
        }
        let asked = pair
        let status = pairIsReady ? .installed : await availability.status(source: asked.source, target: asked.target, sample: source.title)
        guard !Task.isCancelled, phase == .idle, pair == asked else {
            logger.debug("Translation: Always translate stands down; a newer load or a tap took over")
            return
        }
        guard status == .installed else {
            logger.info("Translation: Always translate waits for a tap — the pair is not installed (\(String(describing: status), privacy: .public))")
            return
        }
        start(.translating)
    }

    func translateTapped() async {
        guard let source, offersTranslate, ![.checking, .downloading, .translating].contains(phase) else {
            logger.debug("Translation: tap ignored — nothing to translate or a job is running")
            return
        }
        let asked = pair
        phase = .checking
        let status = await availability.status(source: asked.source, target: asked.target, sample: source.title)
        guard pair == asked else {
            logger.debug("Translation: the language changed while the pair was checked — no job started")
            phase = .idle
            // The load that changed the pair stood down while this tap held the phase, so its Always translate step is owed.
            if auto { await alwaysTranslate() }
            return
        }
        switch status {
        case .unsupported:
            logger.info("Translation: this language pair is not available on this device")
            phase = .unavailable
        case .needsDownload: start(.downloading)
        case .installed: start(.translating)
        }
    }

    /// The job, from the sheet's `.translationTask`. `prepare` is the session's `prepareTranslation()` (Apple's download sheet).
    ///
    /// An answer is applied only while the job is still the model's: not cancelled, not withdrawn by `remove()`, and for the
    /// target and the text it was made from. With Always translate on, a job dropped for a changed target or text is started again
    /// for the episode as it is now. A failed job shows `.failed`; one with nothing to translate ends quietly.
    func run(using translator: some TextTranslating, prepare: () async throws -> Void) async {
        guard let request, let source else {
            logger.debug("Translation: a session arrived with no job waiting — ignored")
            return
        }
        let job = self.job
        let ref = self.ref, library = self.library
        let result: TranslationResult
        do {
            if phase == .downloading {
                try await prepare()
                guard isCurrent(job) else {
                    logger.info("Translation: the job was withdrawn while it ran — result discarded")
                    return
                }
                phase = .translating
            }
            result = try await EpisodeTextTranslation.translate(source, with: translator)
            try Task.checkCancellation()
        } catch is CancellationError {
            logger.info("Translation: the job was cancelled — any answer is dropped")
            end(job, as: .idle)
            return
        } catch TextTranslationError.nothingToTranslate {
            logger.info("Translation: nothing in this episode has a letter to translate")
            end(job, as: .idle)
            return
        } catch {
            logger.error("Translation failed: \(error.localizedDescription)")
            end(job, as: .failed)
            return
        }
        guard isCurrent(job) else {
            logger.info("Translation: the job was withdrawn while it ran — result discarded")
            return
        }
        guard request.target == target, source == self.source else {
            logger.info("Translation: the target or the text changed while the job ran — result discarded")
            end(job, as: .idle)
            // The episode is still waiting for its translation. The pair is ready when it is this job's own.
            if auto {
                await alwaysTranslate(pairIsReady: pair == request)
            } else {
                logger.debug("Translation: Always translate is off; the dropped job is not started again")
            }
            return
        }
        end(job, as: .idle)
        setTranslated(result.text)
        isOutOfDate = false; syncLimitReached = false; showOriginal = false
        completedCount += 1
        guard let ref, let library else {
            logger.debug("Translation: no episode identity — the translation is shown for this visit only")
            return
        }
        await library.save(.translation(result, ref: ref, lang: request.target, updatedAt: TranslationClock.stamp(now())))
    }

    /// Remove: deletes the record everywhere; the sheet shows the original again. A job still running is withdrawn,
    /// so its answer does not bring the translation back.
    func remove() async {
        request = nil; job += 1
        setTranslated(nil); isOutOfDate = false; syncLimitReached = false; showOriginal = false; phase = .idle
        guard let ref, let library else {
            logger.debug("Translation: removed from the sheet; there is no saved record to delete")
            return
        }
        await library.remove(ref, kind: .translation, lang: target)
    }

    /// The language pair the sheet would translate now: the feed's language (nil when the feed declared none) and the target.
    private var pair: Request { Request(source: source?.sourceLanguage, target: target) }

    private func start(_ phase: Phase) {
        self.phase = phase
        request = pair
        requestCount += 1
        job += 1
    }

    /// True while `job` is the model's: not withdrawn by `remove()`, not replaced by a newer job, and not already ended by another
    /// session for the same job.
    private func isCurrent(_ job: Int) -> Bool { self.job == job && request != nil }

    /// Ends `job` in `phase`. A job that is no longer the model's changes nothing.
    private func end(_ job: Int, as phase: Phase) {
        guard isCurrent(job) else {
            logger.debug("Translation: a stale job ended; the model had already moved on")
            return
        }
        request = nil
        self.phase = phase
    }

    /// The one place `translated` changes: it rebuilds the overlays and moves `loadRevision`. An equal value changes nothing.
    private func setTranslated(_ text: TranslationText?) {
        guard text != translated else {
            logger.debug("Translation: the shown translation is unchanged")
            return
        }
        translated = text
        chapterTitleOverlay = TranslationOverlay.chapterTitles(text)
        ultraOverlay = TranslationOverlay.ultra(text)
        loadRevision += 1
    }
}
