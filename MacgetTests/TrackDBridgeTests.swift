import XCTest
import SwiftUI
@testable import Macget

/// The bridge maps the engine-reliability fields (port status, waiting-to-retry,
/// bondTorrents) onto what the Stage & Shelf views render.
@MainActor
final class TrackDBridgeTests: XCTestCase {

    private final class Host: SettingsHost {
        var settings = AppSettings()
        var onSettingsChanged: ((AppSettings) -> Void)?
        let torrentSetup = TorrentSetupModel()
        func updateSettings(_ newSettings: AppSettings) { settings = newSettings }
    }

    func test_bondTorrentsToggle_readsAndWritesTheSetting() throws {
        let host = Host()
        let vm = SettingsViewModel(host: host, initial: host.settings)
        let binding = try XCTUnwrap(TrackDBridge.bondTorrentsBinding(vm))
        XCTAssertFalse(binding.wrappedValue, "torrents must not bond by default")
        binding.wrappedValue = true
        XCTAssertTrue(host.settings.bondTorrents)
        XCTAssertTrue(binding.wrappedValue)
    }

    func test_portNote_followsTheSnapshotPortStatus() {
        var row = makeRow("t", kind: .torrent)
        XCTAssertEqual(TrackDBridge.portNote(for: row), .unknown, "no status yet")
        row.torrentPortStatus = .open
        XCTAssertEqual(TrackDBridge.portNote(for: row), .open)
        row.torrentPortStatus = .closedNoMapping
        XCTAssertEqual(TrackDBridge.portNote(for: row), .closed)
        row.torrentPortStatus = .unknown
        XCTAssertEqual(TrackDBridge.portNote(for: row), .unknown)
    }

    func test_portNote_isUnknownForNonTorrents() {
        var row = makeRow("h", kind: .httpFile)
        row.torrentPortStatus = .closedNoMapping
        XCTAssertEqual(TrackDBridge.portNote(for: row), .unknown)
    }

    func test_waitingText_readsTheEnginesWaitingMessages() {
        XCTAssertEqual(TrackDBridge.waitingText(for: makeRow("a", status: .paused, error: "Waiting for network…")),
                       "Waiting for network…")
        XCTAssertEqual(TrackDBridge.waitingText(for: makeRow("a", status: .paused, error: "Waiting to retry — no data received.")),
                       "Waiting to retry — no data received.")
        XCTAssertNil(TrackDBridge.waitingText(for: makeRow("a", status: .failed, error: "Waiting for network…")))
        XCTAssertNil(TrackDBridge.waitingText(for: makeRow("a", status: .paused, error: "403")))
    }
}
