import XCTest
@testable import YourPods

/// The Sync Profile Name is the only user-typed string that ever becomes a
/// server *partition key*, and two of the endpoints keyed on it are
/// DELETE-then-INSERT full replaces (`/groups/sync`,
/// `/groups/assignments/sync`). That combination is why a name is not merely
/// cosmetic: a name that does not survive the round trip does not misfile the
/// push, it destroys whichever partition the mangled name lands on.
///
/// `&`, `=`, `+`, `?` and `#` are the five characters that end or re-key a
/// query parameter rather than travel inside one. `Work & Home` reaches a
/// handler reading `r.URL.Query().Get("profileName")` as `Work ` — and a name
/// beginning with `&` reaches it as `""`, which `db.CanonicalProfileName`
/// collapses to the default `yourpodspro` partition. Either way this device's
/// next groups push wipes somebody else's folders.
///
/// This is the entry-side half of the fix (the wire-side half is
/// `ProfileNameQueryEncodingTests`). Both are required and neither is
/// sufficient: encoding stops names that already exist from cross-partitioning,
/// validation stops new ones being created at all — including on a server build
/// whose own decoding differs.
final class SyncProfileNameSanitizationTests: XCTestCase {

    // MARK: - Which characters are rejected

    /// One row per hazardous character, each naming the specific damage.
    /// Table-driven because the five differ only by the literal.
    func test_rejectsEveryCharacterThatEndsOrReKeysAQueryParameter() {
        let cases: [(name: String, offender: Character, why: String)] = [
            ("Work & Home", "&",
             "'&' starts the next query parameter — the server reads 'Work ' and the rest is discarded"),
            ("a=b", "=",
             "'=' re-keys the parameter — everything after it becomes part of the value the server splits on"),
            ("rock+pop", "+",
             "'+' decodes to a space in a query string, so 'rock+pop' and 'rock pop' become the same partition"),
            ("what?now", "?",
             "'?' is the query delimiter and a repeat of it is parsed inconsistently across stacks"),
            ("team#2", "#",
             "'#' starts the fragment — everything after it never leaves the client at all"),
        ]

        for testCase in cases {
            XCTAssertEqual(
                SyncProfileNameRule.offendingCharacters(in: testCase.name),
                [testCase.offender],
                "'\(testCase.name)' must be rejected: \(testCase.why)"
            )
            XCTAssertNotNil(
                SyncProfileNameRule.rejectionMessage(for: testCase.name),
                "'\(testCase.name)' must produce a message the user can read — silently accepting it is the data-loss path"
            )
        }
    }

    /// The reported set is what the message shows the user, so it must list
    /// every offender once, in the order the rule declares them — not the order
    /// they happen to appear in the name.
    func test_reportsEveryOffendingCharacterOnce_inRuleOrder() {
        XCTAssertEqual(
            SyncProfileNameRule.offendingCharacters(in: "#a?b+c=d&e&f"),
            ["&", "=", "+", "?", "#"],
            "all five must be reported, de-duplicated, in the rule's declared order"
        )
    }

    // MARK: - Which names are accepted

    /// The names real users and the shipped defaults actually have must keep
    /// working. A validator that rejects `yourpodssync` locks everyone out of
    /// their own profile, which is a worse bug than the one it fixes.
    func test_acceptsTheNamesThatAlreadyShip() {
        for name in [
            "yourpodssync",      // the shipped default
            "yourpodspro",       // the Pro-branded alias
            "my-fork",           // a hand-typed fork
            "Work Home",         // a space is safe — it percent-encodes to %20
            "família",           // non-ASCII is safe for the same reason
            "team_2.0~beta",     // the unreserved punctuation set
            "",                  // empty is handled upstream (defaults to yourpodssync)
        ] {
            XCTAssertEqual(
                SyncProfileNameRule.offendingCharacters(in: name), [],
                "'\(name)' is a legitimate profile name and must not be rejected"
            )
            XCTAssertNil(
                SyncProfileNameRule.rejectionMessage(for: name),
                "'\(name)' must produce no error message"
            )
        }
    }

    // MARK: - The message

    /// The message is `String`, assigned to a `String?` state and rendered with
    /// `Text(someString)` — so a raw literal would render English in all five
    /// languages, exactly the raw-literal shape `PlaybackAndAccountErrorCopyGuardTests`
    /// exists to stop. Pin it to the catalog key.
    func test_theRejectionMessageComesFromTheCatalog() throws {
        let parsed = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        let strings = LocalizationCatalogFixture.strings(in: parsed)
        let entry = try XCTUnwrap(
            strings["profile.syncName.invalidCharacters"] as? [String: Any],
            "'profile.syncName.invalidCharacters' is not in the catalog — the rejection renders English everywhere"
        )
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        let english = ((localizations["en"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String

        // What this equality proves: the sentence in the catalog and the
        // sentence the rule returns have not drifted apart.
        //
        // What it does NOT prove, despite how it reads: that the call site
        // spells the key correctly. `String(localized:defaultValue:)` returns
        // the `defaultValue` when the lookup misses, and the `defaultValue` at
        // the call site is byte-identical to the catalog English — so a typo'd
        // key resolves to the same string this compares against and stays
        // green in every language while every non-English user reads English.
        // Verified by planting `invalidCharactres`: all six tests here passed.
        // `test_theRejectionMessageNamesTheKeyThisFilePins` is the assertion
        // that catches it.
        XCTAssertEqual(
            SyncProfileNameRule.rejectionMessage(for: "Work & Home"), english,
            "the rule's sentence and the catalog's English have drifted apart — one of the two was edited alone"
        )

        for language in ["de", "es", "fr", "it", "nl"] {
            let value = ((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            XCTAssertFalse(
                (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "'profile.syncName.invalidCharacters' has no \(language) translation"
            )
        }
    }

    /// The key at the call site must be the key this file pins.
    ///
    /// This has to be read off the source, not resolved at runtime: every
    /// runtime comparison available here compares English to English. The
    /// resolved value on a miss is the `defaultValue`, the `defaultValue` is
    /// the catalog English, and a `Bundle.main` lookup with a sentinel would
    /// only prove the *catalog* still holds the key — never that the rule asks
    /// for it. A typo is a source fact, so the source is what is scanned.
    func test_theRejectionMessageNamesTheKeyThisFilePins() throws {
        let body = try Self.codeOnlyBody(
            of: "static func rejectionMessage(for name: String) -> String?",
            in: "YourPods/YourPods/Views/ProfileSelectionView.swift"
        )

        XCTAssertTrue(
            body.contains(#"localized: "profile.syncName.invalidCharacters""#),
            """
            rejectionMessage() does not ask for 'profile.syncName.invalidCharacters'. \
            A misspelled key compiles, falls back to its English defaultValue, and looks \
            correct in every assertion in this file — while de/es/fr/it/nl all render \
            English. Body scanned:
            \(body)
            """
        )
    }

    // MARK: - The call site
    //
    // Everything above tests the rule. Nothing above notices if the edit sheet
    // stops asking it — delete the check from `saveChanges()` and all four keep
    // passing while every malformed name saves again. This is the liveness pin.

    /// `saveChanges()` must consult the rule and bail *before* it reaches
    /// `commitSave()`, which is the call that writes the new partition key.
    func test_theEditSheetConsultsTheRule_beforeCommittingASave() throws {
        let body = try Self.codeOnlyBody(
            of: "private func saveChanges()",
            in: "YourPods/YourPods/Views/ProfileSelectionView.swift"
        )

        let consultation = try XCTUnwrap(
            body.range(of: "SyncProfileNameRule.rejectionMessage("),
            """
            saveChanges() never asks SyncProfileNameRule anything. The rule can be \
            perfect and every malformed name still saves. Body scanned:
            \(body)
            """
        )
        let commit = try XCTUnwrap(
            body.range(of: "commitSave()"),
            "saveChanges() no longer calls commitSave() — this scan is anchored to the wrong function"
        )
        XCTAssertTrue(
            consultation.lowerBound < commit.lowerBound,
            "the rejection is consulted after the save has already been committed, which is the same as not consulting it"
        )
        // Deliberately NOT `body[consultation.upperBound...].contains("return")`:
        // the fork branch below has a `return` of its own, so that scan passes
        // with this one deleted. Only the slice between the consultation and the
        // first thing the accepted path writes says whether the rejection stops
        // anything.
        let firstWrite = try XCTUnwrap(
            body.range(of: "pendingProProfileName = newName"),
            "saveChanges() no longer records the pending rename — re-anchor this scan on whatever it writes first"
        )
        let guardBody = firstWrite.lowerBound > consultation.upperBound
            ? String(body[consultation.upperBound..<firstWrite.lowerBound])
            : ""
        XCTAssertTrue(
            guardBody.contains("return"),
            """
            the rejection is read but never acted on — saveChanges() must return \
            before the rename is recorded. Between the check and that write:
            \(guardBody)
            """
        )
    }

    /// …and it must gate **only** the name, which means only a name the user is
    /// actually introducing.
    ///
    /// `commitSave()` writes the profile name, the server URL, the username and
    /// the Keychain password. A rejection that runs before the rename check
    /// therefore blocks all four for anyone whose *existing* name contains one
    /// of the five characters — and `team#2` is such a name that has always
    /// worked on the wire, because `#` was already percent-encoded to `%23`
    /// (`ProfileNameQueryEncodingTests.unaffectedNames` pins that). That user
    /// opens Edit Profile to change their password and can no longer save
    /// anything, with an error about a field they did not touch.
    func test_theRuleGatesOnlyNamesTheUserIsIntroducing() throws {
        let body = try Self.codeOnlyBody(
            of: "private func saveChanges()",
            in: "YourPods/YourPods/Views/ProfileSelectionView.swift"
        )

        let renameStep = try XCTUnwrap(
            body.range(of: "if newName != profile.proProfileName"),
            "saveChanges() no longer contains the rename check this rule is scoped to — re-anchor this scan"
        )
        let consultation = try XCTUnwrap(
            body.range(of: "SyncProfileNameRule.rejectionMessage("),
            "saveChanges() never asks SyncProfileNameRule anything"
        )

        XCTAssertTrue(
            renameStep.lowerBound < consultation.lowerBound,
            """
            the rule is consulted before saveChanges() knows whether the name changed, \
            so an ALREADY-STORED malformed name blocks every save on this sheet — \
            password, server URL and username included. Scope it to the rename. Body scanned:
            \(body)
            """
        )
    }

    // MARK: - Helpers

    /// The body of `signature`'s function, comment lines removed.
    ///
    /// Comment-stripped because this file's own explanatory prose names
    /// `SyncProfileNameRule` several times; a scan of the raw source would be
    /// satisfied by a doc comment describing a check that had been deleted.
    /// That exact failure shipped in `QueueViewLayoutTests`.
    static func codeOnlyBody(of signature: String, in relativePath: String) throws -> String {
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent(relativePath)
        let source = try String(contentsOf: url, encoding: .utf8)
        let code = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")

        let start = try XCTUnwrap(
            code.range(of: signature),
            "'\(signature)' is not in \(relativePath) — the scan is anchored to a function that no longer exists"
        )
        let rest = code[start.upperBound...]
        // Functions here are indented one level, so the next "\n    }" closes
        // this one.
        guard let end = rest.range(of: "\n    }") else { return String(rest) }
        return String(rest[..<end.lowerBound])
    }
}
