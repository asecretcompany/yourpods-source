import XCTest

/// The words of the Ultra surface, read from the catalog (for the keys that exist so far).
///
/// The app's translation glossary outranks the web's wording where they differ: German says "Folge" for an episode, French
/// addresses the listener as vous, and Dutch action buttons are in the imperative stem. A string the web wrote the other way is
/// translated here to the app's rule, and these tests keep it there.
final class UltraCopyGuardTests: XCTestCase {

    private static let locales = ["de", "es", "fr", "it", "nl"]

    private static func catalog() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap((object as? [String: Any])?["strings"] as? [String: Any])
    }

    /// One locale's text for a key; plural keys read their `other` case.
    private static func text(_ key: String, _ locale: String, in strings: [String: Any]) -> String? {
        let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
        if let unit = entry?["stringUnit"] as? [String: Any] { return unit["value"] as? String }
        let other = (((entry?["variations"] as? [String: Any])?["plural"] as? [String: Any])?["other"] as? [String: Any])?["stringUnit"] as? [String: Any]
        return other?["value"] as? String
    }

    private static func ultraKeys(_ strings: [String: Any]) -> [String] {
        strings.keys.filter { $0.hasPrefix("ultra.") }.sorted()
    }

    func test_everyUltraKey_isTranslatedIntoEveryLanguage() throws {
        let strings = try Self.catalog()
        let keys = Self.ultraKeys(strings)
        XCTAssertGreaterThanOrEqual(keys.count, 40, "the scan found only \(keys.count) ultra.* keys: it has stopped matching")
        for key in keys {
            XCTAssertFalse(Self.text(key, "en", in: strings)?.isEmpty ?? true, "\(key): no English")
            for locale in Self.locales {
                XCTAssertFalse(Self.text(key, locale, in: strings)?.isEmpty ?? true, "\(key): no \(locale)")
            }
        }
    }

    func test_germanSaysFolge_neverEpisode() throws {
        let strings = try Self.catalog()
        for key in Self.ultraKeys(strings) {
            let german = try XCTUnwrap(Self.text(key, "de", in: strings))
            XCTAssertNil(german.range(of: #"\bEpisode(n)?\b"#, options: .regularExpression),
                         "\(key): the glossary says Folge: \(german)")
        }
    }

    func test_frenchAddressesTheListenerAsVous() throws {
        let strings = try Self.catalog()
        for key in Self.ultraKeys(strings) {
            let french = try XCTUnwrap(Self.text(key, "fr", in: strings))
            XCTAssertNil(french.range(of: #"(?i)\b(tu|toi|ton|ta|tes|réessaie|essaie|continue|écoute)\b"#, options: .regularExpression),
                         "\(key): French uses vous: \(french)")
        }
        XCTAssertEqual(Self.text("ultra.auto.failed", "fr", in: strings), "Ça n’a pas marché. Réessayez.")
    }

    /// The Dutch buttons and tooltips are in the imperative stem, as the app's older keys are ("Speel aflevering af", "Hervat").
    func test_dutchButtonsAreInTheImperativeStem() throws {
        let strings = try Self.catalog()
        let expected: [(key: String, nl: String)] = [
            ("ultra.topics.play", "Speel dit onderwerp af"),
            ("ultra.moment.play", "Speel dit moment af"),
            ("ultra.topics.hearWhole", "Luister naar het hele onderwerp"),
            ("ultra.moment.keepListening", "Luister vanaf hier verder"),
            ("ultra.moment.playFromHere", "Speel de aflevering af vanaf dit punt"),
            ("ultra.topics.tryAgain", "Probeer opnieuw"),
            ("ultra.moment.pause", "Pauzeer"),
            ("ultra.moment.resume", "Hervat"),
            ("ultra.results.seeAll", "Toon alle %lld"),
        ]
        for row in expected {
            XCTAssertEqual(Self.text(row.key, "nl", in: strings), row.nl, row.key)
        }
    }

    func test_theTopicLength_isMinutesOnly_inEveryLanguage() throws {
        let strings = try Self.catalog()
        let expected = ["en": "%lld min", "de": "%lld Min.", "es": "%lld min", "fr": "%lld min", "it": "%lld min", "nl": "%lld min"]
        for (locale, value) in expected {
            XCTAssertEqual(Self.text("ultra.topics.length", locale, in: strings), value, "ultra.topics.length (\(locale)): the web's {min} min")
        }
    }

    /// The run banner. "Topic" is the web's `topics.badge` in every language; the web has no singular "Moment" (its nouns come
    /// from `moment.play`: "this moment"), and no Stop, so those follow the app's own words: Stop is the existing "Stop" key's.
    func test_theRunBanner_usesTheWebsTopicWord_theAppsStop_andAHintInEveryLanguage() throws {
        let strings = try Self.catalog()
        let expected: [(key: String, values: [String: String])] = [
            ("ultra.banner.topic", ["en": "Topic · %@", "de": "Thema · %@", "es": "Tema · %@", "fr": "Sujet · %@",
                                    "it": "Argomento · %@", "nl": "Onderwerp · %@"]),
            ("ultra.banner.moment", ["en": "Moment · %@", "de": "Moment · %@", "es": "Momento · %@", "fr": "Moment · %@",
                                     "it": "Momento · %@", "nl": "Moment · %@"]),
            ("ultra.banner.stop", ["en": "Stop", "de": "Stoppen", "es": "Detener", "fr": "Arrêter", "it": "Interrompi", "nl": "Stop"]),
            ("ultra.banner.stopHint", [
                "en": "Returns to the episode you were listening to.",
                "de": "Kehrt zur Folge zurück, die du gerade gehört hast.",
                "es": "Vuelve al episodio que estabas escuchando.",
                "fr": "Revient à l’épisode que vous écoutiez.",
                "it": "Torna all’episodio che stavi ascoltando.",
                "nl": "Gaat terug naar de aflevering waar je naar luisterde."]),
        ]
        for row in expected {
            for (locale, value) in row.values {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), value, "\(row.key) (\(locale))")
            }
        }
        // The existing Stop key (a Shortcuts tile) and the banner's must not drift apart: one word for Stop in the app.
        for locale in Self.locales {
            XCTAssertEqual(Self.text("ultra.banner.stop", locale, in: strings), Self.text("Stop", locale, in: strings),
                           "the banner's Stop is the app's Stop (\(locale))")
        }
    }

    /// The reader's Ultra words. The speakers sentence is the web's `caveat.speakers` in every language: it
    /// addresses nobody, so French keeps the web's wording. "Ultra" is a product name and stays as written.
    func test_theReadersUltraWords_areTheWebsSentence_andTheProductNameUntranslated() throws {
        let strings = try Self.catalog()
        let expected: [(key: String, values: [String: String])] = [
            ("ultra.source.ultra", ["en": "Ultra", "de": "Ultra", "es": "Ultra", "fr": "Ultra", "it": "Ultra", "nl": "Ultra"]),
            ("ultra.caveat.speakers", [
                "en": "Speaker labels can be wrong, and some voices are unnamed.",
                "de": "Sprecherangaben können falsch sein, und manche Stimmen haben keinen Namen.",
                "es": "Las etiquetas de quién habla pueden ser incorrectas, y algunas voces no tienen nombre.",
                "fr": "Les noms des intervenants peuvent être faux, et certaines voix n’ont pas de nom.",
                "it": "Le etichette di chi parla possono essere sbagliate e alcune voci non hanno un nome.",
                "nl": "Sprekerlabels kunnen onjuist zijn en sommige stemmen hebben geen naam."]),
        ]
        for row in expected {
            for (locale, value) in row.values {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), value, "\(row.key) (\(locale))")
            }
        }
    }

    /// The sentence under Ultra's times when the loaded copy's length differs from the measured one (web
    /// `caveat.approximate`). The web's words in every language except German, which says "Folge". It addresses
    /// nobody, so French keeps the web's wording.
    func test_theApproximateTimesSentence_isTheWebs_exceptThatGermanSaysFolge() throws {
        let strings = try Self.catalog()
        let values = ["en": "Times are approximate for this copy of the episode.",
                      "de": "Die Zeiten sind für diese Kopie der Folge nur ungefähr.",
                      "es": "Los tiempos son aproximados para esta copia del episodio.",
                      "fr": "Les repères de temps sont approximatifs pour cette copie de l’épisode.",
                      "it": "I tempi sono approssimativi per questa copia dell'episodio.",
                      "nl": "Tijden zijn bij benadering voor deze kopie van de aflevering."]
        for (locale, value) in values {
            XCTAssertEqual(Self.text("ultra.caveat.approximate", locale, in: strings), value, "ultra.caveat.approximate (\(locale))")
        }
    }

    /// The chapter switch's words. "Which version" and "Publisher" are the web's (`ultra.source.label`,
    /// `ultra.source.publisher`) in every language; "Mine" has no web word, and answers the label in the app's register (French
    /// keeps vous), naming the device the way the app's other strings do. "Ultra" stays as written.
    func test_theChapterSwitchWords_areTheWebsWhereTheWebHasThem_inEveryLanguage() throws {
        let strings = try Self.catalog()
        let expected: [(key: String, values: [String: String])] = [
            ("ultra.source.label", ["en": "Which version", "de": "Welche Version", "es": "Qué versión", "fr": "Quelle version",
                                    "it": "Quale versione", "nl": "Welke versie"]),
            ("ultra.source.publisher", ["en": "Publisher", "de": "Herausgeber", "es": "Editor", "fr": "Éditeur",
                                        "it": "Editore", "nl": "Uitgever"]),
            ("ultra.source.mine", [
                "en": "Mine (made on your device)",
                "de": "Meine (auf deinem Gerät erstellt)",
                "es": "La mía (creada en tu dispositivo)",
                "fr": "La mienne (créée sur votre appareil)",
                "it": "La mia (creata sul tuo dispositivo)",
                "nl": "De mijne (gemaakt op je apparaat)"]),
            ("a11y.chapters.source.hint", [
                "en": "Choose which version of the chapters to show.",
                "de": "Wähle aus, welche Version der Kapitel angezeigt wird.",
                "es": "Elige qué versión de los capítulos mostrar.",
                "fr": "Choisissez la version des chapitres à afficher.",
                "it": "Scegli quale versione dei capitoli mostrare.",
                "nl": "Kies welke versie van de hoofdstukken wordt getoond."]),
        ]
        for row in expected {
            for (locale, value) in row.values {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), value, "\(row.key) (\(locale))")
            }
        }
    }

    /// The Topics section of Settings. The web's words in every language (`topics.settingNote` … `settingNextPart`), with these
    /// changes: German says "Folge", and Dutch says "Volgend deel" (het-word). The `item` choice is the web's
    /// "Next item in Up Next" again (Up Next holds topic rows once clip sync is on).
    /// The footer is not on the web.
    func test_theTopicsSettings_areInEveryLanguage_asTheWebWroteThem_exceptWhereTheAppsOwnWordsWin() throws {
        let strings = try Self.catalog()
        let expected: [(key: String, values: [String: String])] = [
            ("ultra.topics.settingNote", [
                "en": "Note at a topic’s jump", "de": "Hinweis beim Themensprung", "es": "Aviso en el salto de un tema", "fr": "Note lors d’un saut de sujet", "it": "Nota al salto di un argomento", "nl": "Melding bij een sprong in een onderwerp"]),
            ("ultra.topics.settingNoteHint", [
                "en": "Shows \"Later in the episode\" when a topic skips ahead.", "de": "Zeigt „Später in der Folge“, wenn ein Thema nach vorn springt.", "es": "Muestra «Más adelante en el episodio» cuando un tema salta hacia delante.", "fr": "Affiche « Plus loin dans l’épisode » quand un sujet saute en avant.", "it": "Mostra «Più avanti nell’episodio» quando un argomento salta in avanti.", "nl": "Toont “Later in de aflevering” als een onderwerp vooruitspringt."]),
            ("ultra.topics.settingSound", [
                "en": "Sound at a topic’s jump", "de": "Ton beim Themensprung", "es": "Sonido en el salto de un tema", "fr": "Son lors d’un saut de sujet", "it": "Suono al salto di un argomento", "nl": "Geluid bij een sprong in een onderwerp"]),
            ("ultra.topics.settingSoundHint", [
                "en": "Plays a short chime when a topic skips ahead.", "de": "Spielt einen kurzen Klang ab, wenn ein Thema nach vorn springt.", "es": "Reproduce un breve aviso sonoro cuando un tema salta hacia delante.", "fr": "Joue un court carillon quand un sujet saute en avant.", "it": "Riproduce un breve suono quando un argomento salta in avanti.", "nl": "Speelt een kort belletje af als een onderwerp vooruitspringt."]),
            ("ultra.topics.settingNext", [
                "en": "Next during a topic", "de": "Weiter während eines Themas", "es": "Siguiente durante un tema", "fr": "Suivant pendant un sujet", "it": "Successivo durante un argomento", "nl": "Volgende tijdens een onderwerp"]),
            ("ultra.topics.settingNextPart", [
                "en": "Next part of the topic", "de": "Nächster Teil des Themas", "es": "Siguiente parte del tema", "fr": "Partie suivante du sujet", "it": "Parte successiva dell’argomento", "nl": "Volgend deel van het onderwerp"]),
            ("ultra.topics.settingNextItem", [
                "en": "Next item in Up Next", "de": "Nächster Eintrag in „Als Nächstes“", "es": "Siguiente elemento de «A continuación»", "fr": "Élément suivant dans « À suivre »", "it": "Elemento successivo nella coda Prossimi", "nl": "Volgende item in de wachtrij"]),
            ("ultra.topics.settingsFooter", [
                "en": "How a topic plays when it jumps to a later part of the episode.", "de": "Wie ein Thema abgespielt wird, wenn es zu einem späteren Teil der Folge springt.", "es": "Cómo se reproduce un tema cuando salta a una parte posterior del episodio.", "fr": "Comment un sujet est lu lorsqu’il saute vers une partie plus loin dans l’épisode.", "it": "Come viene riprodotto un argomento quando salta a una parte successiva dell’episodio.", "nl": "Hoe een onderwerp wordt afgespeeld als het naar een later deel van de aflevering springt."]),
        ]
        for row in expected {
            for (locale, value) in row.values {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), value, "\(row.key) (\(locale))")
            }
        }
    }

    /// The hint under the note switch quotes the note the player shows: a retranslation of either one cannot leave the settings quoting
    /// something else. (The Next choice no longer names Up Next: see the Topics settings test above.)
    func test_theNoteHint_quotesTheNoteThePlayerShows() throws {
        let strings = try Self.catalog()
        for locale in ["en"] + Self.locales {
            let note = try XCTUnwrap(Self.text("ultra.topic.laterInEpisode", locale, in: strings), "laterInEpisode (\(locale))")
            let hint = try XCTUnwrap(Self.text("ultra.topics.settingNoteHint", locale, in: strings), "settingNoteHint (\(locale))")
            XCTAssertTrue(hint.contains(note), "\(locale): the hint quotes \"\(note)\", the note the player shows: \(hint)")
        }
    }

    /// The row's Pause is the app's Pause (the existing `Pause` key, the VERB the play button speaks), in every language: German
    /// "Pausieren" and Spanish "Pausar" (button mood: infinitive), not the noun the first draft used.
    func test_theRowsPause_isTheAppsPause_inEveryLanguage() throws {
        let strings = try Self.catalog()
        let expected = ["de": "Pausieren", "es": "Pausar"]
        for locale in Self.locales {
            let app = try XCTUnwrap(Self.text("Pause", locale, in: strings), "the app's Pause (\(locale))")
            XCTAssertEqual(Self.text("ultra.moment.pause", locale, in: strings), app, "the row's Pause is the app's Pause (\(locale))")
            if let word = expected[locale] { XCTAssertEqual(app, word, "the app's own Pause (\(locale))") }
        }
        XCTAssertEqual(Self.text("ultra.moment.pause", "en", in: strings), "Pause")
    }

    /// What the data-transparency screen says is sent: the feed address and the episode's identifier go when an episode of a
    /// podcast in the library is opened with Ultra on (the sheet reads its results then), when the listener unlocks an episode, and when the listener asks Ultra to try again,
    /// and playing or resuming an episode, or opening its transcript, checks that episode with Ultra too;
    /// the done mark covers a moment or topic played to its end or kept listening from. Both end "Ultra accounts only." in every language.
    func test_thePrivacyDetails_sayWhatIsActuallySent() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.text("ultra.privacy.used.detail", "en", in: strings),
                       "The podcast's feed address and the episode's identifier, when you open an episode of a podcast in your library with Ultra on, when you unlock an episode, and when you ask Ultra to try again. Playing or resuming an episode, or opening its transcript, also checks that episode with Ultra. Ultra accounts only.")
        let unlocking = ["de": "freischaltest", "es": "desbloqueas", "fr": "débloquez", "it": "sblocchi", "nl": "ontgrendelt"]
        for (locale, verb) in unlocking {
            XCTAssertTrue(Self.text("ultra.privacy.used.detail", locale, in: strings)?.contains(verb) == true,
                          "ultra.privacy.used.detail (\(locale)) must say that unlocking sends it too")
        }
        XCTAssertEqual(Self.text("ultra.privacy.finished.detail", "en", in: strings),
                       "Which Ultra moments and topics you played to the end, or kept listening from, so they show as done on your other devices. Ultra accounts only.")
        XCTAssertEqual(Self.text("ultra.privacy.followed.label", "en", in: strings), "Podcasts you set to automatic")
        XCTAssertEqual(Self.text("ultra.privacy.followed.detail", "en", in: strings),
                       "The podcast's feed address, when you open the podcast or its settings with Ultra on, and when you turn automatic processing on or off for it. Ultra accounts only.")
        let closing = ["en": "Ultra accounts only.", "de": "Nur für Ultra-Accounts.", "es": "Solo para cuentas de Ultra.", "fr": "Réservé aux comptes Ultra.",
                       "it": "Solo per gli account Ultra.", "nl": "Alleen voor Ultra-accounts."]
        for key in ["ultra.privacy.used.detail", "ultra.privacy.finished.detail", "ultra.privacy.followed.detail"] {
            for (locale, sentence) in closing {
                XCTAssertTrue(Self.text(key, locale, in: strings)?.hasSuffix(sentence) == true, "\(key) (\(locale)) keeps its closing sentence")
            }
        }
    }

    func test_noUltraValueSaysCreditsOrNamesAnAdBlocker() throws {
        let strings = try Self.catalog()
        for key in Self.ultraKeys(strings) {
            for locale in ["en"] + Self.locales {
                let value = try XCTUnwrap(Self.text(key, locale, in: strings))
                XCTAssertNil(value.range(of: #"(?i)cr[eé]dit|ad.?block|ads? (are )?(blocked|removed)"#, options: .regularExpression),
                             "\(key) (\(locale)): \(value)")
            }
        }
    }

    // MARK: - The unlock card's words

    /// The English of every string the unlock card, its confirmation, the reasons, the stages and the Settings switch use: the
    /// app's own unlock-card wording, and for the eleven reasons and five stages the web's own English. `LocalizedKeyCatalogGuardTests` scans
    /// `String(localized:)` sites only, so the keys the app reads as `LocalizedStringResource` (reasons and stages) are proved to
    /// exist by this table and by nothing else.
    private static let unlockCardEnglish: [(key: String, english: String)] = [
        ("ultra.card.title",
         "Unlock with Ultra"),
        ("ultra.card.what",
         "A transcript with speaker names, chapters, a summary, key points and the best moments."),
        ("ultra.card.cost",
         "Uses part of your allowance"),
        ("ultra.card.eta",
         "Ready in a few minutes."),
        ("ultra.card.already",
         "Already processed, so it is ready at once and uses less of your allowance."),
        ("ultra.card.unlock",
         "Unlock"),
        ("ultra.card.workingTitle",
         "Working on it"),
        ("ultra.card.slow",
         "This is taking longer than usual. Your allowance is only used when it finishes."),
        ("ultra.card.workingNote",
         "You can close this; we'll tell you when it's ready."),
        ("ultra.card.readyTitle",
         "Ready"),
        ("ultra.card.failedTitle",
         "This episode couldn't be processed"),
        ("ultra.card.notCharged",
         "You were not charged."),
        ("ultra.card.unavailableTitle",
         "Ultra can't process this episode"),
        ("ultra.card.creditsTitle",
         "Not enough allowance left"),
        ("ultra.card.creditsBody",
         "This episode needs more than you have left. Your allowance renews on %@."),
        ("ultra.card.creditsBodyNoDate",
         "This episode needs more than you have left."),
        ("ultra.confirm.titleUnknown",
         "Use part of your allowance?"),
        ("ultra.reasons.privateFeed",
         "Ultra works with public podcasts during the public preview. This one is private or paid."),
        ("ultra.reasons.unsupportedLanguage",
         "Ultra works with podcasts in English for now. More languages are coming soon."),
        ("ultra.reasons.noGuid",
         "This episode can't be processed. Its podcast doesn't publish the details Ultra needs to identify it."),
        ("ultra.reasons.notInFeed",
         "The podcast no longer lists this episode, or it has no audio, so Ultra can't process it."),
        ("ultra.reasons.blocked",
         "The publisher has asked us not to process this podcast."),
        ("ultra.reasons.tooLarge",
         "This episode is too long to process."),
        ("ultra.reasons.robotsDisallow",
         "The publisher's site doesn't allow automated downloads."),
        ("ultra.reasons.enclosureUnavailable",
         "The podcast's server refused our download."),
        ("ultra.reasons.feedUnreachable",
         "We couldn't reach this podcast. Try again later."),
        ("ultra.reasons.serviceUnavailable",
         "Ultra was unavailable for a while, so this episode wasn't processed. Try again now."),
        ("ultra.reasons.generic",
         "Something went wrong while processing this episode."),
        ("ultra.stages.queued",
         "Queued"),
        ("ultra.stages.downloading",
         "Downloading"),
        ("ultra.stages.transcribing",
         "Transcribing"),
        ("ultra.stages.analysing",
         "Analysing"),
        ("ultra.stages.uploading",
         "Finishing"),
        ("ultra.settings.instant",
         "Unlock without confirming"),
        ("ultra.settings.instantHint",
         "Unlocking an episode uses your allowance straight away. When this is off, unlocking asks you to confirm."),
    ]

    func test_theUnlockCardKeys_existInEnglishAndEveryLanguage_asThePlanWroteThem() throws {
        XCTAssertEqual(Self.unlockCardEnglish.count, 35, "a row was dropped from the table")
        XCTAssertEqual(Set(Self.unlockCardEnglish.map(\.key)).count, 35, "a key is in the table twice")
        let strings = try Self.catalog()
        for row in Self.unlockCardEnglish {
            XCTAssertEqual(Self.text(row.key, "en", in: strings), row.english, "\(row.key): English")
            for locale in Self.locales {
                let translated = Self.text(row.key, locale, in: strings)
                XCTAssertFalse(translated?.isEmpty ?? true, "\(row.key): no \(locale)")
                XCTAssertNotEqual(translated, row.english, "\(row.key): \(locale) is the English text")
            }
        }
    }

    /// The words no Ultra English string may contain: credit, beta, hold, expire, refill and top up.
    private static let bannedEnglish = #"(?i)credit|beta|hold|expire|refill|top.?up"#

    /// No Ultra English value in the catalog contains a banned word. It checks absence only: it does not require that "allowance",
    /// "Public Preview" or "renews" appear anywhere.
    func test_noUltraEnglish_saysCreditsBetaHoldExpireRefillOrTopUp() throws {
        let strings = try Self.catalog()
        for key in Self.ultraKeys(strings) {
            let english = try XCTUnwrap(Self.text(key, "en", in: strings), key)
            XCTAssertNil(english.range(of: Self.bannedEnglish, options: .regularExpression), "\(key): \(english)")
        }
    }

    /// A guard that cannot fail is not evidence: the pattern above must match the words it exists to catch.
    func test_theBannedEnglishPattern_catchesThePlantedWords_andNotTheRightOnes() {
        for planted in ["Hold to unlock", "Keep holding…", "Your credits", "Beta", "Refill on Nov 1", "Top up", "Top-up", "expires"] {
            XCTAssertNotNil(planted.range(of: Self.bannedEnglish, options: .regularExpression), planted)
        }
        for fine in ["Unlock", "Your allowance renews on Nov 1, 2026.", "Public Preview", "49,937 left"] {
            XCTAssertNil(fine.range(of: Self.bannedEnglish, options: .regularExpression), fine)
        }
    }

    /// The allowance figure and the renewal date are `%@`, never `%lld` ("49,937 left" needs digit grouping), and
    /// every language keeps exactly the English's count.
    func test_theAllowanceAndDateSpecifiers_areAtStrings_inEveryLanguage() throws {
        let strings = try Self.catalog()
        let rows: [(key: String, count: Int)] = [
            ("ultra.page.refill", 1), ("ultra.card.creditsBody", 1), ("ultra.card.creditsBodyNoDate", 0),
            ("ultra.confirm.titleUnknown", 0),
            ("ultra.notice.paused", 1), ("ultra.notice.pausedNoDate", 0),
        ]
        for row in rows {
            for locale in ["en"] + Self.locales {
                let value = try XCTUnwrap(Self.text(row.key, locale, in: strings), "\(row.key) (\(locale))")
                XCTAssertEqual(value.components(separatedBy: "%@").count - 1, row.count, "\(row.key) (\(locale)): \(value)")
                XCTAssertFalse(value.contains("%lld") || value.contains("%d"), "\(row.key) (\(locale)): a number specifier cannot group digits")
            }
        }
    }

    /// The figure keys of what is left and of an episode's cost are gone: the card and its confirmation say a share of the allowance and
    /// never a cost.
    func test_theFigureKeys_ofWhatIsLeftAndOfAnEpisodesCost_areRetired() throws {
        let strings = try Self.catalog()
        for key in ["ultra.page.left", "ultra.confirm.title", "ultra.confirm.left"] {
            XCTAssertNil(strings[key], "\(key): no figure of what is left and no per-episode cost anywhere")
        }
    }

    /// The glossary's button convention: German infinitive, Spanish infinitive, French infinitive, Italian imperative, Dutch imperative stem for
    /// buttons. The web's Dutch "Ontgrendelen" is an infinitive and reads wrong on a button.
    func test_theUnlockWords_followEachLanguagesButtonConvention() throws {
        let strings = try Self.catalog()
        let expected: [(key: String, values: [String: String])] = [
            ("ultra.card.unlock", ["en": "Unlock", "de": "Freischalten", "es": "Desbloquear", "fr": "Débloquer", "it": "Sblocca", "nl": "Ontgrendel"]),
            ("ultra.card.title", ["en": "Unlock with Ultra", "de": "Mit Ultra freischalten", "es": "Desbloquea con Ultra", "fr": "Débloquer avec Ultra",
                                  "it": "Sblocca con Ultra", "nl": "Ontgrendel met Ultra"]),
        ]
        for row in expected {
            for (locale, value) in row.values {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), value, "\(row.key) (\(locale))")
            }
        }
    }

    /// The web's hold-era keys are not ported (the apps confirm instead of holding), and the failed card's Try again reuses
    /// `ultra.topics.tryAgain`, so none of these keys exists.
    func test_noHoldEraKeyExists_andTheCardMintsNoSecondTryAgain() throws {
        let strings = try Self.catalog()
        for key in ["ultra.card.hold", "ultra.card.holding", "ultra.card.holdHelp", "ultra.card.retryHold", "ultra.card.retry"] {
            XCTAssertNil(strings[key], "\(key) must not exist")
        }
    }

    /// One word for the allowance per language, the one `syncError.ultraAllowance` already uses (and the web's): Kontingent,
    /// asignación, quota, disponibilità, bundel. Never the language's word for credits.
    func test_theAllowanceWord_isTheSameInEveryStringThatNamesIt() throws {
        let strings = try Self.catalog()
        let word = ["de": "Kontingent", "es": "asignación", "fr": "quota", "it": "disponibilità", "nl": "bundel"]
        let keys = ["syncError.ultraAllowance", "ultra.card.cost", "ultra.card.already", "ultra.card.slow", "ultra.card.creditsTitle",
                    "ultra.card.creditsBody", "ultra.confirm.titleUnknown", "ultra.settings.instantHint",
                    "ultra.page.creditsHeading", "ultra.auto.costUnknown", "ultra.auto.standing",
                    "ultra.auto.paused", "ultra.notice.paused", "ultra.notice.pausedNoDate",
                    "ultra.page.note", "ultra.settings.gaugeHint", "ultra.gauge.a11y"]
        for (locale, expectedWord) in word {
            for key in keys {
                let value = try XCTUnwrap(Self.text(key, locale, in: strings), "\(key) (\(locale))")
                XCTAssertTrue(value.localizedCaseInsensitiveContains(expectedWord), "\(key) (\(locale)) should say \(expectedWord): \(value)")
            }
        }
    }

    /// One plural case of one locale; nil when the key has no such case.
    private static func pluralText(_ key: String, _ category: String, _ locale: String, in strings: [String: Any]) -> String? {
        let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
        let unit = (((entry?["variations"] as? [String: Any])?["plural"] as? [String: Any])?[category] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    /// The follow switch's words: the web's English (`auto`) in the web's wording,
    /// and the five translations in the app's register (French "vous", German "Folge" and "Mediathek", the app's own allowance word).
    func test_theFollowControlWords_areInEveryLanguage() throws {
        let strings = try Self.catalog()
        let rows: [(key: String, texts: [String: String])] = [
            ("ultra.auto.label", [
                "en": "Process new episodes automatically", "de": "Neue Folgen automatisch verarbeiten",
                "es": "Procesar automáticamente los episodios nuevos", "fr": "Traiter automatiquement les nouveaux épisodes",
                "it": "Elabora automaticamente i nuovi episodi", "nl": "Nieuwe afleveringen automatisch verwerken"]),
            ("ultra.auto.costUnknown", [
                "en": "Each episode uses part of your allowance. How much depends on its length.",
                "de": "Jede Folge verbraucht einen Teil deines Kontingents. Wie viel, hängt von ihrer Länge ab.",
                "es": "Cada episodio usa una parte de tu asignación. Cuánto depende de su duración.",
                "fr": "Chaque épisode utilise une partie de votre quota. La part utilisée dépend de sa durée.",
                "it": "Ogni episodio usa una parte della tua disponibilità. Quanta dipende dalla sua durata.",
                "nl": "Elke aflevering gebruikt een deel van je bundel. Hoeveel hangt af van de lengte."]),
            ("ultra.auto.standing", [
                "en": "Starts with the next new episode. Each one uses part of your allowance. It pauses when your allowance runs out; episodes released while it is paused are not processed automatically, but you can unlock them by hand. If you turn it off, an episode already being prepared still finishes and uses your allowance.",
                "de": "Startet mit der nächsten neuen Folge. Jede verbraucht einen Teil deines Kontingents. Die Verarbeitung pausiert, wenn dein Kontingent aufgebraucht ist; Folgen, die während der Pause erscheinen, werden nicht automatisch verarbeitet, du kannst sie aber von Hand freischalten. Wenn du sie ausschaltest, wird eine Folge, die schon vorbereitet wird, trotzdem fertig und verbraucht dein Kontingent.",
                "es": "Empieza con el próximo episodio nuevo. Cada uno usa una parte de tu asignación. El procesamiento se pausa cuando se agota tu asignación; los episodios publicados durante la pausa no se procesan automáticamente, pero puedes desbloquearlos a mano. Si lo desactivas, un episodio que ya se está preparando se termina igualmente y usa tu asignación.",
                "fr": "Commence avec le prochain nouvel épisode. Chacun utilise une partie de votre quota. Le traitement se met en pause quand votre quota est épuisé ; les épisodes publiés pendant la pause ne sont pas traités automatiquement, mais vous pouvez les débloquer à la main. Si vous le désactivez, un épisode déjà en préparation sera quand même terminé et utilisera votre quota.",
                "it": "Parte dal prossimo nuovo episodio. Ognuno usa una parte della tua disponibilità. L'elaborazione si mette in pausa quando la tua disponibilità finisce; gli episodi usciti durante la pausa non vengono elaborati automaticamente, ma puoi sbloccarli a mano. Se la disattivi, un episodio già in preparazione viene comunque completato e usa la tua disponibilità.",
                "nl": "Begint met de volgende nieuwe aflevering. Elke aflevering gebruikt een deel van je bundel. De verwerking pauzeert zodra je bundel op is; afleveringen die tijdens de pauze uitkomen, worden niet automatisch verwerkt, maar je kunt ze met de hand ontgrendelen. Als je het uitzet, wordt een aflevering die al wordt voorbereid toch afgerond, en die gebruikt je bundel."]),
            ("ultra.auto.notInLibrary", [
                "en": "Add this podcast to your library to process new episodes automatically.",
                "de": "Füge diesen Podcast deiner Mediathek hinzu, um neue Folgen automatisch zu verarbeiten.",
                "es": "Añade este podcast a tu biblioteca para procesar automáticamente los episodios nuevos.",
                "fr": "Ajoutez ce podcast à votre bibliothèque pour traiter automatiquement les nouveaux épisodes.",
                "it": "Aggiungi questo podcast alla tua libreria per elaborare automaticamente i nuovi episodi.",
                "nl": "Voeg deze podcast toe aan je bibliotheek om nieuwe afleveringen automatisch te verwerken."]),
            ("ultra.auto.cannotProcess", [
                "en": "Ultra can't process this podcast.", "de": "Ultra kann diesen Podcast nicht verarbeiten.",
                "es": "Ultra no puede procesar este podcast.", "fr": "Ultra ne peut pas traiter ce podcast.",
                "it": "Ultra non può elaborare questo podcast.", "nl": "Ultra kan deze podcast niet verwerken."]),
            ("ultra.auto.limit", [
                "en": "You can set up to 100 podcasts to automatic.", "de": "Du kannst bis zu 100 Podcasts auf automatisch stellen.",
                "es": "Puedes poner hasta 100 podcasts en automático.", "fr": "Vous pouvez régler jusqu’à 100 podcasts en automatique.",
                "it": "Puoi impostare fino a 100 podcast su automatico.", "nl": "Je kunt maximaal 100 podcasts op automatisch zetten."]),
            ("ultra.auto.paused", [
                "en": "Paused: not enough allowance left. Renews on %@.", "de": "Pausiert: nicht genug Kontingent übrig. Erneuert sich am %@.",
                "es": "En pausa: no queda suficiente asignación. Se renueva el %@.", "fr": "En pause : quota restant insuffisant. Se renouvelle le %@.",
                "it": "In pausa: non resta abbastanza disponibilità. Si rinnova il %@.", "nl": "Gepauzeerd: te weinig over in je bundel. Wordt vernieuwd op %@."]),
            ("ultra.auto.a11y.busy", [
                "en": "Updating", "de": "Wird aktualisiert", "es": "Actualizando", "fr": "Mise à jour", "it": "Aggiornamento in corso",
                "nl": "Bezig met bijwerken"]),
            ("ultra.auto.a11y.unavailable", [
                "en": "Not available", "de": "Nicht verfügbar", "es": "No disponible", "fr": "Indisponible", "it": "Non disponibile",
                "nl": "Niet beschikbaar"]),
            ("ultra.page.inUpNext", [
                "en": "In Up Next", "de": "In „Als Nächstes“", "es": "En «A continuación»", "fr": "Dans « À suivre »",
                "it": "In «Prossimi»", "nl": "In de wachtrij"]),
            ("ultra.privacy.followed.label", [
                "en": "Podcasts you set to automatic", "de": "Podcasts, die du auf automatisch stellst", "es": "Podcasts que pones en automático",
                "fr": "Podcasts que vous réglez en automatique", "it": "Podcast che imposti su automatico", "nl": "Podcasts die je op automatisch zet"]),
            ("ultra.privacy.followed.detail", [
                "en": "The podcast's feed address, when you open the podcast or its settings with Ultra on, and when you turn automatic processing on or off for it. Ultra accounts only.",
                "de": "Die Feed-Adresse des Podcasts, wenn du mit eingeschaltetem Ultra den Podcast oder seine Einstellungen öffnest und wenn du die automatische Verarbeitung dafür ein- oder ausschaltest. Nur für Ultra-Accounts.",
                "es": "La dirección del feed del podcast, cuando, con Ultra activado, abres el podcast o sus ajustes y cuando activas o desactivas su procesamiento automático. Solo para cuentas de Ultra.",
                "fr": "L'adresse du flux du podcast, lorsque, avec Ultra activé, vous ouvrez le podcast ou ses réglages et lorsque vous activez ou désactivez son traitement automatique. Réservé aux comptes Ultra.",
                "it": "L'indirizzo del feed del podcast, quando, con Ultra attivo, apri il podcast o le sue impostazioni e quando attivi o disattivi la sua elaborazione automatica. Solo per gli account Ultra.",
                "nl": "Het feedadres van de podcast, wanneer je, met Ultra aan, de podcast of de instellingen ervan opent en wanneer je de automatische verwerking ervan aan- of uitzet. Alleen voor Ultra-accounts."]),
        ]
        for row in rows {
            for locale in ["en"] + Self.locales {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), row.texts[locale], "\(row.key) (\(locale))")
            }
        }
    }

    /// The auto chip: the three labels start with "Ultra" in every locale (the name is never translated), the state word
    /// is the language's own, and the hint is translated. The English is the app's own.
    func test_theAutoChipWords_startWithUltra_andAreInEveryLanguage() throws {
        let strings = try Self.catalog()
        let rows: [(key: String, texts: [String: String])] = [
            ("ultra.auto.chipOn", [
                "en": "Ultra: auto", "de": "Ultra: automatisch", "es": "Ultra: automático", "fr": "Ultra : automatique",
                "it": "Ultra: automatico", "nl": "Ultra: automatisch"]),
            ("ultra.auto.chipOff", [
                "en": "Ultra: off", "de": "Ultra: aus", "es": "Ultra: desactivado", "fr": "Ultra : désactivé",
                "it": "Ultra: disattivato", "nl": "Ultra: uit"]),
            ("ultra.auto.chipPaused", [
                "en": "Ultra: paused", "de": "Ultra: pausiert", "es": "Ultra: en pausa", "fr": "Ultra : en pause",
                "it": "Ultra: in pausa", "nl": "Ultra: gepauzeerd"]),
            ("ultra.auto.chipHint", [
                "en": "Automatic processing. Opens this podcast's settings.",
                "de": "Automatische Verarbeitung. Öffnet die Einstellungen dieses Podcasts.",
                "es": "Procesamiento automático. Abre los ajustes de este podcast.",
                "fr": "Traitement automatique. Ouvre les réglages de ce podcast.",
                "it": "Elaborazione automatica. Apre le impostazioni di questo podcast.",
                "nl": "Automatische verwerking. Opent de instellingen van deze podcast."]),
        ]
        for row in rows {
            for locale in ["en"] + Self.locales {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), row.texts[locale], "\(row.key) (\(locale))")
                if row.key != "ultra.auto.chipHint" {
                    XCTAssertTrue(Self.text(row.key, locale, in: strings)?.hasPrefix("Ultra") == true, "\(row.key) (\(locale)) starts with Ultra")
                }
            }
        }
        for key in ["ultra.auto.chipOn", "ultra.auto.chipOff", "ultra.auto.chipPaused", "ultra.auto.chipHint"] {
            let en = (((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringUnit"] as? [String: Any]
            XCTAssertNotEqual(en?["state"] as? String, "new", "\(key): the English unit is not 'new', so VoiceOver speaks the word")
        }
    }

    /// The English units of the spoken-value words are not state `new`, so English VoiceOver speaks the word, never the key
    /// (the defect `SettingStateAccessibility` fixed for On and Off).
    func test_theSpokenValueWords_haveEnglishUnitsThatAreNotNew() throws {
        let strings = try Self.catalog()
        for key in ["ultra.auto.a11y.busy", "ultra.auto.a11y.unavailable"] {
            let en = (((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringUnit"] as? [String: Any]
            XCTAssertFalse((en?["value"] as? String)?.isEmpty ?? true, "\(key): English value")
            XCTAssertNotEqual(en?["state"] as? String, "new", "\(key): the English unit is not 'new'")
        }
    }

    /// The product name is not translated: it is the same string in all six locales, and the pane that carries it is titled by it.
    func test_theProductName_isTheSameInEveryLanguage() throws {
        let strings = try Self.catalog()
        for locale in ["en"] + Self.locales {
            XCTAssertEqual(Self.text("ultra.name", locale, in: strings), "YourPods Ultra", "ultra.name (\(locale))")
        }
    }

    /// The Settings pane's words, in the web's English and each language's own allowance word and button convention.
    func test_theSettingsPaneWords_areInEveryLanguage() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.text("ultra.page.creditsHeading", "en", in: strings), "Ultra allowance")
        XCTAssertEqual(Self.text("ultra.page.refill", "en", in: strings), "Renews on %@")
        XCTAssertEqual(Self.text("ultra.settings.open", "en", in: strings), "Open Ultra")
        for locale in Self.locales {
            for key in ["ultra.page.creditsHeading", "ultra.page.refill", "ultra.settings.open"] {
                // Dutch buttons are the imperative stem, and the stem of "openen" is the English word.
                if key == "ultra.settings.open", locale == "nl" { continue }
                XCTAssertNotEqual(Self.text(key, locale, in: strings), Self.text(key, "en", in: strings), "\(key) (\(locale)) is translated")
            }
            XCTAssertTrue(try XCTUnwrap(Self.text("ultra.settings.open", locale, in: strings)).contains("Ultra"), "the name stays untranslated (\(locale))")
        }
    }
    // MARK: - The Ultra page's words

    /// The page's English: the web's (`page` and `beta`), except `firstUnlock`, which the
    /// hold-era wording left.
    private static let pageEnglish: [(key: String, english: String)] = [
        ("ultra.beta.mark", "Public Preview"),
        ("ultra.page.firstTitle", "Nothing unlocked yet"),
        ("ultra.page.firstUnlock", "Open any episode and tap Unlock to get its transcript, chapters, summary and best moments."),
        ("ultra.page.firstAuto", "To process a podcast's new episodes automatically, open the podcast, then its settings, and turn on \u{201C}Process new episodes automatically\u{201D}."),
        ("ultra.page.workingHeading", "Working now"),
        ("ultra.page.autoHeading", "Automatic"),
        ("ultra.page.autoUsed", "This period: %lld processed"),
        ("ultra.page.recentHeading", "Recently unlocked"),
        ("ultra.page.charged", "Processed"),
        ("ultra.page.cacheHit", "Already processed"),
        ("ultra.page.notCharged", "Not charged"),
        ("ultra.page.untitled", "Untitled episode"),
        ("ultra.beta.heading", "During the public preview"),
        ("ultra.beta.processedHeading", "Once processed"),
        ("ultra.beta.publicOnly", "Ultra works with public podcasts. Private and paid podcasts are not supported."),
        ("ultra.beta.english", "Ultra works with podcasts in English for now. More languages are coming soon."),
        ("ultra.beta.needsId", "An episode can't be processed if its podcast doesn't publish the details Ultra needs to identify it."),
        ("ultra.beta.inFeed", "An episode its podcast no longer lists, or one with no audio, can't be processed."),
        ("ultra.beta.optOut", "A publisher can ask us not to process a podcast."),
        ("ultra.beta.robots", "Episodes on sites that don't allow automated downloads can't be processed."),
        ("ultra.beta.hostRefused", "Some podcast servers refuse our downloads. We respect feed owners' restrictions."),
        ("ultra.beta.tooLong", "Very long episodes may have issues."),
        ("ultra.beta.notGuaranteed", "Processing usually takes minutes, but it isn't guaranteed during the public preview."),
        ("ultra.beta.nextEpisode", "Automatic processing starts with the next new episode."),
        ("ultra.beta.dynamicAds", "Dynamically inserted ads make timestamps less accurate. We don't serve the episode: the one you play is fetched by your device."),
        ("ultra.beta.sources", "You can change transcript and chapter sources for one podcast in its settings, or for all podcasts in Settings."),
        ("ultra.beta.offline", "Ultra needs a connection. It isn't available offline."),
    ]

    func test_theUltraPageWords_areTheWebsEnglish_andInEveryLanguage() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.pageEnglish.count, 27)
        for row in Self.pageEnglish {
            XCTAssertEqual(Self.text(row.key, "en", in: strings), row.english, row.key)
            let en = (((strings[row.key] as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringUnit"] as? [String: Any]
            XCTAssertNotEqual(en?["state"] as? String, "new", "\(row.key): the English unit is not 'new'")
            for locale in Self.locales {
                let value = try XCTUnwrap(Self.text(row.key, locale, in: strings), "\(row.key) (\(locale))")
                XCTAssertFalse(value.isEmpty, "\(row.key) (\(locale))")
                if !["ultra.beta.mark"].contains(row.key) {
                    XCTAssertNotEqual(value, row.english, "\(row.key) (\(locale)) is still the English")
                }
            }
        }
    }

    /// The first-use hints name the card's button and the switch by the words those controls carry in each language, or the
    /// listener would look for a control that is not there.
    func test_theFirstUseHints_nameTheCardsUnlockWordAndTheSwitchsLabel_inEveryLanguage() throws {
        let strings = try Self.catalog()
        for locale in ["en"] + Self.locales {
            let unlock = try XCTUnwrap(Self.text("ultra.card.unlock", locale, in: strings))
            let label = try XCTUnwrap(Self.text("ultra.auto.label", locale, in: strings))
            // Case-sensitive: the card's button is capitalised, and "sbloccare" is not "Sblocca".
            XCTAssertTrue(try XCTUnwrap(Self.text("ultra.page.firstUnlock", locale, in: strings)).contains(unlock),
                          "ultra.page.firstUnlock (\(locale)) names the button \(unlock)")
            // The Mac says click, with its own key (MacWordingGuardTests); it names the same button.
            XCTAssertTrue(try XCTUnwrap(Self.text("ultra.page.firstUnlock.mac", locale, in: strings)).contains(unlock),
                          "ultra.page.firstUnlock.mac (\(locale)) names the button \(unlock)")
            XCTAssertTrue(try XCTUnwrap(Self.text("ultra.page.firstAuto", locale, in: strings)).contains(label),
                          "ultra.page.firstAuto (\(locale)) names the switch \(label)")
        }
        // A planted sentence proves the check can fail.
        XCTAssertFalse("Apri un episodio e usa sbloccare".contains("Sblocca"))
    }

    func test_theMacFirstUnlockHint_saysClick_andNoLanguageSaysTap() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.text("ultra.page.firstUnlock.mac", "en", in: strings),
                       "Open any episode and click Unlock to get its transcript, chapters, summary and best moments.")
        for locale in Self.locales {
            let value = try XCTUnwrap(Self.text("ultra.page.firstUnlock.mac", locale, in: strings))
            XCTAssertNotEqual(value, Self.text("ultra.page.firstUnlock", locale, in: strings), "\(locale): the Mac arm has its own wording")
        }
    }

    func test_theAllowanceNote_hasNoFigure_andTheCountLineAWholeNumber() throws {
        let strings = try Self.catalog()
        XCTAssertNil(strings["ultra.page.creditsNote"], "the note with a per-episode figure is retired")
        for locale in ["en"] + Self.locales {
            let note = try XCTUnwrap(Self.text("ultra.page.note", locale, in: strings))
            XCTAssertFalse(note.contains("%"), "the note (\(locale)) takes no argument: \(note)")
            let used = try XCTUnwrap(Self.text("ultra.page.autoUsed", locale, in: strings))
            XCTAssertEqual(used.components(separatedBy: "%lld").count - 1, 1, "autoUsed (\(locale)): \(used)")
        }
    }

    func test_everyLimitBullet_isALongSentence_inEveryLanguage() throws {
        let strings = try Self.catalog()
        let bullets = ["publicOnly", "english", "needsId", "inFeed", "optOut", "robots", "hostRefused", "tooLong", "notGuaranteed",
                       "nextEpisode", "dynamicAds", "sources", "offline"].map { "ultra.beta.\($0)" }
            + ["ultra.caveat.times", "ultra.caveat.ai", "ultra.caveat.speakers"]
        for locale in ["en"] + Self.locales {
            for key in bullets {
                let value = try XCTUnwrap(Self.text(key, locale, in: strings), "\(key) (\(locale))")
                XCTAssertGreaterThan(value.count, 10, "\(key) (\(locale)): \(value)")
            }
        }
    }

    func test_thePreviewMark_isPublicPreview_neverBeta() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.text("ultra.beta.mark", "en", in: strings), "Public Preview")
    }

    // MARK: - The Ultra mark on rows

    func test_theMarkWords_areInEveryLanguage_andTheMarkIsUltraTick() throws {
        let strings = try Self.catalog()
        for locale in ["en"] + Self.locales {
            XCTAssertEqual(Self.text("ultra.mark.ready", locale, in: strings), "Ultra \u{2713}", "ultra.mark.ready (\(locale))")
        }
        XCTAssertEqual(Self.text("ultra.mark.readyLabel", "en", in: strings), "Unlocked with Ultra")
        XCTAssertEqual(Self.text("ultra.mark.workingLabel", "en", in: strings), "Ultra is working on this episode: %@")
        for key in ["ultra.mark.readyLabel", "ultra.mark.workingLabel"] {
            for locale in Self.locales {
                let value = try XCTUnwrap(Self.text(key, locale, in: strings), "\(key) (\(locale))")
                XCTAssertNotEqual(value, Self.text(key, "en", in: strings), "\(key) (\(locale)) is still the English")
                XCTAssertTrue(value.contains("Ultra"), "\(key) (\(locale)): the product name stays")
            }
        }
        XCTAssertEqual(Self.text("ultra.mark.working", "en", in: strings), "Ultra: %@")
        for locale in Self.locales {
            let pill = try XCTUnwrap(Self.text("ultra.mark.working", locale, in: strings), "ultra.mark.working (\(locale))")
            XCTAssertTrue(pill.hasPrefix("Ultra") && pill.contains("%@"), "the working pill starts with the product name and holds the stage word (\(locale)): \(pill)")
        }
        for locale in Self.locales {
            XCTAssertTrue(try XCTUnwrap(Self.text("ultra.mark.workingLabel", locale, in: strings)).contains("%@"), "the stage word has its place (\(locale))")
        }
    }

    // MARK: - The notice banner's words and the New mark

    /// The web's `notice` and `page.newMark`. `ultra.notice.pausedNoDate` is the app's own: the web always has a
    /// date; the app must not say "Renews on ." when the allowance read has none.
    private static let noticeEnglish: [(key: String, english: String)] = [
        ("ultra.notice.ready", "Ready: %@"),
        ("ultra.notice.open", "Open"),
        ("ultra.notice.openHint", "Opens the Ultra page."),
        ("ultra.notice.failed", "Couldn't process \u{201C}%1$@\u{201D}. %2$@ You were not charged."),
        ("ultra.notice.paused", "Automatic processing is paused: not enough allowance left. Renews on %@."),
        ("ultra.notice.pausedNoDate", "Automatic processing is paused: not enough allowance left."),
        ("ultra.page.newMark", "New"),
    ]

    func test_theNoticeWords_areTheWebsEnglish_andInEveryLanguage() throws {
        let strings = try Self.catalog()
        for row in Self.noticeEnglish {
            XCTAssertEqual(Self.text(row.key, "en", in: strings), row.english, row.key)
            let specifiers = row.english.components(separatedBy: "%").count - 1
            for locale in Self.locales {
                let value = try XCTUnwrap(Self.text(row.key, locale, in: strings), "\(row.key) (\(locale))")
                XCTAssertFalse(value.isEmpty, "\(row.key) (\(locale))")
                XCTAssertEqual(value.components(separatedBy: "%").count - 1, specifiers, "\(row.key) (\(locale)): the same arguments as the English: \(value)")
                // Dutch keeps the English "Open" (an imperative stem that is the same word).
                if !(row.key == "ultra.notice.open" && locale == "nl") {
                    XCTAssertNotEqual(value, row.english, "\(row.key) (\(locale)) is still the English")
                }
            }
        }
        for locale in Self.locales {
            let failed = try XCTUnwrap(Self.text("ultra.notice.failed", locale, in: strings))
            XCTAssertTrue(failed.contains("%1$@") && failed.contains("%2$@"), "the title and the reason keep their positions (\(locale)): \(failed)")
        }
    }

    /// The count line is a plural in every language, with the web's `{count} episodes are ready` in `other`.
    func test_theReadyManyNotice_isAPluralInEveryLanguage() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.pluralText("ultra.notice.readyMany", "one", "en", in: strings), "%lld episode is ready")
        XCTAssertEqual(Self.pluralText("ultra.notice.readyMany", "other", "en", in: strings), "%lld episodes are ready")
        for locale in Self.locales {
            for category in ["one", "other"] {
                let value = try XCTUnwrap(Self.pluralText("ultra.notice.readyMany", category, locale, in: strings), "\(category) (\(locale))")
                XCTAssertEqual(value.components(separatedBy: "%lld").count - 1, 1, "\(category) (\(locale)) carries the count: \(value)")
                XCTAssertNotEqual(value, Self.pluralText("ultra.notice.readyMany", category, "en", in: strings), "\(category) (\(locale)) is still the English")
            }
        }
        XCTAssertTrue(try XCTUnwrap(Self.pluralText("ultra.notice.readyMany", "other", "de", in: strings)).contains("Folgen"), "German says Folge")
    }

    /// The web writes "Episode" in the German heading and "te" in the French topics sentence; the glossary's
    /// vous and Folge win here. The French guard's regex does not contain "te", so this row is what pins vous for the map.
    func test_theMap_saysFolgeAndVous_whereTheWebDoesNot() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.text("ultra.map.heading", "de", in: strings), "Diese Folge")
        let other = try XCTUnwrap(Self.text("ultra.map.topicsSentence", "fr", in: strings))
        XCTAssertTrue(other.contains("vous donnent"), other)
        XCTAssertFalse(other.contains("te donnent"), other)
        let one = try XCTUnwrap(Self.pluralText("ultra.map.topicsSentence", "one", "fr", in: strings))
        XCTAssertTrue(one.contains("vous donne"), one)
        XCTAssertFalse(one.contains("te donne"), one)
    }

    /// The heading under an Up Next clip's section on its episode's page. The web writes "Ganze Episode"; the glossary says Folge.
    func test_theClipCardHeading_isTheWebsWords_exceptThatGermanSaysFolge() throws {
        let strings = try Self.catalog()
        let expected = ["en": "Full episode", "de": "Ganze Folge", "es": "Episodio completo", "fr": "Épisode complet",
                        "it": "Episodio completo", "nl": "Volledige aflevering"]
        for (locale, words) in expected.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(Self.text("ultra.clipCard.fullEpisode", locale, in: strings), words, "ultra.clipCard.fullEpisode (\(locale))")
        }
    }

    // MARK: - The allowance gauge's words

    /// The seven gauge strings: the web's words where the web has them, in the app's register.
    private static let gaugeWords: [(key: String, texts: [String: String])] = [
        ("ultra.page.leftPercent", [
            "en": "%lld%% left",
            "de": "%lld%% übrig",
            "es": "Restante: %lld%%",
            "fr": "Il reste %lld%%",
            "it": "Rimanente: %lld%%",
            "nl": "%lld%% over"]),
        ("ultra.gauge.month", [
            "en": "Monthly · %lld%% left",
            "de": "Monatlich · %lld%% übrig",
            "es": "Mensual · restante %lld%%",
            "fr": "Mensuel · il reste %lld%%",
            "it": "Mensile · rimanente %lld%%",
            "nl": "Maandelijks · %lld%% over"]),
        ("ultra.gauge.a11y", [
            "en": "Ultra allowance: %lld%% of this month's left",
            "de": "Ultra-Kontingent: %lld%% für diesen Monat übrig",
            "es": "Asignación Ultra: queda el %lld%% de este mes",
            "fr": "Quota Ultra : il reste %lld%% pour ce mois-ci",
            "it": "Disponibilità Ultra: rimane il %lld%% di questo mese",
            "nl": "Ultra-bundel: %lld%% van deze maand over"]),
        ("ultra.gauge.openHint", [
            "en": "Opens Ultra.",
            "de": "Öffnet Ultra.",
            "es": "Abre Ultra.",
            "fr": "Ouvre Ultra.",
            "it": "Apre Ultra.",
            "nl": "Opent Ultra."]),
        ("ultra.page.note", [
            "en": "A longer episode uses more, and one that has already been processed uses less. Unused allowance doesn't carry over.",
            "de": "Eine längere Folge verbraucht mehr, eine bereits verarbeitete weniger. Nicht genutztes Kontingent wird nicht übernommen.",
            "es": "Un episodio más largo usa más, y uno que ya se ha procesado usa menos. La asignación sin usar no pasa al mes siguiente.",
            "fr": "Un épisode plus long utilise davantage de quota, et un épisode déjà traité en utilise moins. Le quota non utilisé n’est pas reporté.",
            "it": "Un episodio più lungo usa più disponibilità, uno già elaborato ne usa meno. La disponibilità non usata non passa al mese successivo.",
            "nl": "Een langere aflevering gebruikt meer, en een aflevering die al is verwerkt gebruikt minder. Wat je van je bundel niet gebruikt, gaat niet mee naar de volgende maand."]),
        ("ultra.settings.gauge", [
            "en": "Show allowance gauge",
            "de": "Kontingentanzeige einblenden",
            "es": "Mostrar el indicador de asignación",
            "fr": "Afficher la jauge du quota",
            "it": "Mostra l’indicatore della disponibilità",
            "nl": "Bundelmeter tonen"]),
        ("ultra.settings.gaugeHint", [
            "en": "A small gauge shows how much of this month's allowance is left: in the sidebar on a Mac or iPad, in the mini player on an iPhone, and on Home.",
            "de": "Eine kleine Anzeige zeigt, wie viel von deinem Kontingent in diesem Monat noch übrig ist: in der Seitenleiste auf dem Mac oder iPad, im Mini-Player auf dem iPhone und unter Start.",
            "es": "Un pequeño indicador muestra cuánta asignación te queda este mes: en la barra lateral en un Mac o iPad, en el minirreproductor en un iPhone y en Inicio.",
            "fr": "Une petite jauge indique ce qu’il reste de votre quota ce mois-ci : dans la barre latérale sur un Mac ou un iPad, dans le mini-lecteur sur un iPhone, et sur l’Accueil.",
            "it": "Un piccolo indicatore mostra quanta disponibilità ti resta questo mese: nella barra laterale su Mac o iPad, nel mini player su iPhone e nella Home.",
            "nl": "Een kleine meter laat zien hoeveel van je bundel deze maand nog over is: in de zijbalk op een Mac of iPad, in de minispeler op een iPhone en op Start."]),
    ]

    /// The web's words where the web has them, in the app's register.
    func test_theGaugeWords_areTheWebsWords_inTheAppsRegister_inEveryLanguage() throws {
        let strings = try Self.catalog()
        XCTAssertEqual(Self.gaugeWords.count, 7)
        for row in Self.gaugeWords {
            for locale in ["en"] + Self.locales {
                XCTAssertEqual(Self.text(row.key, locale, in: strings), row.texts[locale], "\(row.key) (\(locale))")
            }
        }
    }

    /// The three percentage strings take one whole number and one literal percent sign in every language, never a `%@` figure.
    func test_thePercentKeys_takeOneWholeNumberAndALiteralPercent_inEveryLanguage() throws {
        let strings = try Self.catalog()
        for key in ["ultra.page.leftPercent", "ultra.gauge.month", "ultra.gauge.a11y"] {
            for locale in ["en"] + Self.locales {
                let value = try XCTUnwrap(Self.text(key, locale, in: strings), "\(key) (\(locale))")
                XCTAssertEqual(value.components(separatedBy: "%lld").count - 1, 1, "\(key) (\(locale)): \(value)")
                XCTAssertEqual(value.components(separatedBy: "%%").count - 1, 1, "\(key) (\(locale)): \(value)")
                XCTAssertFalse(value.contains("%@"), "\(key) (\(locale)): a percentage is a whole number")
            }
        }
    }
}
