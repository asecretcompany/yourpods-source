import XCTest

/// OS27 publication cannot execute on the approved OS26 simulator. These guards
/// cover the actual merge boundary, with mutations proving the scan catches drift.
final class NowPlayingEntityIdentifierWiringGuardTests: XCTestCase {
    private let key = "MPNowPlayingInfoPropertyAppEntityIdentifiers"
    private let call = "NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for:identityItem)"
    private let availability = "if#available(iOS27,macOS27,*)"
    private let platform = "#ifos(iOS)||os(macOS)"

    private func compact(_ source: String) -> String {
        String(SourceScanning.masked(source).filter { !$0.isWhitespace })
    }

    private func body(_ declaration: String, in source: String) -> String? {
        let chars = Array(compact(source))
        guard let start = SourceScanning.indices(of: declaration, in: chars).first,
              let open = chars[(start + declaration.count)...].firstIndex(of: "{"),
              let close = SourceScanning.matching(chars, open: open) else { return nil }
        return String(chars[(open + 1)..<close])
    }

    private func violations(_ source: String) -> [String] {
        guard let merge = body("privatefuncupdateNowPlayingInfo(foritem:QueueItem)", in: source) else {
            return ["metadata declaration missing"]
        }
        var errors: [String] = []
        let live = "varinfo=MPNowPlayingInfoCenter.default().nowPlayingInfo??[:]"
        // Audit 02.7 routed every write through `publishNowPlayingInfo`; the patterns moved with it, the assertions did not.
        let publication = "publishNowPlayingInfo(info)"
        if !merge.hasPrefix("nowPlayingLoadToken&+=1") { errors.append("existing artwork token must advance") }
        if !merge.contains(live) { errors.append("metadata must merge into live dictionary") }
        guard let available = body(availability, in: merge) else {
            return errors + ["OS27 availability-contained identifier merge missing"]
        }
        let update = compact(identitySnapshot) + "letidentifiers=\(call)ifidentifiers.isEmpty{info.removeValue(forKey:\(key))}else{info[\(key)]=identifiers}"
        if available != update { errors.append("typed default conversion and empty-result key removal required") }
        let contained = platform + availability + "{" + update + "}#endif"
        if !merge.contains(contained) { errors.append("OS27 merge must be contained in iOS/macOS platform arm") }
        guard let updateRange = merge.range(of: contained), let publishRange = merge.range(of: publication),
              let timingRange = merge.range(of: "info[MPMediaItemPropertyPlaybackDuration]=currentDuration") else {
            return errors + ["identifier update/timing/publication order missing"]
        }
        if updateRange.lowerBound < timingRange.upperBound || updateRange.upperBound > publishRange.lowerBound {
            errors.append("identifier merge must follow timing and precede first publication")
        }
        if let firstReturn = merge.range(of: "return"), updateRange.upperBound > firstReturn.lowerBound {
            errors.append("identifier merge must precede cached-artwork returns")
        }
        for declaration in ["privatefuncupdateNowPlayingProgress()", "privatefuncupdateNowPlayingPlaybackState()", "privatefuncapplyNowPlayingArtwork("] {
            guard let scoped = body(declaration, in: source) else { errors.append("preserving declaration missing: \(declaration)"); continue }
            if scoped.contains(key) || scoped.contains("NowPlayingEntityIdentifiers") {
                errors.append("progress/state/artwork must preserve identifiers without rebuilding")
            }
            if !scoped.contains("MPNowPlayingInfoCenter.default().nowPlayingInfo") || scoped.contains("??[:]") && !declaration.contains("Artwork") {
                errors.append("existing live merge required: \(declaration)")
            }
        }
        guard let clear = body("privatefuncclearNowPlayingInfo()", in: source),
              clear.contains("publishNowPlayingInfo(nil)"),
              !clear.contains(key), !clear.contains("NowPlayingEntityIdentifiers") else {
            return errors + ["clear must keep existing whole-dictionary clear"]
        }
        return errors
    }

    func test_productionMerge_publishesAndRetiresBeforePublicationAndArtworkReturns() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Audio/AudioManager.swift"), encoding: .utf8)
        XCTAssertEqual(violations(source), [])
    }

    private var identitySnapshot: String {
        """
        var identityItem = item
        if let current = currentItem, current.id == item.id, current.podcastUrl == item.podcastUrl {
            identityItem.isPrivateFeed = current.isPrivateFeed
            identityItem.authHeaders = current.authHeaders
        } else {
            identityItem.isPrivateFeed = nil
        }
        """
    }

    private var update: String {
        """
        #if os(iOS) || os(macOS)
        if #available(iOS 27, macOS 27, *) {
            \(identitySnapshot)
            let identifiers = NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: identityItem)
            if identifiers.isEmpty { info.removeValue(forKey: MPNowPlayingInfoPropertyAppEntityIdentifiers) }
            else { info[MPNowPlayingInfoPropertyAppEntityIdentifiers] = identifiers }
        }
        #endif
        """
    }

    private func fixture(update: String, after: String = "", progress: String = "") -> String {
        """
        private func updateNowPlayingInfo(for item: QueueItem) {
            nowPlayingLoadToken &+= 1
            var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            info[MPMediaItemPropertyPlaybackDuration] = currentDuration
            \(update)
            publishNowPlayingInfo(info)
            if currentArtworkItemId == item.id { return }
            \(after)
        }
        private func updateNowPlayingProgress() {
            guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
            \(progress)
        }
        private func updateNowPlayingPlaybackState() {
            guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        }
        private func applyNowPlayingArtwork(_ image: PlatformImage) {
            var live = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        }
        private func clearNowPlayingInfo() { publishNowPlayingInfo(nil) }
        """
    }

    func test_controls_rejectMissingAvailabilityRemovalTypedConversionOrLiveMerge() {
        let valid = fixture(update: update)
        XCTAssertEqual(violations(valid), [])
        for fragment in ["if #available(iOS 27, macOS 27, *)", "#if os(iOS) || os(macOS)",
                         "info.removeValue(forKey: MPNowPlayingInfoPropertyAppEntityIdentifiers)",
                         "NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: identityItem)",
                         "var identityItem = item", "current.id == item.id", "current.podcastUrl == item.podcastUrl",
                         "identityItem.isPrivateFeed = current.isPrivateFeed", "identityItem.authHeaders = current.authHeaders",
                         "identityItem.isPrivateFeed = nil",
                         "MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]",
                         "publishNowPlayingInfo(nil)"] {
            XCTAssertFalse(violations(valid.replacingOccurrences(of: fragment, with: "removed")).isEmpty, fragment)
        }
        let staleSnapshot = update.replacingOccurrences(of: "for: identityItem", with: "for: item")
        XCTAssertFalse(violations(fixture(update: staleSnapshot)).isEmpty)
        let rawStrings = update.replacingOccurrences(of: "NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: identityItem)", with: "[item.id, item.podcastUrl]")
        XCTAssertFalse(violations(fixture(update: rawStrings)).isEmpty)
    }

    func test_controls_rejectLateUpdateOrProgressRebuild() {
        XCTAssertFalse(violations(fixture(update: "", after: update)).isEmpty)
        let afterPublish = fixture(update: "").replacingOccurrences(
            of: "if currentArtworkItemId == item.id", with: update + "\nif currentArtworkItemId == item.id")
        XCTAssertFalse(violations(afterPublish).isEmpty)
        XCTAssertFalse(violations(fixture(update: update, progress: update)).isEmpty)
    }

    func test_controls_ignoreCommentsStringsImportsAndUnrelatedDeclarations() {
        let missing = fixture(update: "")
        let bait = "\n// " + update.replacingOccurrences(of: "\n", with: "\n// ")
            + "\nlet bait = " + String(reflecting: update)
            + "\nimport NowPlayingEntityIdentifiers\nfunc unrelated() {\n" + update + "\n}"
        XCTAssertFalse(violations(missing + bait).isEmpty)
    }
}
