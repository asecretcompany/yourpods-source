import XCTest
@testable import YourPods

/// The words of the "Get started" card (Part 1: card, step titles, bodies by device and sync mode, action titles).
/// Every assertion is against the English a listener reads; the catalog guards check the five translations.
final class GetStartedCopyTests: XCTestCase {

    // MARK: - One home for "Import from Another App"

    func test_importFromAnotherApp_hasOneHome() {
        XCTAssertEqual(GetStartedCopy.actionTitle(.importFromAnotherApp), ImportStrings.importFromAnotherApp)
        XCTAssertEqual(ImportStrings.importFromAnotherApp, "Import from Another App")
    }

    // MARK: - Bodies

    func test_playBody_bySyncModeAndDevice() {
        let table: [(mode: GetStartedSyncMode, device: SyncChoiceDevice, expected: String)] = [
            (.vault, .iPhone, "Everything stays on this iPhone"),
            (.vault, .iPad, "Everything stays on this iPad"),
            (.vault, .mac, "Everything stays on this Mac"),
            (.ownServer, .iPhone, "Your place is saved to your server"),
            (.ownServer, .iPad, "Your place is saved to your server"),
            (.ownServer, .mac, "Your place is saved to your server"),
            (.yourPods, .iPhone, "Your place follows you to your other devices"),
            (.yourPods, .iPad, "Your place follows you to your other devices"),
            (.yourPods, .mac, "Your place follows you to your other devices"),
        ]
        for row in table {
            XCTAssertEqual(GetStartedCopy.playBody(syncMode: row.mode, device: row.device), row.expected,
                           "\(row.mode) on \(row.device)")
        }
    }

    func test_everywhereBody_byDeviceAndMacListing() {
        let table: [(device: SyncChoiceDevice, macListed: Bool, expected: String)] = [
            (.iPhone, false, "Apple Watch, CarPlay and your Lock Screen"),
            (.iPhone, true, "Apple Watch, CarPlay, Mac and your Lock Screen"),
            (.iPad, false, "iPhone, Apple Watch and CarPlay"),
            (.iPad, true, "iPhone, Apple Watch, CarPlay and Mac"),
            // The Mac's own wording never names itself, so the listing flag changes nothing there.
            (.mac, false, "iPhone, iPad, Apple Watch and CarPlay"),
            (.mac, true, "iPhone, iPad, Apple Watch and CarPlay"),
        ]
        for row in table {
            XCTAssertEqual(GetStartedCopy.everywhereBody(device: row.device, macIsOnTheAppStore: row.macListed), row.expected,
                           "\(row.device), Mac listed: \(row.macListed)")
        }
    }

    func test_addShowsBody() {
        XCTAssertEqual(GetStartedCopy.addShowsBody, "Search for a podcast, or bring your shows from another app")
    }

    // MARK: - Titles

    func test_titles() {
        let table: [(id: GetStartedStepID, isOptional: Bool, expected: String)] = [
            (.addShows, false, "Add your shows"),
            (.play, false, "Play an episode"),
            (.everywhere, false, "Listen everywhere"),
            (.ultraExample, false, "See what Ultra adds"),
            (.ultraExample, true, "Optional: see what Ultra adds"),
            (.ultraOwn, false, "Turn on Ultra for a show you love"),
        ]
        for row in table {
            XCTAssertEqual(GetStartedCopy.title(row.id, isOptional: row.isOptional), row.expected,
                           "\(row.id), optional: \(row.isOptional)")
        }
        XCTAssertEqual(GetStartedCopy.cardTitle, "Get started")
        XCTAssertEqual(GetStartedCopy.hide, "Hide")
        XCTAssertEqual(GetStartedCopy.reopenHint, "Reopen any time in Settings")
        XCTAssertEqual(GetStartedCopy.allSet, "You're set")
        XCTAssertEqual(GetStartedCopy.showGettingStarted, "Show Getting Started")
        XCTAssertEqual(GetStartedCopy.showGettingStartedHint, "Shows the Get started card on Home again.")
    }

    // MARK: - Action titles

    func test_actionTitles() {
        let table: [(action: GetStartedAction, expected: String)] = [
            (.findPodcasts, "Find Podcasts"),
            (.importFromAnotherApp, "Import from Another App"),
            (.openLibrary, "Open Library"),
            (.seeHow, "See How"),
            (.seeExampleInApp, "See the Example"),
            (.openUltraExampleOnWeb, "See the Example"),
            (.openUltra, "Open Ultra"),
        ]
        for row in table {
            XCTAssertEqual(GetStartedCopy.actionTitle(row.action), row.expected, "\(row.action)")
        }
        XCTAssertEqual(GetStartedCopy.actionTitle(.openUltra), UltraPageCopy.openUltra)
    }

    // MARK: - Progress and VoiceOver

    func test_progress_andVoiceOverStrings() {
        XCTAssertEqual(GetStartedCopy.progress(done: 1, total: 3), "1 of 3")
        XCTAssertEqual(GetStartedCopy.progressValue(done: 1, total: 3), "1 of 3 steps done")
        let title = GetStartedCopy.title(.play, isOptional: false)
        XCTAssertEqual(GetStartedCopy.markDone(title), "Mark as done: Play an episode")
        XCTAssertEqual(GetStartedCopy.markNotDone(title), "Mark as not done: Play an episode")
        XCTAssertEqual(GetStartedCopy.rowDone(title), "Play an episode, done")
    }

    /// The VoiceOver progress value is spoken with one step done, the first state a listener reaches. Rendered through the compiled
    /// app bundle in each language, so the plural rules (the noun follows the total) are exercised, not just stored. A total of
    /// one never happens in the app, but it is what proves the singular is real. French and Italian lead with a label instead of
    /// a counted noun ("1 étapes terminées sur 3" would be wrong), so they need no plural rule.
    func test_progressValue_isGrammatical_inEveryLanguage() throws {
        let table: [(locale: String, done: Int, total: Int, expected: String)] = [
            ("en", 1, 3, "1 of 3 steps done"),
            ("de", 1, 3, "1 von 3 Schritten erledigt"),
            ("es", 1, 3, "1 de 3 pasos completados"),
            ("fr", 1, 3, "Étapes terminées\u{00A0}: 1 sur 3"),
            ("it", 1, 3, "Passaggi completati: 1 su 3"),
            ("nl", 1, 3, "1 van 3 stappen klaar"),
            ("en", 1, 1, "1 of 1 step done"),
            ("de", 1, 1, "1 von 1 Schritt erledigt"),
            ("es", 1, 1, "1 de 1 paso completado"),
            ("fr", 1, 1, "Étapes terminées\u{00A0}: 1 sur 1"),
            ("it", 1, 1, "Passaggi completati: 1 su 1"),
            ("nl", 1, 1, "1 van 1 stap klaar"),
        ]
        for row in table {
            let path = try XCTUnwrap(Bundle.main.path(forResource: row.locale, ofType: "lproj"),
                                     "\(row.locale).lproj is not in the app bundle")
            let bundle = try XCTUnwrap(Bundle(path: path), "\(row.locale).lproj does not open")
            let rendered = String(localized: "getStarted.progress.value",
                                  defaultValue: "\(row.done) of \(row.total) steps done",
                                  bundle: bundle, locale: Locale(identifier: row.locale))
            XCTAssertEqual(rendered, row.expected, "\(row.locale), \(row.done) of \(row.total)")
        }
    }

    // MARK: - Ultra example, isolation note, example note (Part 2)

    func test_ultraExampleBody_byAudience() {
        let table: [(audience: GetStartedAudience, title: String, expected: String)] = [
            (.pro, "3reate", "Free example: a map, key points, topics and best moments for 3reate"),
            (.ultra, "3reate", "A map, key points, topics and best moments for an episode of 3reate"),
            // The title is data from the server: it goes in as it is, trimmed.
            (.pro, "  Hello Internet \n", "Free example: a map, key points, topics and best moments for Hello Internet"),
            (.ultra, "100% Hits", "A map, key points, topics and best moments for an episode of 100% Hits"),
            // No audience but Pro and Ultra reads the in-app wording: their example is on the web.
            (.vault, "3reate", "Summaries, key points, topics and moments for an episode."),
            (.ownServer, "3reate", "Summaries, key points, topics and moments for an episode."),
            (.yourPodsSync, "3reate", "Summaries, key points, topics and moments for an episode."),
            // EDGE: a sentence that ends "for ." is not a sentence, so a blank title falls back to the web wording.
            (.pro, "", "Summaries, key points, topics and moments for an episode."),
            (.ultra, "   \n", "Summaries, key points, topics and moments for an episode."),
        ]
        for row in table {
            XCTAssertEqual(GetStartedCopy.ultraExampleBody(audience: row.audience, showTitle: row.title), row.expected,
                           "\(row.audience), title \"\(row.title)\"")
        }
    }

    func test_ultraExampleLines() {
        XCTAssertEqual(GetStartedCopy.ultraExampleWebBody, "Summaries, key points, topics and moments for an episode.")
        XCTAssertEqual(GetStartedCopy.ultraExampleOpensInBrowser, "Opens an example in your browser.")
        XCTAssertEqual(GetStartedCopy.ultraOwnBody, "Get the extras for one episode, or for every new one automatically")
    }

    /// The approved wording, word for word, by device. The note must never claim more: no "never", nothing about a price, a plan or
    /// the Sync tier.
    func test_isolationNote_byDevice() {
        let table: [(device: SyncChoiceDevice, expected: String)] = [
            (.iPhone, "This opens a web page in your browser and shares nothing from your library. Without a YourPods account, YourPods on this iPhone doesn't contact our servers on its own."),
            (.iPad, "This opens a web page in your browser and shares nothing from your library. Without a YourPods account, YourPods on this iPad doesn't contact our servers on its own."),
            (.mac, "This opens a web page in your browser and shares nothing from your library. Without a YourPods account, YourPods on this Mac doesn't contact our servers on its own."),
        ]
        for row in table {
            let note = GetStartedCopy.isolationNote(device: row.device)
            XCTAssertEqual(note, row.expected, "\(row.device)")
            for forbidden in ["never", "Ultra", "Sync", "price", "$", "free", "Pro"] {
                XCTAssertFalse(note.contains(forbidden), "\(row.device) note must not mention \"\(forbidden)\"")
            }
        }
    }

    func test_ultraLater_byVaultAndOwnServer_andNilForYourPods() {
        XCTAssertEqual(GetStartedCopy.ultraLater(syncMode: .vault),
                       "Ultra can be added beside Vault Mode at any time, in Settings → Sync & Account.")
        XCTAssertEqual(GetStartedCopy.ultraLater(syncMode: .ownServer),
                       "Ultra can be added beside your own sync at any time, in Settings → Sync & Account.")
        XCTAssertNil(GetStartedCopy.ultraLater(syncMode: .yourPods))
    }

    /// The route the line names is real: `SettingsPane.syncAndAccount` is the Settings category that holds the plan row
    /// (`ProNudgeRow`) and, beside it, the Ultra offer. If that category is renamed, this line is wrong until it is reworded.
    func test_ultraLater_namesTheSettingsCategoryByItsRealTitle() throws {
        let category = SettingsPane.syncAndAccount.title
        XCTAssertEqual(category, "Sync & Account")
        for mode in [GetStartedSyncMode.vault, .ownServer] {
            let line = try XCTUnwrap(GetStartedCopy.ultraLater(syncMode: mode))
            XCTAssertTrue(line.contains("Settings → \(category)"), "\(mode): \(line)")
        }
    }

    func test_exampleNote() {
        XCTAssertEqual(GetStartedCopy.exampleNoteTitle, "This is an example.")
        XCTAssertEqual(GetStartedCopy.addMyShows, "Add My Shows")
        let named = "3reate is a podcast we unlocked so you can see Ultra right away. You can turn Ultra on for any podcast you follow, or for a single episode."
        let unnamed = "This is a podcast we unlocked so you can see Ultra right away. You can turn Ultra on for any podcast you follow, or for a single episode."
        let table: [(title: String, expected: String)] = [
            ("3reate", named),
            ("  3reate \n", named),
            // EDGE: the list can name no title; the sentence must still read as a sentence.
            ("", unnamed),
            ("  \t\n", unnamed),
        ]
        for row in table {
            XCTAssertEqual(GetStartedCopy.exampleNoteBody(showTitle: row.title), row.expected, "title \"\(row.title)\"")
        }
    }

    // MARK: - The five languages

    private static let languages = ["de", "es", "fr", "it", "nl"]

    private func lproj(_ locale: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: locale, ofType: "lproj"), "\(locale).lproj is not in the app bundle")
        return try XCTUnwrap(Bundle(path: path), "\(locale).lproj does not open")
    }

    /// `key` as `locale` reads it, or a visible marker when the language has no entry (the bundle would answer with the key).
    private func rendered(_ key: String, _ locale: String) throws -> String {
        try lproj(locale).localizedString(forKey: key, value: "⟦missing \(key)⟧", table: nil)
    }

    private func containsWord(_ text: String, _ word: String) -> Bool {
        text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: word))\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The note is the public promise, so each of the fifteen translations (five languages, three devices) is pinned by its exact
    /// words, read from the language's own `.lproj`. English is pinned the same way in `test_isolationNote_byDevice`; its stable-ID
    /// keys are served from the code's own default, so `en.lproj` holds no entry to read. Each sentence says that opening the example
    /// shares nothing from the library and that, without a YourPods account, the app does not contact our servers *on its own*
    /// (never "never"), names its own device, and mentions no plan, price or sync. A reword is a deliberate change to this table.
    func test_isolationNote_inEveryLanguage_isPinnedByExactString() throws {
        let keys = ["getStarted.ultra.note.iPhone", "getStarted.ultra.note.iPad", "getStarted.ultra.note.mac"]
        let expected: [String: [String]] = [
            "de": [
                "Dadurch öffnet sich eine Webseite in deinem Browser, und aus deiner Mediathek wird nichts geteilt. Ohne YourPods-Account kontaktiert YourPods auf diesem iPhone unsere Server nicht von sich aus.",
                "Dadurch öffnet sich eine Webseite in deinem Browser, und aus deiner Mediathek wird nichts geteilt. Ohne YourPods-Account kontaktiert YourPods auf diesem iPad unsere Server nicht von sich aus.",
                "Dadurch öffnet sich eine Webseite in deinem Browser, und aus deiner Mediathek wird nichts geteilt. Ohne YourPods-Account kontaktiert YourPods auf diesem Mac unsere Server nicht von sich aus.",
            ],
            "es": [
                "Esto abre una página web en tu navegador y no comparte nada de tu biblioteca. Sin una cuenta de YourPods, YourPods en este iPhone no se conecta por sí solo a nuestros servidores.",
                "Esto abre una página web en tu navegador y no comparte nada de tu biblioteca. Sin una cuenta de YourPods, YourPods en este iPad no se conecta por sí solo a nuestros servidores.",
                "Esto abre una página web en tu navegador y no comparte nada de tu biblioteca. Sin una cuenta de YourPods, YourPods en este Mac no se conecta por sí solo a nuestros servidores.",
            ],
            "fr": [
                "Cela ouvre une page web dans votre navigateur et ne partage rien de votre bibliothèque. Sans compte YourPods, YourPods sur cet iPhone ne contacte pas nos serveurs de lui-même.",
                "Cela ouvre une page web dans votre navigateur et ne partage rien de votre bibliothèque. Sans compte YourPods, YourPods sur cet iPad ne contacte pas nos serveurs de lui-même.",
                "Cela ouvre une page web dans votre navigateur et ne partage rien de votre bibliothèque. Sans compte YourPods, YourPods sur ce Mac ne contacte pas nos serveurs de lui-même.",
            ],
            "it": [
                "Si apre una pagina web nel browser, senza condividere nulla della tua libreria. Senza un account YourPods, YourPods su questo iPhone non contatta i nostri server di sua iniziativa.",
                "Si apre una pagina web nel browser, senza condividere nulla della tua libreria. Senza un account YourPods, YourPods su questo iPad non contatta i nostri server di sua iniziativa.",
                "Si apre una pagina web nel browser, senza condividere nulla della tua libreria. Senza un account YourPods, YourPods su questo Mac non contatta i nostri server di sua iniziativa.",
            ],
            "nl": [
                "Dit opent een webpagina in je browser en deelt niets uit je bibliotheek. Zonder YourPods-account neemt YourPods op deze iPhone uit zichzelf geen contact op met onze servers.",
                "Dit opent een webpagina in je browser en deelt niets uit je bibliotheek. Zonder YourPods-account neemt YourPods op deze iPad uit zichzelf geen contact op met onze servers.",
                "Dit opent een webpagina in je browser en deelt niets uit je bibliotheek. Zonder YourPods-account neemt YourPods op deze Mac uit zichzelf geen contact op met onze servers.",
            ],
        ]
        for locale in Self.languages {
            let strings = try XCTUnwrap(expected[locale], "no pinned notes for \(locale)")
            XCTAssertEqual(strings.count, keys.count, locale)
            for (key, pinned) in zip(keys, strings) {
                XCTAssertEqual(try rendered(key, locale), pinned, "\(locale) \(key)")
            }
        }
    }

    /// The two titled bodies in French and Italian, as reworded so they read right for any podcast title.
    func test_titledBodies_inFrenchAndItalian_arePinned() throws {
        let expected: [(locale: String, key: String, format: String)] = [
            ("fr", "getStarted.ultra.body.pro", "Exemple gratuit : une carte, les points clés, les sujets et les meilleurs moments pour %@"),
            ("fr", "getStarted.ultra.body.ultra", "Une carte, les points clés, les sujets et les meilleurs moments d’un épisode du podcast %@"),
            ("it", "getStarted.ultra.body.pro", "Esempio gratuito: una mappa, punti chiave, argomenti e i momenti migliori del podcast %@"),
            ("it", "getStarted.ultra.body.ultra", "Una mappa, punti chiave, argomenti e i momenti migliori di un episodio del podcast %@"),
        ]
        for row in expected {
            XCTAssertEqual(try rendered(row.key, row.locale), row.format, "\(row.locale) \(row.key)")
        }
    }

    /// "Settings → Sync & Account" and "Vault Mode" are names of things in the app, so each language must use that language's own
    /// name for them, or the line points at a label the listener cannot find.
    func test_ultraLater_inEveryLanguage_usesTheAppsOwnNames() throws {
        for locale in Self.languages {
            let settings = try rendered("Settings", locale)
            let category = try rendered("Sync & Account", locale)
            let vault = try rendered("Vault Mode", locale)
            let vaultLine = try rendered("getStarted.ultra.later.vault", locale)
            let serverLine = try rendered("getStarted.ultra.later.ownServer", locale)
            for (name, line) in [("vault", vaultLine), ("ownServer", serverLine)] {
                XCTAssertTrue(line.contains("\(settings) → \(category)"), "\(locale) \(name) must name \"\(settings) → \(category)\": \(line)")
            }
            XCTAssertTrue(vaultLine.contains(vault), "\(locale) vault line must name \"\(vault)\": \(vaultLine)")
            XCTAssertFalse(vaultLine.hasPrefix("⟦missing"))
            XCTAssertFalse(serverLine.hasPrefix("⟦missing"))
        }
    }

    /// A podcast's title is data, so a sentence that wraps one must read right for any title. French "de %@" is wrong before a
    /// vowel ("de Intelligence") and before an article ("de Le Podcast"), and Italian "di" before an article ("di Il Post"), so the French
    /// sentences read "pour %@" and "du podcast %@" and the Italian ones "del podcast %@", none of which depends on the title's first word.
    /// Each translation carries the placeholder exactly once, and the unnamed sentence carries none.
    func test_titleSentences_inEveryLanguage_carryTheTitleOnce_andFrenchAvoidsDe() throws {
        let titled = ["getStarted.ultra.body.pro", "getStarted.ultra.body.ultra", "getStarted.example.body"]
        for locale in Self.languages {
            for key in titled {
                let format = try rendered(key, locale)
                XCTAssertFalse(format.hasPrefix("⟦missing"), "\(locale) \(key) has no catalog entry")
                XCTAssertEqual(format.components(separatedBy: "%@").count - 1, 1, "\(locale) \(key) needs exactly one %@: \(format)")
                if locale == "fr" {
                    XCTAssertFalse(format.contains("de %@"), "fr \(key) elides or contracts wrongly before a title: \(format)")
                    XCTAssertFalse(format.contains("des %@"), "fr \(key) contracts wrongly before a title: \(format)")
                }
                // Italian "di" before a title that starts with an article ("di Il Post") needs "del"/"della": "del podcast %@" does not.
                if locale == "it" {
                    XCTAssertFalse(format.contains("di %@"), "it \(key) contracts wrongly before a title: \(format)")
                }
                // The same sentence, rendered with titles that break "de" in French, still has the title once, intact.
                for title in ["Intelligence Matters", "Le Podcast", "3reate", "L’Heure du crime"] {
                    let sentence = String(format: format, title)
                    XCTAssertEqual(sentence.components(separatedBy: title).count - 1, 1, "\(locale) \(key) with \(title): \(sentence)")
                }
            }
            let unnamed = try rendered("getStarted.example.body.unnamed", locale)
            XCTAssertFalse(unnamed.hasPrefix("⟦missing"), "\(locale) unnamed has no catalog entry")
            XCTAssertFalse(unnamed.contains("%@"), "\(locale) unnamed must carry no placeholder: \(unnamed)")
        }
    }
}
