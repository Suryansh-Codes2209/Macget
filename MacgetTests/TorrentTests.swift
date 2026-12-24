import XCTest
@testable import Macget

// MARK: - Magnet parsing

final class MagnetLinkTests: XCTestCase {

    func test_parsesHexInfoHashWithNameAndTrackers() throws {
        let magnet = "magnet:?xt=urn:btih:c9e15763f722f23e98a29decdfae341b98d53056"
            + "&dn=ubuntu-24.04-desktop-amd64.iso"
            + "&tr=https%3A%2F%2Ftorrent.ubuntu.com%2Fannounce"
            + "&tr=udp%3A%2F%2Ftracker.example%3A1337"
        let link = try XCTUnwrap(MagnetLink.parse(magnet))

        XCTAssertEqual(link.infoHash, "c9e15763f722f23e98a29decdfae341b98d53056")
        XCTAssertEqual(link.displayName, "ubuntu-24.04-desktop-amd64.iso")
        XCTAssertEqual(link.trackers.count, 2)
    }

    func test_infoHashIsLowercased() throws {
        let link = try XCTUnwrap(MagnetLink.parse("magnet:?xt=urn:btih:C9E15763F722F23E98A29DECDFAE341B98D53056"))
        XCTAssertEqual(link.infoHash, "c9e15763f722f23e98a29decdfae341b98d53056")
    }

    /// Base32 info hashes are legal and still appear in the wild; rejecting them
    /// would silently fail on real magnets.
    func test_decodesBase32InfoHash() throws {
        // Base32 of the same 20 bytes as the hex case above.
        let link = try XCTUnwrap(MagnetLink.parse("magnet:?xt=urn:btih:ZHQVOY7XELZD5GFCTXWN7LRUDOMNKMCW"))
        XCTAssertEqual(link.infoHash.count, 40)
        XCTAssertEqual(link.infoHash, "c9e15763f722f23e98a29decdfae341b98d53056")
    }

    func test_plusSignsInNameBecomeSpaces() throws {
        let link = try XCTUnwrap(MagnetLink.parse("magnet:?xt=urn:btih:c9e15763f722f23e98a29decdfae341b98d53056&dn=Some+Long+Name"))
        XCTAssertEqual(link.displayName, "Some Long Name")
    }

    func test_parsesExactLength() throws {
        let link = try XCTUnwrap(MagnetLink.parse("magnet:?xt=urn:btih:c9e15763f722f23e98a29decdfae341b98d53056&xl=6203355136"))
        XCTAssertEqual(link.exactLength, 6_203_355_136)
    }

    /// A magnet with no `dn` still needs something to show in the queue.
    func test_provisionalNameFallsBackToHashPrefix() throws {
        let link = try XCTUnwrap(MagnetLink.parse("magnet:?xt=urn:btih:c9e15763f722f23e98a29decdfae341b98d53056"))
        XCTAssertEqual(link.provisionalName, "Torrent c9e15763")
    }

    func test_rejectsNonMagnetScheme() {
        XCTAssertNil(MagnetLink.parse("https://example.com/file.torrent"))
    }

    func test_rejectsMagnetWithoutInfoHash() {
        XCTAssertNil(MagnetLink.parse("magnet:?dn=no+hash+here"))
    }

    /// Other `xt` namespaces (ed2k, sha1) aren't BitTorrent info hashes.
    func test_ignoresNonBitTorrentExactTopics() {
        XCTAssertNil(MagnetLink.parse("magnet:?xt=urn:ed2k:31d6cfe0d16ae931b73c59d7e0c089c0"))
    }

    func test_rejectsWrongLengthHash() {
        XCTAssertNil(MagnetLink.parse("magnet:?xt=urn:btih:abcdef"))
    }

    func test_rejectsNonHexHashOfCorrectLength() {
        XCTAssertNil(MagnetLink.parse("magnet:?xt=urn:btih:zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"))
    }
}

// MARK: - Settings

final class TorrentSettingsTests: XCTestCase {

    func test_torrentsAreOffByDefault() {
        // Enabling torrents starts uploading and opens a listening port; that has
        // to be a deliberate choice.
        XCTAssertFalse(AppSettings().torrentsEnabled)
    }

    func test_defaultSeedingIsRatioOneOrOneHour() {
        let s = AppSettings()
        XCTAssertEqual(s.torrentSeedRatio, 1.0)
        XCTAssertEqual(s.torrentSeedMinutes, 60)
    }

    func test_clampsSeedRatio() {
        XCTAssertEqual(AppSettings(torrentSeedRatio: -5).torrentSeedRatio, 0)
        XCTAssertEqual(AppSettings(torrentSeedRatio: 999).torrentSeedRatio, 10)
    }

    func test_clampsSeedTimeToOneWeek() {
        XCTAssertEqual(AppSettings(torrentSeedMinutes: -1).torrentSeedMinutes, 0)
        XCTAssertEqual(AppSettings(torrentSeedMinutes: 999_999).torrentSeedMinutes, 10_080)
    }

    /// Ports below 1024 need root to bind, so they'd fail at launch.
    func test_rejectsPrivilegedAndOutOfRangePorts() {
        XCTAssertEqual(AppSettings(torrentListenPort: 80).torrentListenPort, 6881)
        XCTAssertEqual(AppSettings(torrentListenPort: 70000).torrentListenPort, 6881)
        XCTAssertEqual(AppSettings(torrentListenPort: 51413).torrentListenPort, 51413)
    }

    func test_nonPositiveUploadLimitMeansUnlimited() {
        XCTAssertNil(AppSettings(torrentMaxUploadBytesPerSec: 0).torrentMaxUploadBytesPerSec)
        XCTAssertNil(AppSettings(torrentMaxUploadBytesPerSec: -1).torrentMaxUploadBytesPerSec)
        XCTAssertEqual(AppSettings(torrentMaxUploadBytesPerSec: 1024).torrentMaxUploadBytesPerSec, 1024)
    }

    /// A settings.json written before torrents existed must still load, and must
    /// not silently switch torrents on.
    func test_decodesSettingsWrittenBeforeTorrentsExisted() throws {
        let json = #"{"defaultThreadCount":8,"maxConcurrentDownloads":3}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertFalse(settings.torrentsEnabled)
        XCTAssertEqual(settings.torrentSeedRatio, 1.0)
        XCTAssertEqual(settings.torrentListenPort, 6881)
    }

    func test_globalSpeedLimitReachesTorrentOptions() {
        let settings = AppSettings(globalSpeedLimitBytesPerSec: 2_000_000)
        XCTAssertEqual(settings.torrentOptions.maxDownloadBytesPerSec, 2_000_000)
    }
}

// MARK: - Model round-tripping

final class TorrentDownloadModelTests: XCTestCase {

    func test_torrentKindRoundTrips() throws {
        let download = Download(
            url: URL(string: "magnet:?xt=urn:btih:c9e15763f722f23e98a29decdfae341b98d53056")!,
            destinationFolder: URL(fileURLWithPath: "/tmp"),
            filename: "ubuntu.iso",
            kind: .torrent,
            torrentInfoHash: "c9e15763f722f23e98a29decdfae341b98d53056",
            torrentFiles: [TorrentFileEntry(index: 1, path: "/tmp/a.iso", length: 100, selected: true)],
            uploadedBytes: 512
        )
        let decoded = try JSONDecoder().decode(Download.self, from: JSONEncoder().encode(download))

        XCTAssertEqual(decoded.kind, .torrent)
        XCTAssertEqual(decoded.torrentInfoHash, download.torrentInfoHash)
        XCTAssertEqual(decoded.torrentFiles?.count, 1)
        XCTAssertEqual(decoded.uploadedBytes, 512)
    }

    /// A queue.json from before torrents existed must still decode — otherwise
    /// the whole queue is dropped on upgrade.
    func test_decodesQueueEntryWithoutTorrentFields() throws {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "url": "https://example.com/a.zip",
          "destinationFolder": "file:///tmp/",
          "filename": "a.zip",
          "status": "queued",
          "threadCount": 8,
          "supportsRange": true,
          "chunks": [],
          "createdAt": 700000000
        }
        """
        let decoded = try JSONDecoder().decode(Download.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.kind, .httpFile)
        XCTAssertNil(decoded.torrentInfoHash)
        XCTAssertNil(decoded.torrentFiles)
    }

    func test_snapshotRatioUsesUploadedOverDownloaded() {
        let snapshot = DownloadSnapshot(
            id: UUID(),
            status: .downloading,
            bytesDownloaded: 1000,
            totalBytes: 2000,
            speedBytesPerSec: 0,
            etaSeconds: nil,
            uploadedBytes: 500
        )
        XCTAssertEqual(try XCTUnwrap(snapshot.ratio), 0.5, accuracy: 0.0001)
    }

    func test_snapshotRatioIsNilWithoutTorrentData() {
        let snapshot = DownloadSnapshot(
            id: UUID(),
            status: .downloading,
            bytesDownloaded: 1000,
            totalBytes: 2000,
            speedBytesPerSec: 0,
            etaSeconds: nil
        )
        XCTAssertNil(snapshot.ratio)
    }

    func test_torrentFileEntryDisplayNameIsLastComponent() {
        let entry = TorrentFileEntry(index: 1, path: "/downloads/season/ep01.mkv", length: 1, selected: true)
        XCTAssertEqual(entry.displayName, "ep01.mkv")
    }

    // MARK: ETA

    func test_etaFromRemainingBytesAndSpeed() {
        let eta = try? XCTUnwrap(TorrentJob.eta(total: 1_000_000, done: 500_000, speed: 100_000))
        XCTAssertEqual(eta ?? 0, 5.0, accuracy: 0.001)
    }

    /// Below 1 KB/s the estimate is noise — same threshold SpeedMeter uses.
    func test_etaIsNilAtTrickleSpeeds() {
        XCTAssertNil(TorrentJob.eta(total: 1_000_000, done: 0, speed: 500))
    }

    func test_etaIsNilWhenSizeUnknownOrComplete() {
        XCTAssertNil(TorrentJob.eta(total: 0, done: 0, speed: 100_000))
        XCTAssertNil(TorrentJob.eta(total: 1000, done: 1000, speed: 100_000))
    }
}
