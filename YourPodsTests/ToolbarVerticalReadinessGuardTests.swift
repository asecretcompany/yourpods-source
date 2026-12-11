import XCTest

/// An explicit iOS-reachable migration inventory, separate from the VoiceOver name guard.
/// This deliberately does not ban title-only buttons, system EditButton, Mac text or older-OS fallbacks.
final class ToolbarVerticalReadinessGuardTests: XCTestCase {
    func test_reachableSheetActions_useSemanticToolbarButtons() throws {
        let sites: [(String, [String])] = [
            ("ContentView.swift", [".close", ".close"]), ("Components/AddEditNoteSheet.swift", [".cancel", ".confirm"]),
            ("Components/ChapterListSheet.swift", [".close"]), ("Components/PodcastSettingsSheet.swift", [".confirm"]),
            ("Components/ProNudgeRow.swift", [".close"]), ("Components/SleepTimerSheet.swift", [".close"]),
            ("Components/TranscriptListSheet.swift", [".close"]), ("EpisodeDetailSheet.swift", [".close"]),
            ("Home/QuickActionsSection.swift", [".close"]), ("Import/ImportSourceView.swift", [".close", ".action"]),
            ("Import/ImportAttentionView.swift", [".close", ".cancel", ".confirm"]), ("ManageGroupsView.swift", [".close", ".cancel", ".confirm"]),
            ("PodcastSearchView.swift", [".close"]), ("ProfileSelectionView.swift", ["isOnboarding ? .confirm : .close"]),
            ("QueueView.swift", [".close"]), ("PodcastDetailView.swift", [".action"]),
            ("SharedPodcastPreviewSheet.swift", [".close"]),
            ("SharedEpisodePreviewSheet.swift", [".close"]), ("SyncConflictSheet.swift", [".close"]),
            ("SyncUnlock/SyncUnlockSheet.swift", [".cancel"]), ("SyncSetup/YourPodsAccountForm.swift", [".close"]),
            ("SyncSetup/SyncSetupView.swift", [".action", ".cancel"]), ("LibraryView.swift", [".action", ".cancel", ".cancel"])
        ]
        for (file, expected) in sites {
            let source = try read(file)
            let actual = Self.actionInvocations(source).map {
                String($0.components(separatedBy: "semantic:").last!.dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            XCTAssertEqual(actual, expected, "\(file): expected named semantic actions at the inventoried iOS sites")
        }
    }

    func test_helper_keepsDismissalCancellationAndConfirmationDistinct() throws {
        let source = try read("Components/AdaptiveToolbarButton.swift")
        for required in ["#if os(iOS)", "if #available(iOS 26", "case .close:", "Button(role: .close, action: action)",
                         "case .confirm:", "Button(role: .confirm, action: action)", "case .cancel:",
                         "Label(title, systemImage: systemImage)", "Button(title, role:"] {
            XCTAssertTrue(source.contains(required), "Missing adaptive semantic contract: \(required)")
        }
        for forbidden in ["dismiss()", "safeSave", "guardedSave", "confirmationDialog", ".disabled("] {
            XCTAssertFalse(source.contains(forbidden), "The caller must own effects/validation: \(forbidden)")
        }
    }

    func test_confirmation_keepsActionSpecificTitleForOverflow() throws {
        XCTAssertTrue(Self.hasNamedConfirmation(try read("Components/AdaptiveToolbarButton.swift")),
                      "A confirmation must keep Save/Add's localized title, including in overflow")
    }

    func test_confirmationDetector_acceptsNamedLabel_andRejectsGenericRole() {
        XCTAssertTrue(Self.hasNamedConfirmation("""
            case .confirm:
                Button(role: .confirm, action: action) {
                    Label(title, systemImage: systemImage)
                }
            """))
        XCTAssertFalse(Self.hasNamedConfirmation("""
            case .confirm:
                Button(role: .confirm, action: action)
                    .accessibilityLabel(Text(title))
            """), "An accessibility-only title does not supply an overflow title")
    }

    private static func hasNamedConfirmation(_ source: String) -> Bool {
        let normalized = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.contains("case .confirm: Button(role: .confirm, action: action) { Label(title, systemImage: systemImage)")
    }

    func test_crowdedBars_prioritizeCoreActions_andPlayerHasOverflowTitles() throws {
        XCTAssertTrue(try read("LibraryView.swift").contains(".prioritizeToolbarAction()"))
        XCTAssertTrue(try read("PodcastDetailView.swift").contains(".prioritizeToolbarAction()"))
        let helper = try read("Components/AdaptiveToolbarButton.swift")
        XCTAssertTrue(helper.contains("if #available(iOS 27, *)"))
        XCTAssertTrue(helper.contains("self.visibilityPriority(primary ? .high : .low)"))
        XCTAssertTrue(helper.contains("Button(title, role: semantic == .cancel ? .cancel : nil, action: action)"),
                      "The older-iOS and Mac fallback must remain text")
        let player = try read("PlayerView.swift")
        XCTAssertTrue(player.contains("Label(LocalizedStringResource(\"a11y.player.close\""))
        XCTAssertTrue(player.contains("Label(LocalizedStringResource(\"player.queue.open\""))
        XCTAssertTrue(try read("QueueView.swift").contains("EditButton()"), "Keep the system editing control")
    }

    func test_inventoryScanner_distinguishesLiveActionsFromCommentsStringsAndHorizontalControls() {
        let source = #"""
        // AdaptiveToolbarButton("Fake", systemImage: "xmark", semantic: .close) {}
        let example = "AdaptiveToolbarButton("
        Button("Done") { dismiss() }
        EditButton()
        Text("YourPods")
        AdaptiveToolbarButton(LocalizedStringResource("common.done", defaultValue: "Done"),
                              systemImage: "xmark", semantic: .close) { dismiss() }
        """#
        let actions = Self.actionInvocations(source)
        XCTAssertEqual(actions.count, 1)
        XCTAssertTrue(actions.first?.contains("semantic: .close") == true)
        XCTAssertTrue(actions.first?.contains("LocalizedStringResource") == true)
    }

    func test_migratedActions_preserveValidationAndExistingEffects() throws {
        let note = try read("Components/AddEditNoteSheet.swift")
        XCTAssertTrue(note.contains("if saveNote()"))
        XCTAssertTrue(note.contains("showSaveFailedAlert = true"))
        XCTAssertTrue(note.contains(".disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !canSaveDraft)"))
        let groups = try read("ManageGroupsView.swift")
        XCTAssertTrue(groups.contains("semantic: .cancel) { onCancel() }"))
        XCTAssertTrue(groups.contains("semantic: .confirm) { onSave() }"))
        XCTAssertTrue(groups.contains(".disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)"))
        let profile = try read("ProfileSelectionView.swift")
        XCTAssertTrue(profile.contains("semantic: isOnboarding ? .confirm : .close"))
        // Onboarding with no profile yet still cannot be dismissed; a running Ultra move locks it too.
        XCTAssertTrue(profile.contains(".disabled((isOnboarding && profiles.isEmpty) || isMoving)"))
        XCTAssertTrue(try read("SyncSetup/SyncSetupView.swift").contains("semantic: .cancel) { Task { await flow.notNow() } }"))
        XCTAssertTrue(try read("Components/PodcastSettingsSheet.swift").contains("modelContext.guardedSave(storeURL: YourPodsApp.modelStoreURL())"))
        XCTAssertTrue(try read("Import/ImportAttentionView.swift").contains(".disabled(username.isEmpty || password.isEmpty || isAdding)"))
    }

    private static func actionInvocations(_ source: String) -> [String] {
        let code = SourceScanning.masked(source)
        let original = Array(source)
        return SourceScanning.indices(of: "AdaptiveToolbarButton(", in: code).compactMap { start in
            let open = start + "AdaptiveToolbarButton".count
            guard let end = SourceScanning.matching(code, open: open) else { return nil }
            return String(original[start...end])
        }
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("YourPods/YourPods/Views/" + path)
        return String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
    }
}
