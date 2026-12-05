import Foundation
@testable import Macget

/// Builds a `DownloadRowItem` with sensible defaults, so presentation tests
/// state only the fields they are about.
func makeRow(
    _ filename: String = "file.zip",
    id: UUID = UUID(),
    url: String? = nil,
    status: DownloadStatus = .downloading,
    kind: DownloadKind = .httpFile,
    total: Int64? = 1_000_000,
    done: Int64 = 0,
    speed: Double = 0,
    eta: TimeInterval? = nil,
    error: String? = nil,
    createdAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
    threads: Int = 8,
    phase: MediaPhase? = nil,
    uploadSpeed: Double = 0,
    uploaded: Int64? = nil,
    isSeeding: Bool = false,
    torrentFiles: [TorrentFileEntry]? = nil,
    links: [LinkStat] = []
) -> DownloadRowItem {
    DownloadRowItem(
        id: id,
        filename: filename,
        url: URL(string: url ?? "https://example.com/\(filename)")!,
        destinationURL: URL(fileURLWithPath: "/tmp/\(filename)"),
        status: status,
        totalBytes: total,
        bytesDownloaded: done,
        speedBytesPerSec: speed,
        etaSeconds: eta,
        error: error,
        createdAt: createdAt,
        threadCount: threads,
        supportsRange: true,
        priority: .normal,
        phase: phase,
        kind: kind,
        uploadSpeedBytesPerSec: uploadSpeed,
        uploadedBytes: uploaded,
        seeders: nil,
        peers: nil,
        isSeeding: isSeeding,
        torrentFiles: torrentFiles,
        links: links
    )
}
