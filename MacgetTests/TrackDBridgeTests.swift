import XCTest
@testable import Macget

/// Track D's fields are not on this branch, so the bridge falls back and the
/// Settings toggle for bonding torrents stays hidden.
@MainActor
final class TrackDBridgeTests: XCTestCase {

    private final class Host: SettingsHost {
        var settings = AppSettings()
        var onSettingsChanged: ((AppSettings) -> Void)?
        let torrentSetup = TorrentSetupModel()
        func updateSettings(_ newSettings: AppSettings) { settings = newSettings }
    }

    func test_bondTorrentsToggle_isHiddenWithoutTheSetting() {
        let host = Host()
        let vm = SettingsViewModel(host: host, initial: host.settings)
        XCTAssertNil(TrackDBridge.bondTorrentsBinding(vm))
    }

    func test_portNote_isUnknownWithoutTrackD() {
        XCTAssertEqual(TrackDBridge.portNote(for: makeRow("t", kind: .torrent)), .unknown)
    }

    func test_waitingText_readsTheEnginesWaitingMessage() {
        XCTAssertEqual(TrackDBridge.waitingText(for: makeRow("a", status: .paused, error: "Waiting for network…")),
                       "Waiting for network…")
        XCTAssertNil(TrackDBridge.waitingText(for: makeRow("a", status: .failed, error: "Waiting for network…")))
        XCTAssertNil(TrackDBridge.waitingText(for: makeRow("a", status: .paused, error: "403")))
    }
}
