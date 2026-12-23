import Foundation

/// Lightweight progress sample emitted to the UI every ~250ms during downloads.
struct DownloadSnapshot: Sendable, Equatable {
    let id: UUID
    let status: DownloadStatus
    let bytesDownloaded: Int64
    let totalBytes: Int64?
    let speedBytesPerSec: Double
    let etaSeconds: TimeInterval?
    /// Media (yt-dlp) lifecycle phase; `nil` for normal HTTP downloads.
    var phase: MediaPhase? = nil
    /// Torrent-only live stats; `nil` for every other kind.
    var uploadSpeedBytesPerSec: Double? = nil
    var uploadedBytes: Int64? = nil
    var seeders: Int? = nil
    var peers: Int? = nil
    /// True once a torrent has finished downloading and is only seeding.
    var isSeeding: Bool = false
    /// Torrent-only: whether the listen port is reachable from outside the
    /// router. `.closedNoMapping` means fewer peers can connect in.
    var torrentPortStatus: TorrentPortStatus? = nil
    /// Per-link breakdown when more than one network link is carrying this
    /// download; empty otherwise. Live only, never persisted.
    var links: [LinkStat] = []

    /// Share ratio, or nil when nothing has been downloaded yet.
    var ratio: Double? {
        guard let uploadedBytes, bytesDownloaded > 0 else { return nil }
        return Double(uploadedBytes) / Double(bytesDownloaded)
    }
}
