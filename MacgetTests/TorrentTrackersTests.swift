import XCTest
@testable import Macget

final class TorrentTrackersTests: XCTestCase {

    func test_bundledListIsWellFormed() {
        XCTAssertFalse(TorrentTrackers.bundled.isEmpty)
        for tracker in TorrentTrackers.bundled {
            XCTAssertNotNil(URL(string: tracker), "\(tracker) is not a URL")
            XCTAssertTrue(
                tracker.hasPrefix("udp://") || tracker.hasPrefix("http://") || tracker.hasPrefix("https://"),
                "\(tracker) uses a scheme no tracker speaks"
            )
            XCTAssertTrue(tracker.contains("/announce"), "\(tracker) is not an announce URL")
        }
        XCTAssertEqual(Set(TorrentTrackers.bundled).count, TorrentTrackers.bundled.count, "duplicates waste announces")
    }

    func test_addPublicTrackersFlowsFromSettingsToEngineOptions() {
        XCTAssertTrue(AppSettings().torrentOptions.addPublicTrackers)
        XCTAssertFalse(AppSettings(torrentAddPublicTrackers: false).torrentOptions.addPublicTrackers)
    }
}
