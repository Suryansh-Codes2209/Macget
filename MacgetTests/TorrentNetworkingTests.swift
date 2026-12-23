import XCTest
@testable import Macget

/// Torrent connectivity: tracker list and port mapping.
final class TorrentNetworkingTests: XCTestCase {
    // MARK: Tracker list

    /// A thin list starves peer discovery on poorly-seeded torrents. Keep a
    /// solid set across UDP and HTTP(S), so a network that blocks UDP still
    /// reaches some.
    func test_bundledTrackerListIsSubstantialAndMixed() {
        let list = TorrentTrackers.bundled
        XCTAssertGreaterThanOrEqual(list.count, 18)
        XCTAssertLessThanOrEqual(list.count, 30)
        XCTAssertTrue(list.contains { $0.hasPrefix("udp://") })
        XCTAssertTrue(list.contains { $0.hasPrefix("http://") || $0.hasPrefix("https://") })
        XCTAssertTrue(list.contains("udp://tracker.opentrackr.org:1337/announce"))
    }

    // MARK: Port mapping wiring

    func test_autoPortMappingFlowsFromSettingsAndIsOffForBareOptions() {
        XCTAssertTrue(AppSettings().torrentOptions.autoPortMapping)
        XCTAssertFalse(AppSettings(torrentAutoPortMapping: false).torrentOptions.autoPortMapping)
        XCTAssertFalse(TorrentEngineOptions().autoPortMapping, "bare options (tests) must not touch the router")
    }

    func test_portStatusRidesOnTorrentSnapshots() {
        var snap = DownloadSnapshot(id: UUID(), status: .downloading, bytesDownloaded: 0, totalBytes: nil,
                                    speedBytesPerSec: 0, etaSeconds: nil)
        XCTAssertNil(snap.torrentPortStatus)
        snap.torrentPortStatus = .closedNoMapping
        XCTAssertEqual(snap.torrentPortStatus, .closedNoMapping)
    }
}
