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

    // MARK: DHT bootstrap and transfer flags

    private func args(_ options: TorrentEngineOptions = TorrentEngineOptions(), ipv6: String? = nil) -> [String] {
        Aria2Daemon.arguments(port: 1, secret: "s", options: options, ipv6DHTAddress: ipv6)
    }

    private var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Macget", isDirectory: true)
    }

    func test_dhtBootstrapsFromAKnownRouter() {
        XCTAssertTrue(args(TorrentEngineOptions(dhtEnabled: true)).contains("--dht-entry-point=router.bittorrent.com:6881"))
        XCTAssertFalse(args(TorrentEngineOptions(dhtEnabled: false)).contains { $0.hasPrefix("--dht-entry-point") })
    }

    func test_ipv6DHTEntryPointOnlyWithIPv6DHT() {
        XCTAssertTrue(args(TorrentEngineOptions(dhtEnabled: true), ipv6: "2001:db8::1")
            .contains("--dht-entry-point6=router.bittorrent.com:6881"))
        XCTAssertFalse(args(TorrentEngineOptions(dhtEnabled: true), ipv6: nil)
            .contains { $0.hasPrefix("--dht-entry-point6") })
    }

    /// The routing table survives restarts, so DHT doesn't cold-start each launch.
    func test_dhtRoutingTablePersistsUnderApplicationSupport() {
        let a = args(TorrentEngineOptions(dhtEnabled: true), ipv6: "2001:db8::1")
        XCTAssertTrue(a.contains("--dht-file-path=\(supportDir.appendingPathComponent("dht.dat").path)"))
        XCTAssertTrue(a.contains("--dht-file-path6=\(supportDir.appendingPathComponent("dht6.dat").path)"))
        XCTAssertFalse(args(TorrentEngineOptions(dhtEnabled: true), ipv6: nil).contains { $0.hasPrefix("--dht-file-path6") })
    }

    func test_webSeedAndTrackerTuning() {
        let a = args()
        for flag in ["--max-connection-per-server=16", "--split=16", "--min-split-size=1M",
                     "--bt-tracker-connect-timeout=10", "--bt-tracker-timeout=15"] {
            XCTAssertTrue(a.contains(flag), "missing \(flag)")
        }
        XCTAssertFalse(a.contains("--bt-tracker-timeout=30"))
    }

    /// MacGet identifies as itself; no impersonating another client.
    func test_noPeerIDOrAgentImpersonation() {
        let a = args()
        XCTAssertFalse(a.contains { $0.hasPrefix("--peer-id-prefix") || $0.hasPrefix("--peer-agent") || $0.hasPrefix("--user-agent") })
    }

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

    func test_privateTorrentsStillGetNoTrackers() {
        XCTAssertNil(TorrentTrackers.option(isPrivate: true, enabled: true))
    }

    // MARK: Port mapping wiring

    func test_autoPortMappingFlowsFromSettingsAndIsOffForBareOptions() {
        XCTAssertTrue(AppSettings().torrentOptions.autoPortMapping)
        XCTAssertFalse(AppSettings(torrentAutoPortMapping: false).torrentOptions.autoPortMapping)
        XCTAssertFalse(TorrentEngineOptions().autoPortMapping, "bare options (tests) must not touch the router")
    }

    /// Once the router forwards one port, aria2 must listen on exactly that one.
    func test_mappedPortIsPassedAsOneConcretePort() {
        var options = TorrentEngineOptions(listenPort: 6881, dhtEnabled: true)
        options.mappedListenPort = 6883
        let a = args(options)
        XCTAssertTrue(a.contains("--listen-port=6883"))
        XCTAssertTrue(a.contains("--dht-listen-port=6883"))
        options.mappedListenPort = nil
        XCTAssertTrue(args(options).contains("--listen-port=6881-6890"))
    }

    func test_mappedPortIsLaunchOnly() {
        var options = TorrentEngineOptions()
        options.mappedListenPort = 6883
        XCTAssertEqual(options.mutableGlobalOptions, TorrentEngineOptions().mutableGlobalOptions)
    }

    func test_picksFirstLocallyFreePortInTheRange() {
        XCTAssertEqual(Aria2Daemon.firstFreePort(from: 6881, isFree: { $0 > 6882 }), 6883)
        XCTAssertNil(Aria2Daemon.firstFreePort(from: 6881, isFree: { _ in false }))
    }

    func test_portStatusRidesOnTorrentSnapshots() {
        var snap = DownloadSnapshot(id: UUID(), status: .downloading, bytesDownloaded: 0, totalBytes: nil,
                                    speedBytesPerSec: 0, etaSeconds: nil)
        XCTAssertNil(snap.torrentPortStatus)
        snap.torrentPortStatus = .closedNoMapping
        XCTAssertEqual(snap.torrentPortStatus, .closedNoMapping)
    }
}
