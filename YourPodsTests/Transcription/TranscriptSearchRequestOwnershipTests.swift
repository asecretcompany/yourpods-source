import XCTest
import Observation
@testable import YourPods

@MainActor
final class TranscriptSearchRequestOwnershipTests: XCTestCase {
    // Catches accidental eager loading and disk/corpus preparation on each keystroke.
    func test_constructOpenAndWarmQueriesUseOneSnapshotAndOnePreparedCorpus() async {
        var reads = 0
        let preparation = SearchWorkProbe()
        let model = Self.model(load: { reads += 1; return Self.snapshot() }, prepare: { snapshot in
            await preparation.notePreparation()
            return try TranscriptLibrarySearch.prepare(records: snapshot.records)
        })
        XCTAssertEqual(reads, 0)
        await model.updateContext(Self.open)
        await model.updateQuery("first")
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
        await model.updateQuery("second")
        XCTAssertEqual(model.results.map(\.cue.text), ["second passage"])
        await model.updateQuery("s")
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertEqual(reads, 1)
        let prepared = await preparation.preparationCount
        XCTAssertEqual(prepared, 1)
    }

    // Catches running an injected heavy matcher on the UI actor.
    func test_preparationAndMatchingRunAwayFromMainThread() async {
        let worker = SearchWorkProbe()
        let model = Self.model(prepare: { snapshot in
            await worker.notePreparation(onMain: snapshotSearchWorkerMainThread())
            return try TranscriptLibrarySearch.prepare(records: snapshot.records)
        }, match: { query, corpus in
            await worker.noteMatch(onMain: snapshotSearchWorkerMainThread())
            return TranscriptLibrarySearch.findMatches(query: query, in: corpus)
        })
        await model.updateContext(Self.open)
        await model.updateQuery("first")
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
        let mainWork = await worker.mainThreadWork
        XCTAssertEqual(mainWork, [false, false])
    }

    // Catches a late old query replacing a completed newer query.
    func test_suspendedOldQueryCannotPublishAndItsWorkerIsCancelled() async {
        let entered = expectation(description: "old match entered")
        let pause = SearchWorkPause(onEnter: { entered.fulfill() })
        let model = Self.model(match: { query, corpus in
            if query == "first" { await pause.wait() }
            return TranscriptLibrarySearch.findMatches(query: query, in: corpus)
        })
        await model.updateContext(Self.open)
        let old = Task { await model.updateQuery("first") }
        await fulfillment(of: [entered], timeout: 2)
        await model.updateQuery("second")
        XCTAssertEqual(model.results.map(\.cue.text), ["second passage"])
        await pause.release()
        await old.value
        XCTAssertEqual(model.results.map(\.cue.text), ["second passage"])
        let cancelled = await pause.resumedCancelled
        XCTAssertTrue(cancelled)
    }

    // Catches loads publishing after closing or losing the gate, and missing fresh reload on return.
    func test_suspendedLoadCloseAndRevocationTableReloadsOnReturn() async {
        for revoked in [false, true] {
            let entered = expectation(description: "load entered \(revoked)")
            let pause = SearchWorkPause(onEnter: { entered.fulfill() })
            var reads = 0
            let model = Self.model(load: {
                reads += 1
                if reads == 1 { await pause.wait() }
                return Self.snapshot()
            })
            let opening = Task { await model.updateContext(Self.open) }
            await fulfillment(of: [entered], timeout: 2)
            var unavailable = Self.open
            if revoked { unavailable.isUnlocked = false } else { unavailable.isVisible = false }
            await model.updateContext(unavailable)
            await pause.release()
            await opening.value
            XCTAssertTrue(model.results.isEmpty)
            XCTAssertNil(model.selectedPassage)
            await model.updateContext(Self.open)
            await model.updateQuery("first")
            XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
            XCTAssertEqual(reads, 2)
            let cancelled = await pause.resumedCancelled
            XCTAssertTrue(cancelled)
        }
    }

    // Catches a hidden or locked window keeping every saved transcript in memory. Showing it loads again.
    func test_searchModel_releasesCorpus_onHide() async {
        let unavailable: [WritableKeyPath<TranscriptSearchWindowContext, Bool>] = [\.isVisible, \.isUnlocked]
        for axis in unavailable {
            var reads = 0
            let model = Self.model(load: { reads += 1; return Self.snapshot() })
            await model.updateContext(Self.open)
            await model.updateQuery("first")
            XCTAssertTrue(model.holdsCorpus, "precondition")

            var hidden = Self.open
            hidden[keyPath: axis] = false
            await model.updateContext(hidden)
            XCTAssertFalse(model.holdsCorpus)

            await model.updateContext(Self.open)
            await model.updateQuery("first")
            XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
            XCTAssertEqual(reads, 2)
        }
    }

    // Catches a closed search (the sheet dismissed, the window closed) keeping every saved transcript in memory.
    func test_close_releasesTheCorpus_andShowingAgainLoadsAgain() async {
        var reads = 0
        let model = Self.model(load: { reads += 1; return Self.snapshot() })
        await model.updateContext(Self.open); await model.updateQuery("first")
        XCTAssertTrue(model.holdsCorpus, "precondition")
        model.close()                                   // what the view's onDisappear calls
        XCTAssertFalse(model.holdsCorpus)
        var hidden = Self.open; hidden.isVisible = false
        await model.updateContext(hidden)
        await model.updateContext(Self.open); await model.updateQuery("first")
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"]); XCTAssertEqual(reads, 2)
    }

    // Catches publication from a stale corpus while a new preference/save snapshot is current.
    func test_suspendedCorpusPreparationPreferenceAndSaveRevisionsTable() async {
        for axis in ["preference", "generated", "publisher", "locale"] {
            let entered = expectation(description: "corpus entered \(axis)")
            let pause = SearchWorkPause(onEnter: { entered.fulfill() })
            let counts = SearchWorkProbe()
            var reads = 0
            let model = Self.model(load: {
                reads += 1
                return Self.snapshot(text: reads == 1 ? "obsolete passage" : "replacement passage", revision: UInt64(reads))
            }, prepare: { snapshot in
                let ordinal = await counts.notePreparation()
                if ordinal == 1 { await pause.wait() }
                return try TranscriptLibrarySearch.prepare(records: snapshot.records)
            })
            let first = Task { await model.updateContext(Self.open) }
            await fulfillment(of: [entered], timeout: 2)
            var changed = Self.open
            switch axis {
            case "preference": changed.preferenceRevision = 1
            case "generated": changed.generatedRevision = 1
            case "locale": changed.localeRevision = 1
            default: changed.publisherRevision = 1
            }
            await model.updateContext(changed)
            await model.updateQuery("passage")
            XCTAssertEqual(model.results.map(\.cue.text), ["replacement passage"])
            await pause.release()
            await first.value
            XCTAssertEqual(model.results.map(\.cue.text), ["replacement passage"])
            XCTAssertEqual(model.corpusRevision, 2)
            XCTAssertEqual(reads, 2)
            let cancelled = await pause.resumedCancelled
            XCTAssertTrue(cancelled)
        }
    }

    // Catches stale query work surviving preference, saved-corpus, close or gate changes.
    func test_suspendedMatchLifecycleAxesFencePublication() async {
        for axis in ["preference", "generated", "publisher", "locale", "close", "gate"] {
            let entered = expectation(description: "match entered \(axis)")
            let pause = SearchWorkPause(onEnter: { entered.fulfill() })
            let counts = SearchWorkProbe()
            let model = Self.model(match: { query, corpus in
                let ordinal = await counts.noteMatch()
                if ordinal == 1 { await pause.wait() }
                return TranscriptLibrarySearch.findMatches(query: query, in: corpus)
            })
            await model.updateContext(Self.open)
            let old = Task { await model.updateQuery("first") }
            await fulfillment(of: [entered], timeout: 2)
            var changed = Self.open
            switch axis {
            case "preference": changed.preferenceRevision = 1
            case "generated": changed.generatedRevision = 1
            case "publisher": changed.publisherRevision = 1
            case "locale": changed.localeRevision = 1
            case "close": changed.isVisible = false
            default: changed.isUnlocked = false
            }
            await model.updateContext(changed)
            await model.updateQuery("second")
            await pause.release()
            await old.value
            XCTAssertEqual(model.results.map(\.cue.text), changed.isVisible && changed.isUnlocked ? ["second passage"] : [])
            XCTAssertFalse(model.isSearching)
            let cancelled = await pause.resumedCancelled
            XCTAssertTrue(cancelled)
        }
    }

    // Catches an unrecoverable loader state or throwing away valid records due to one bad file.
    func test_retryAfterTransientLoadFailurePreservesPartialValidHits() async {
        var reads = 0
        let model = Self.model(load: {
            reads += 1
            if reads == 1 { throw SearchFixtureFailure.temporary }
            return TranscriptLibrarySnapshot(records: Self.snapshot().records, unreadableRecordCount: 2, revision: 7)
        })
        await model.updateContext(Self.open)
        XCTAssertEqual(model.failure, .loadingFailed)
        XCTAssertFalse(model.isLoading)
        await model.updateQuery("first")
        await model.retry()
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
        XCTAssertEqual(model.unreadableRecordCount, 2)
        XCTAssertEqual(model.corpusRevision, 7)
        XCTAssertNil(model.failure)
        XCTAssertEqual(reads, 2)
    }

    // Catches missing parent-cancellation propagation into an unstructured prepared-corpus worker.
    func test_callerCancellationCancelsSuspendedPreparedCorpusWithoutPublication() async {
        let entered = expectation(description: "preparation entered")
        let pause = SearchWorkPause(onEnter: { entered.fulfill() })
        let model = Self.model(prepare: { snapshot in
            await pause.wait()
            return try TranscriptLibrarySearch.prepare(records: snapshot.records)
        })
        let opening = Task { await model.updateContext(Self.open) }
        await fulfillment(of: [entered], timeout: 2)
        opening.cancel()
        await pause.release()
        await opening.value
        XCTAssertEqual(model.corpusRevision, 0)
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.failure)
        let cancelled = await pause.resumedCancelled
        XCTAssertTrue(cancelled)
    }

    // Catches the empty iOS sheet: `.onAppear` makes the sheet visible after its `.task(id:)` started the first load,
    // so SwiftUI cancels that task and starts another with the same context, which the model treated as nothing to do.
    func test_aLoadItsCancelledCallerAbandonedIsRedoneByTheNextCallWithTheSameContextTable() async {
        let rows: [(stage: AbandonedLoadStage, followUp: AbandonedLoadFollowUp)] = [
            (.load, .whileTheAbandonedLoadIsSuspended), (.load, .afterTheAbandonedLoadUnwound),
            (.preparation, .whileTheAbandonedLoadIsSuspended), (.preparation, .afterTheAbandonedLoadUnwound),
        ]
        for row in rows {
            let label = "\(row.stage), \(row.followUp)"
            let entered = expectation(description: "first \(label) entered")
            let pause = SearchWorkPause(onEnter: { entered.fulfill() })
            let preparations = SearchWorkProbe()
            var reads = 0
            let stage = row.stage
            let model = Self.model(load: {
                reads += 1
                if stage == .load, reads == 1 { await pause.wait() }
                return Self.snapshot()
            }, prepare: { snapshot in
                if stage == .preparation, await preparations.notePreparation() == 1 { await pause.wait() }
                return try TranscriptLibrarySearch.prepare(records: snapshot.records)
            })
            let abandoned = Task { await model.updateContext(Self.open) }
            await fulfillment(of: [entered], timeout: 2)
            abandoned.cancel()
            switch row.followUp {
            case .whileTheAbandonedLoadIsSuspended:
                await model.updateContext(Self.open)
                await pause.release()
                await abandoned.value
            case .afterTheAbandonedLoadUnwound:
                await pause.release()
                await abandoned.value
                await model.updateContext(Self.open)
            }
            XCTAssertEqual(model.savedRecordCount, 1, label)
            XCTAssertEqual(model.corpusRevision, 1, label)
            XCTAssertFalse(model.isLoading, label)
            XCTAssertNil(model.failure, label)
            await model.updateQuery("first")
            XCTAssertEqual(model.results.map(\.cue.text), ["first passage"], label)
        }
    }

    // Catches the recovery above reading the library again for a context whose load finished or failed:
    // a failed load waits for Retry.
    func test_theSameContextAgainAfterAFinishedOrFailedLoadReadsNothingAgainTable() async {
        for fails in [false, true] {
            var reads = 0
            let model = Self.model(load: {
                reads += 1
                if fails { throw SearchFixtureFailure.temporary }
                return Self.snapshot()
            })
            await model.updateContext(Self.open)
            await model.updateContext(Self.open)
            XCTAssertEqual(reads, 1, "fails: \(fails)")
            XCTAssertEqual(model.failure, fails ? .loadingFailed : nil, "fails: \(fails)")
        }
    }

    // Catches recovery reloading an unavailable window solely because its corpus is absent.
    func test_theSameUnavailableContextAgainDoesNotReloadTable() async {
        for closed in [false, true] {
            var reads = 0
            let model = Self.model(load: { reads += 1; return Self.snapshot() })
            var unavailable = Self.open
            if closed {
                await model.updateContext(Self.open)
                XCTAssertTrue(model.holdsCorpus, "precondition")
                model.close()
                unavailable.isVisible = false
            } else {
                unavailable.isUnlocked = false
                await model.updateContext(unavailable)
            }
            let label = closed ? "same context after close" : "locked-visible context twice"
            XCTAssertEqual(model.context, unavailable, label)
            await model.updateContext(unavailable)
            XCTAssertEqual(reads, closed ? 1 : 0, label)
            XCTAssertFalse(model.holdsCorpus, label)
            XCTAssertFalse(model.isLoading, label)
        }
    }

    // Catches a failed auxiliary preparation permanently wedging otherwise valid saved text.
    func test_corpusPreparationFailureCanRetryWithoutCountingUnreadableRecords() async {
        let probe = SearchWorkProbe()
        let model = Self.model(prepare: { snapshot in
            if await probe.notePreparation() == 1 { throw SearchFixtureFailure.temporary }
            return try TranscriptLibrarySearch.prepare(records: snapshot.records)
        })
        await model.updateContext(Self.open)
        XCTAssertEqual(model.failure, .loadingFailed)
        XCTAssertEqual(model.unreadableRecordCount, 0)
        await model.updateQuery("first")
        await model.retry()
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.unreadableRecordCount, 0)
    }

    // Catches result selection taking a fresh preferred source or automatically activating audio.
    func test_selectionOpensExactSavedSourceAndUntimedTextWithoutActivation() async throws {
        let record = libraryRecord(source: .generatedOnThisMac, feed: "https://unsubscribed.example/feed",
            cues: [.init(text: "saved untimed passage", start: 0, duration: 0)])
        var activations = 0
        let model = Self.model(load: { TranscriptLibrarySnapshot(records: [record], revision: 3) }, activate: { _, _ in
            activations += 1
            return .accepted
        })
        await model.updateContext(Self.open)
        await model.updateQuery("saved")
        let hit = try XCTUnwrap(model.results.first)
        XCTAssertTrue(model.select(hit))
        let passage = try XCTUnwrap(model.selectedPassage)
        XCTAssertEqual(passage.record.source, .generatedOnThisMac)
        XCTAssertEqual(passage.record.episode.id.feedURL, "https://unsubscribed.example/feed")
        XCTAssertEqual(passage.record.cues.map(\.text), ["saved untimed passage"])
        XCTAssertEqual(passage.cueIndex, 0)
        XCTAssertEqual(activations, 0)
        let status = await model.playSelection()
        XCTAssertEqual(status, .untimed)
        XCTAssertEqual(activations, 0)
    }

    // Catches treating invalid cue timing as an inability to open/search the permanent text.
    func test_nonfiniteAndInvalidTimingStillOpensExactSavedPassageTable() async throws {
        let cues: [TranscriptCue] = [.init(text: "saved zero", start: 0, duration: 0),
            .init(text: "saved nan", start: .nan, duration: 1),
            .init(text: "saved negative", start: -1, duration: 2),
            .init(text: "saved infinity", start: 2, duration: .infinity)]
        for cue in cues {
            let record = libraryRecord(cues: [cue])
            var activations = 0
            let model = Self.model(load: { TranscriptLibrarySnapshot(records: [record]) }, activate: { _, _ in
                activations += 1
                return .accepted
            })
            await model.updateContext(Self.open)
            await model.updateQuery("saved")
            let hit = try XCTUnwrap(model.results.first)
            XCTAssertTrue(model.select(hit), cue.text)
            XCTAssertEqual(model.selectedPassage?.record.cues.first?.text, cue.text)
            XCTAssertEqual(model.selectedPassage?.cueIndex, 0)
            let status = await model.playSelection()
            XCTAssertEqual(status, .untimed)
            XCTAssertEqual(activations, 0)
        }
    }

    // Catches stale passage IDs resolving to a new record after a save or preference reload.
    func test_samePassageIDWithChangedSavedCueCannotSelectOldResult() async throws {
        var reads = 0
        let model = Self.model(load: {
            reads += 1
            return Self.snapshot(text: reads == 1 ? "old passage" : "new passage", revision: UInt64(reads))
        })
        await model.updateContext(Self.open)
        await model.updateQuery("old")
        let old = try XCTUnwrap(model.results.first)
        XCTAssertTrue(model.select(old))
        var changed = Self.open
        changed.publisherRevision = 1
        await model.updateContext(changed)
        await model.updateQuery("new")
        XCTAssertFalse(model.select(old))
        XCTAssertNil(model.selectedPassage)
        let fresh = try XCTUnwrap(model.results.first)
        XCTAssertTrue(model.select(fresh))
        XCTAssertEqual(model.selectedPassage?.record.cues.first?.text, "new passage")
    }

    // Catches dropping the supplied live request fence before deferred canonical activation.
    func test_deferredExplicitPlayFenceSurvivesQueryCloseGateAndSourceChanges() async throws {
        for axis in ["query", "close", "gate", "source"] {
            let entered = expectation(description: "activation entered \(axis)")
            let pause = SearchWorkPause(onEnter: { entered.fulfill() })
            var mutations = 0
            let model = Self.model(activate: { _, fence in
                await pause.wait()
                guard fence() else { return .superseded }
                mutations += 1
                return .accepted
            })
            await model.updateContext(Self.open)
            await model.updateQuery("first")
            let hit = try XCTUnwrap(model.results.first)
            XCTAssertTrue(model.select(hit))
            let old = Task { await model.playSelection() }
            await fulfillment(of: [entered], timeout: 2)
            if axis == "query" {
                await model.updateQuery("second")
            } else {
                var changed = Self.open
                switch axis {
                case "close": changed.isVisible = false
                case "gate": changed.isUnlocked = false
                default: changed.sourceRevision = 1
                }
                await model.updateContext(changed)
            }
            await pause.release()
            let status = await old.value
            XCTAssertEqual(status, .superseded)
            XCTAssertEqual(mutations, 0)
            XCTAssertNil(model.activationResult)
        }
        var activatedIDs: [String] = []
        let model = Self.model(activate: { result, fence in
            guard fence() else { return .superseded }
            activatedIDs.append(result.id)
            return .queueCollision
        })
        await model.updateContext(Self.open)
        await model.updateQuery("first")
        let hit = try XCTUnwrap(model.results.first)
        XCTAssertTrue(model.select(hit))
        let result = await model.playSelection()
        XCTAssertEqual(result, .queueCollision)
        XCTAssertEqual(model.activationResult, .queueCollision)
        XCTAssertEqual(activatedIDs, ["publisher|https://one.example/feed|g|0"])
    }

    // A source-only event must cancel the obsolete query and own a same-query warm replacement.
    func test_sourceOnlyRevisionRematchesWarmQueryAndCancelsReplacementOnCloseOrRevocationTable() async {
        for entry in ["source event", "context update"] {
            for ending in ["visible", "close", "revoke"] {
                let label = "\(entry), \(ending)"
                let firstEntered = expectation(description: "obsolete matcher entered: \(label)")
                let replacementEntered = expectation(description: "warm replacement entered: \(label)")
                let replacementFinished = XCTestExpectation(description: "warm replacement finished: \(label)")
                let published = ending == "visible" ? expectation(description: "same-query hits published: \(label)") : nil
                let firstPause = SearchWorkPause(onEnter: { firstEntered.fulfill() })
                let replacementPause = SearchWorkPause(onEnter: { replacementEntered.fulfill() })
                let probe = SearchWorkProbe()
                var liveContext = Self.open
                var reads = 0
                var activations = 0
                let model = TranscriptSearchWindowModel(loadSnapshot: {
                    reads += 1
                    return Self.snapshot()
                }, prepareCorpus: { snapshot in
                    await probe.notePreparation()
                    return try TranscriptLibrarySearch.prepare(records: snapshot.records)
                }, match: { query, corpus in
                    let ordinal = await probe.noteMatch()
                    if ordinal == 1 { await firstPause.wait() }
                    if ordinal == 2 { await replacementPause.wait() }
                    let results = TranscriptLibrarySearch.findMatches(query: query, in: corpus)
                    if ordinal == 2 { replacementFinished.fulfill() }
                    return results
                }, activate: { _, _ in
                    activations += 1
                    return .accepted
                }, currentContext: { liveContext })
                await model.updateContext(liveContext)
                let obsolete = Task { await model.updateQuery("first") }
                await fulfillment(of: [firstEntered], timeout: 2)
                let observation = published.map { SearchHitsObservation(model: model, expected: ["first passage"], expectation: $0) }
                observation?.watch()
                liveContext.sourceRevision = 1
                let sourceChange = Task {
                    if entry == "source event" {
                        model.updateSourceRevision(liveContext.sourceRevision)
                    } else {
                        await model.updateContext(liveContext)
                    }
                }
                await fulfillment(of: [replacementEntered], timeout: 2)
                if ending != "visible" {
                    if ending == "close" { liveContext.isVisible = false }
                    else { liveContext.isUnlocked = false }
                    await model.updateContext(liveContext)
                }
                // Release both controlled continuations even when the expected replacement is absent.
                await replacementPause.release()
                await firstPause.release()
                await obsolete.value
                await sourceChange.value
                if let published {
                    await fulfillment(of: [published], timeout: 2)
                }
                let matches = await probe.matchCount
                if matches >= 2 { await fulfillment(of: [replacementFinished], timeout: 2) }
                observation?.stop()
                XCTAssertEqual(model.results.map(\.cue.text), ending == "visible" ? ["first passage"] : [], label)
                XCTAssertFalse(model.isSearching, label)
                XCTAssertEqual(model.query, "first", label)
                XCTAssertEqual(reads, 1, label)
                let preparations = await probe.preparationCount
                XCTAssertEqual(preparations, 1, label)
                XCTAssertEqual(matches, 2, label)
                XCTAssertEqual(activations, 0, label)
                let obsoleteCancelled = await firstPause.resumedCancelled
                XCTAssertTrue(obsoleteCancelled, label)
                if ending != "visible", matches >= 2 {
                    let replacementCancelled = await replacementPause.resumedCancelled
                    XCTAssertTrue(replacementCancelled, label)
                }
            }
        }
    }

    // MARK: - mactx-2: another episode's saved transcript must not wipe the open window

    // Catches a download finishing for some other episode clearing results, selection and reader.
    func test_contentRevisionKeepsResultsSelectionAndReaderWhileTheReplacementLoads() async throws {
        let entered = expectation(description: "replacement load entered")
        let pause = SearchWorkPause(onEnter: { entered.fulfill() })
        var reads = 0
        let model = Self.model(load: {
            reads += 1
            if reads == 2 { await pause.wait() }
            return Self.library(reads == 1 ? ["alpha", "beta"] : ["alpha", "beta", "gamma"], revision: UInt64(reads))
        })
        await model.updateContext(Self.open)
        await model.updateQuery("passage")
        XCTAssertEqual(model.results.count, 2)
        let hit = try XCTUnwrap(model.results.first { $0.episodeID.guid == "alpha" })
        XCTAssertTrue(model.select(hit))
        let selectionBefore = model.selectionRevision
        var changed = Self.open
        changed.publisherRevision = 1          // a download saved gamma's publisher transcript
        let refresh = Task { await model.updateContext(changed) }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertFalse(model.isLoading, "a content-only change shows no loading screen")
        XCTAssertEqual(model.results.count, 2, "results stay while the replacement loads")
        XCTAssertEqual(model.selectedPassage?.record.episode.id.guid, "alpha")
        XCTAssertEqual(model.selectionRevision, selectionBefore)
        await pause.release()
        await refresh.value
        XCTAssertEqual(model.results.count, 3, "the replacement is swapped in with the query re-run")
        XCTAssertEqual(model.selectedPassage?.record.episode.id.guid, "alpha", "the open passage survives the swap")
        XCTAssertEqual(model.selectedResultID, hit.id)
        XCTAssertEqual(model.selectionRevision, selectionBefore, "the same passage is still selected, so exports are not fenced off")
        XCTAssertEqual(model.corpusRevision, 2)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(reads, 2)
    }

    // Catches N saves costing N full re-reads of the library.
    func test_aBurstOfContentRevisionsCostsOneLoadInFlightAndOneFollowUp() async {
        let entered = expectation(description: "replacement load entered")
        let pause = SearchWorkPause(onEnter: { entered.fulfill() })
        var reads = 0
        let model = Self.model(load: {
            reads += 1
            if reads == 2 { await pause.wait() }
            return Self.snapshot(revision: UInt64(reads))
        })
        await model.updateContext(Self.open)
        await model.updateQuery("first")
        var context = Self.open
        context.publisherRevision = 1
        var updates = [Task { await model.updateContext(context) }]
        await fulfillment(of: [entered], timeout: 2)
        for revision in 2...6 {
            context.publisherRevision = UInt64(revision)
            let next = context
            updates.append(Task { await model.updateContext(next) })
        }
        for _ in 0..<20 { await Task.yield() }        // let every queued update reach its suspension point
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"], "results are never blanked during the burst")
        await pause.release()
        for update in updates { await update.value }
        XCTAssertEqual(reads, 3, "one load was in flight and the five later events share a single follow-up")
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
        XCTAssertFalse(model.isLoading)
    }

    // Catches a failed background reload replacing a working window with a failure screen.
    func test_aFailedContentRefreshLeavesTheWindowAsItWas() async throws {
        var reads = 0
        let model = Self.model(load: {
            reads += 1
            if reads == 2 { throw SearchFixtureFailure.temporary }
            return Self.snapshot(revision: UInt64(reads))
        })
        await model.updateContext(Self.open)
        await model.updateQuery("first")
        let hit = try XCTUnwrap(model.results.first)
        XCTAssertTrue(model.select(hit))
        var changed = Self.open
        changed.generatedRevision = 1
        await model.updateContext(changed)
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.results.map(\.cue.text), ["first passage"])
        XCTAssertNotNil(model.selectedPassage)
        XCTAssertEqual(reads, 2)
    }

    // Catches a background reload outliving the window or the gate and publishing into it.
    func test_closeOrRevocationDuringAContentRefreshCancelsItAndPublishesNothing() async {
        for ending in ["close", "revoke"] {
            let entered = expectation(description: "replacement load entered \(ending)")
            let pause = SearchWorkPause(onEnter: { entered.fulfill() })
            var reads = 0
            let model = Self.model(load: {
                reads += 1
                if reads == 2 { await pause.wait() }
                return Self.library(["alpha"], revision: UInt64(reads))
            })
            await model.updateContext(Self.open)
            await model.updateQuery("passage")
            var changed = Self.open
            changed.publisherRevision = 1
            let refresh = Task { await model.updateContext(changed) }
            await fulfillment(of: [entered], timeout: 2)
            var gone = changed
            if ending == "close" { gone.isVisible = false } else { gone.isUnlocked = false }
            await model.updateContext(gone)
            XCTAssertTrue(model.results.isEmpty, ending)
            await pause.release()
            await refresh.value
            XCTAssertTrue(model.results.isEmpty, ending)
            XCTAssertNil(model.selectedPassage, ending)
            XCTAssertEqual(model.corpusRevision, 1, "\(ending): the cancelled replacement was never swapped in")
            let cancelled = await pause.resumedCancelled
            XCTAssertTrue(cancelled, ending)
        }
    }

    // MARK: - mactx-4: the list is bounded, and says when it is

    // Catches the whole match set reaching the main actor and the list on every keystroke.
    func test_resultsAreCappedAndFlagMoreMatchesOnlyWhenThereAreMore() async {
        let cues = (0..<10).map { TranscriptCue(text: $0 < 4 ? "rare passage \($0)" : "common passage \($0)", start: Double($0), duration: 1) }
        let model = TranscriptSearchWindowModel(loadSnapshot: { TranscriptLibrarySnapshot(records: [libraryRecord(cues: cues)], revision: 1) },
            prepareCorpus: { try TranscriptLibrarySearch.prepare(records: $0.records) },
            match: { TranscriptLibrarySearch.findMatches(query: $0, in: $1) },
            activate: { _, _ in .accepted }, resultLimit: 4)
        await model.updateContext(Self.open)
        let rows: [(query: String, shown: Int, more: Bool)] = [
            ("passage", 4, true),       // 10 matches, 4 shown
            ("common", 4, true),        // 6 matches
            ("rare", 4, false),         // exactly the limit is not "more"
            ("rare passage 1", 1, false),
            ("absent", 0, false)
        ]
        for row in rows {
            await model.updateQuery(row.query)
            XCTAssertEqual(model.results.count, row.shown, row.query)
            XCTAssertEqual(model.hasMoreMatches, row.more, row.query)
        }
        await model.updateQuery("passage")
        XCTAssertTrue(model.hasMoreMatches)
        XCTAssertEqual(model.results.map(\.cueIndex), [0, 1, 2, 3], "the leading matches are the ones kept")
        await model.updateQuery("p")
        XCTAssertFalse(model.hasMoreMatches, "a query below the minimum clears the flag with the results")
        await model.updateQuery("passage")
        model.close()
        XCTAssertFalse(model.hasMoreMatches)
        XCTAssertTrue(model.results.isEmpty)
    }

    private static func library(_ guids: [String], revision: UInt64) -> TranscriptLibrarySnapshot {
        TranscriptLibrarySnapshot(records: guids.map {
            libraryRecord(guid: $0, cues: [.init(text: "\($0) passage", start: 2, duration: 1)])
        }, revision: revision)
    }

    private static var open: TranscriptSearchWindowContext {
        TranscriptSearchWindowContext(isUnlocked: true, isVisible: true)
    }

    private static func snapshot(text: String? = nil, revision: UInt64 = 1) -> TranscriptLibrarySnapshot {
        let cues: [TranscriptCue] = text.map { [.init(text: $0, start: 2, duration: 1)] }
            ?? [.init(text: "first passage", start: 2, duration: 1), .init(text: "second passage", start: 8, duration: 1)]
        return TranscriptLibrarySnapshot(records: [libraryRecord(cues: cues)], revision: revision)
    }

    private static func model(
        load: @escaping @MainActor () async throws -> TranscriptLibrarySnapshot = { snapshot() },
        prepare: @escaping @Sendable (TranscriptLibrarySnapshot) async throws -> TranscriptSearchCorpus = { try TranscriptLibrarySearch.prepare(records: $0.records) },
        match: @escaping @Sendable (String, TranscriptSearchCorpus) async -> [TranscriptSearchResult] = { TranscriptLibrarySearch.findMatches(query: $0, in: $1) },
        activate: @escaping @MainActor (TranscriptSearchResult, @escaping @MainActor () -> Bool) async -> TranscriptActivationResult = { _, _ in .accepted }
    ) -> TranscriptSearchWindowModel {
        TranscriptSearchWindowModel(loadSnapshot: load, prepareCorpus: prepare, match: match, activate: activate)
    }
}

private enum SearchFixtureFailure: Error { case temporary }
private enum AbandonedLoadStage: Sendable { case load, preparation }
private enum AbandonedLoadFollowUp: Sendable { case whileTheAbandonedLoadIsSuspended, afterTheAbandonedLoadUnwound }

// SDK 27 marks Thread.isMainThread unavailable directly in async contexts. Capture the
// executing worker's boolean synchronously; this adds no actor hop or isolation change.
private nonisolated func snapshotSearchWorkerMainThread() -> Bool { Thread.isMainThread }

/// Observe actual model publication instead of guessing how many executor yields it will need.
@MainActor private final class SearchHitsObservation {
    private weak var model: TranscriptSearchWindowModel?
    private let expected: [String]
    private let expectation: XCTestExpectation
    private var active = true
    init(model: TranscriptSearchWindowModel, expected: [String], expectation: XCTestExpectation) {
        self.model = model
        self.expected = expected
        self.expectation = expectation
    }
    func watch() {
        guard active, let model else { return }
        let hits = withObservationTracking { model.results.map(\.cue.text) } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watch() }
        }
        if hits == expected {
            active = false
            expectation.fulfill()
        }
    }
    func stop() { active = false }
}

private actor SearchWorkPause {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var resumedCancelled = false
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        onEnter()
        if !released { await withCheckedContinuation { continuation = $0 } }
        resumedCancelled = Task.isCancelled
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor SearchWorkProbe {
    private(set) var preparationCount = 0
    private(set) var matchCount = 0
    private(set) var mainThreadWork: [Bool] = []
    @discardableResult func notePreparation(onMain: Bool? = nil) -> Int {
        preparationCount += 1
        if let onMain { mainThreadWork.append(onMain) }
        return preparationCount
    }
    @discardableResult func noteMatch(onMain: Bool? = nil) -> Int {
        matchCount += 1
        if let onMain { mainThreadWork.append(onMain) }
        return matchCount
    }
}
