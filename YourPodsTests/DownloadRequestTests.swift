// YourPodsTests/DownloadRequestTests.swift
import XCTest
import SwiftUI
import SwiftData
@testable import YourPods

/// One request builder for every download path.
@MainActor
final class DownloadRequestTests: XCTestCase {

    private func container() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func test_makeFromEpisode_takesPerPodcastP3_overTheGlobalDefault() throws {
        let container = try container()
        let podcast = Podcast(url: "https://f.example/feed", title: "F")
        var settings = PodcastSettings()
        settings.privacyMode = false
        podcast.settings = settings
        container.mainContext.insert(podcast)
        let episode = Episode(guid: "f1", title: "F1", episodeDescription: nil, audioUrl: "https://f.example/1.mp3",
                              pubDate: nil, imageUrl: nil, durationSeconds: nil, podcast: podcast)
        container.mainContext.insert(episode)

        let request = try XCTUnwrap(DownloadRequest.make(episode: episode, p3Default: true))

        XCTAssertEqual(request.guid, "f1")
        XCTAssertEqual(request.audioUrl, "https://f.example/1.mp3")
        XCTAssertEqual(request.podcastUrl, "https://f.example/feed")
        XCTAssertFalse(request.privacyMode, "the show's own P3 setting beats the global default")
        XCTAssertNil(request.authHeaders, "a show that doesn't require auth sends no header")
        XCTAssertEqual(request.record.title, "F1")
        XCTAssertEqual(request.record.podcastTitle, "F")
    }

    func test_makeFromEpisode_explicitOverride_beatsTheShowAndTheGlobalDefault() throws {
        let container = try container()
        let podcast = Podcast(url: "https://f.example/feed", title: "F")
        var settings = PodcastSettings()
        settings.privacyMode = false
        podcast.settings = settings
        container.mainContext.insert(podcast)
        let episode = Episode(guid: "f3", title: "F3", episodeDescription: nil, audioUrl: "https://f.example/3.mp3",
                              pubDate: nil, imageUrl: nil, durationSeconds: nil, podcast: podcast)
        container.mainContext.insert(episode)

        // The Episode sheet's three levels: snapshot override, then the show, then the global setting.
        let table: [(override: Bool?, p3Default: Bool, expected: Bool)] = [
            (true, false, true), (false, true, false), (nil, true, false), (nil, false, false),
        ]
        for row in table {
            let request = try XCTUnwrap(DownloadRequest.make(episode: episode, p3Default: row.p3Default,
                                                            privacyOverride: row.override))
            XCTAssertEqual(request.privacyMode, row.expected, "override \(String(describing: row.override)), default \(row.p3Default)")
            XCTAssertEqual(request.record.privacyMode, row.expected)
        }
    }

    func test_makeFromEpisode_ofAShowWithNoSettingsOfItsOwn_usesTheGlobalDefault() throws {
        let container = try container()
        let podcast = Podcast(url: "https://f.example/feed", title: "F")
        container.mainContext.insert(podcast)
        let episode = Episode(guid: "f4", title: "F4", episodeDescription: nil, audioUrl: "https://f.example/4.mp3",
                              pubDate: nil, imageUrl: nil, durationSeconds: nil, podcast: podcast)
        container.mainContext.insert(episode)

        XCTAssertEqual(DownloadRequest.make(episode: episode, p3Default: true)?.privacyMode, true)
        XCTAssertEqual(DownloadRequest.make(episode: episode, p3Default: false)?.privacyMode, false)
    }

    func test_makeFromEpisode_withoutAudio_isNil() throws {
        let container = try container()
        let episode = Episode(guid: "f2", title: "F2", episodeDescription: nil, audioUrl: nil,
                              pubDate: nil, imageUrl: nil, durationSeconds: nil, podcast: nil)
        container.mainContext.insert(episode)

        XCTAssertNil(DownloadRequest.make(episode: episode, p3Default: false))
    }

    func test_initFromQueueItem_carriesHeadersFeedAndAnOverridingP3() {
        var item = DownloadRecordFixtures.queueItem("q1", title: "Q", podcastUrl: "https://q.example/feed")
        item.authHeaders = ["Authorization": "Basic eA=="]

        let plain = DownloadRequest(queueItem: item)
        XCTAssertEqual(plain.authHeaders, ["Authorization": "Basic eA=="])
        XCTAssertEqual(plain.podcastUrl, "https://q.example/feed")
        XCTAssertEqual(plain.audioUrl, "https://e.example/q1.mp3")
        XCTAssertFalse(plain.privacyMode)

        let withP3 = DownloadRequest(queueItem: item, privacyMode: true)
        XCTAssertTrue(withP3.privacyMode)
        XCTAssertTrue(withP3.record.privacyMode)
    }

    func test_memberwiseInit_stampsItsPrivacyModeOntoTheRecord() {
        let record = DownloadRecordFixtures.record("m1")
        XCTAssertFalse(record.privacyMode)

        let request = DownloadRequest(guid: "m1", audioUrl: "https://e.example/m1.mp3", authHeaders: nil,
                                      privacyMode: true, podcastUrl: "https://e.example/feed", record: record)

        XCTAssertTrue(request.record.privacyMode, "the transfer and its record must agree, or a restart strips differently")
    }

    func test_theDefaultRequestDownloadAction_startsTheDownloadAndRecordsIt() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        let gate = DownloadTestGate()
        manager.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }
        var item = DownloadRecordFixtures.queueItem("act1", title: "Via the action")
        item.authHeaders = ["Authorization": "fixture"]

        EnvironmentValues().requestDownload(DownloadRequest(queueItem: item), using: manager)

        XCTAssertEqual(manager.record(for: "act1")?.title, "Via the action")
        XCTAssertNotNil(manager.activeDownloads["act1"])
        await gate.open()
        await manager.waitForRecordWrites()
        await manager.waitForSettledOperations()
    }
}
