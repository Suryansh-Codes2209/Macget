import XCTest
@testable import Macget

/// Torrent connectivity: bonding opt-in, DHT bootstrap, tracker list, flags.
final class TorrentNetworkingTests: XCTestCase {
    private let wifi = NetworkLink(id: "en0", displayName: "Wi-Fi", kind: .wifi, addresses: ["192.168.0.5"], isDefaultRoute: true)
    private let tether = NetworkLink(id: "en7", displayName: "iPhone USB", kind: .tethered, addresses: ["172.20.10.2"], isDefaultRoute: false)

    // MARK: Bonding is opt-in for torrents

    func test_torrentsDoNotBondByDefaultEvenWithBondingOn() {
        var settings = AppSettings()
        settings.bonding = BondingSettings(enabled: true)
        XCTAssertFalse(settings.bondTorrents)
        XCTAssertEqual(DownloadEngine.torrentBondingAddresses(links: [wifi, tether], settings: settings), [])
    }

    func test_torrentsBondWhenTheFlagIsOn() {
        var settings = AppSettings()
        settings.bonding = BondingSettings(enabled: true)
        settings.bondTorrents = true
        XCTAssertEqual(DownloadEngine.torrentBondingAddresses(links: [wifi, tether], settings: settings),
                       ["192.168.0.5", "172.20.10.2"])
    }

    func test_settingsWithoutBondTorrentsKeyDecodeAsOff() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(decoded.bondTorrents)
    }
}
