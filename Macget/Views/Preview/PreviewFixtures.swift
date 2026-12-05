#if DEBUG
import Foundation

/// The mockup's sample downloads: three running, three queued, eight finished
/// or stopped. Used by the SwiftUI previews and by the `-MacgetDemoData YES`
/// launch argument, which fills the window without touching the real queue.
enum PreviewFixtures {

    static let wifi = LinkStat(linkID: "en0", displayName: "Wi-Fi", kind: .wifi,
                               speedBytesPerSec: 14_000_000, bytesThisSession: 2_600_000_000,
                               activeConnections: 5, status: .active, isEstimate: false)
    static let iphone = LinkStat(linkID: "en7", displayName: "iPhone USB", kind: .tethered,
                                 speedBytesPerSec: 10_100_000, bytesThisSession: 1_270_000_000,
                                 activeConnections: 3, status: .active, isEstimate: false)

    // Stable IDs so the demo inspection can find the hero.
    static let heroID = UUID(uuidString: "5E1D0000-0000-4000-8000-000000000001")!

    static func active(now: Date = Date()) -> [DownloadRowItem] {
        [
            row("ubuntu-26.04-desktop-arm64.iso", id: heroID, host: "releases.ubuntu.com",
                status: .downloading, total: 6_246_000_000, fraction: 0.62, speed: 24_100_000,
                threads: 8, created: now - 600, links: [wifi, iphone]),
            row("keynote-talk-4k.mp4", host: "vimeo.com", kind: .media, status: .downloading,
                total: 1_434_000_000, fraction: 0.21, speed: 9_300_000, threads: 1, created: now - 420,
                phase: .merging),
            row("blender-5.2-macos-arm64.dmg", host: "download.blender.org", status: .downloading,
                total: 412_000_000, fraction: 0.88, speed: 9_200_000, threads: 12, created: now - 300),
        ]
    }

    static func queued(now: Date = Date()) -> [DownloadRowItem] {
        [
            row("imagenet-val.tar.zst", host: "image-net.org", status: .queued, total: 12_000_000_000,
                fraction: 0, created: now - 200),
            row("sintel-4k.torrent", host: "webtorrent.io", kind: .torrent, status: .queued,
                total: 4_300_000_000, fraction: 0, created: now - 150),
            row("podcast-ep-213.mp3", host: "feeds.example.fm", status: .queued, total: 91_000_000,
                fraction: 0, created: now - 100),
        ]
    }

    static func library(now: Date = Date(), calendar: Calendar = .current) -> [DownloadRowItem] {
        let today = calendar.startOfDay(for: now)
        func at(_ dayOffset: Int, _ h: Int, _ m: Int) -> Date {
            calendar.date(byAdding: DateComponents(day: -dayOffset, hour: h, minute: m), to: today)!
        }
        // On the demo, "today" rows must not land in the future.
        func todayAt(_ h: Int, _ m: Int) -> Date { min(at(0, h, m), now - Double(3600 * (15 - min(h, 14)))) }
        return [
            row("xcode-26.4.xip", host: "developer.apple.com", status: .completed, total: 7_100_000_000,
                fraction: 1, created: todayAt(14, 2)),
            row("moby-dick.epub", host: "gutenberg.org", status: .completed, total: 1_200_000,
                fraction: 1, created: todayAt(13, 40)),
            row("broken-mirror.zip", host: "mirror.example.net", status: .failed, total: nil, fraction: 0,
                created: todayAt(12, 58), error: "403 from mirror.example.net"),
            row("design-system-assets.zip", host: "figma.com", status: .completed, total: 340_000_000,
                fraction: 1, created: todayAt(11, 15)),
            row("big-buck-bunny-1080p.mkv", host: "peach.blender.org", status: .completed,
                total: 2_600_000_000, fraction: 1, created: at(1, 21, 30)),
            row("debian-13-netinst", host: "cdimage.debian.org", kind: .torrent, status: .downloading,
                total: 658_000_000, fraction: 1, created: at(1, 19, 5), uploadSpeed: 310_000,
                uploaded: 921_000_000, isSeeding: true),
            row("llama-weights-part3.tar", host: "huggingface.co", status: .paused, total: 18_000_000_000,
                fraction: 0.41, created: at(1, 16, 40)),
            row("pride-and-prejudice.epub", host: "standardebooks.org", status: .completed, total: 900_000,
                fraction: 1, created: at(5, 9, 12)),
        ]
    }

    static func all(now: Date = Date()) -> [DownloadRowItem] {
        // Insertion order: oldest first, as the engine reports it.
        (library(now: now).reversed() + active(now: now) + queued(now: now))
    }

    /// Pieces for the hero: 128 of them, landed to 60%, eight workers writing
    /// at the frontier.
    static func inspection(for id: UUID, rows: [DownloadRowItem]) -> DownloadInspection? {
        guard let row = rows.first(where: { $0.id == id }), let total = row.totalBytes,
              row.kind == .httpFile, !row.status.isTerminal else { return nil }
        let n = 128
        let per = total / Int64(n)
        let landed = Int(Double(n) * row.fractionComplete) - 6
        let segments: [SegmentInfo] = (0..<n).map { i in
            let start = Int64(i) * per
            let end = i == n - 1 ? total - 1 : start + per - 1
            let size = end - start + 1
            let written: Int64
            let active: Bool
            if i < landed { written = size; active = false }
            else if i < landed + 12 && i % 3 != 1 { written = size * Int64(20 + (i * 37) % 60) / 100; active = row.status == .downloading }
            else { written = 0; active = false }
            return SegmentInfo(chunk: Chunk(startByte: start, endByte: end, bytesWritten: written), isActive: active)
        }
        return DownloadInspection(id: id, totalBytes: total, bytesDownloaded: row.bytesDownloaded,
                                  supportsRange: true, segments: segments,
                                  activeWorkers: row.status == .downloading ? row.threadCount : 0,
                                  effectiveThreads: row.threadCount, requestedThreads: row.threadCount,
                                  perHostCap: nil, demotedTo: nil, limitedBy: .userSetting, splitCount: 3,
                                  isLive: row.status == .downloading)
    }

    static func row(_ name: String, id: UUID = UUID(), host: String, kind: DownloadKind = .httpFile,
                    status: DownloadStatus, total: Int64?, fraction: Double, speed: Double = 0,
                    threads: Int = 8, created: Date, error: String? = nil, phase: MediaPhase? = nil,
                    uploadSpeed: Double = 0, uploaded: Int64? = nil, isSeeding: Bool = false,
                    links: [LinkStat] = []) -> DownloadRowItem {
        let done = Int64(Double(total ?? 0) * fraction)
        let remaining = Double((total ?? 0) - done)
        return DownloadRowItem(
            id: id, filename: name,
            url: URL(string: "https://\(host)/downloads/\(name)")!,
            destinationURL: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads/\(name)"),
            status: status, totalBytes: total, bytesDownloaded: done,
            speedBytesPerSec: speed, etaSeconds: speed > 0 ? remaining / speed : nil,
            error: error, createdAt: created, threadCount: threads, supportsRange: true,
            priority: .normal, phase: phase, kind: kind,
            uploadSpeedBytesPerSec: uploadSpeed, uploadedBytes: uploaded,
            seeders: kind == .torrent ? 14 : nil, peers: kind == .torrent ? 31 : nil,
            isSeeding: isSeeding,
            torrentFiles: kind == .torrent ? [TorrentFileEntry(index: 1, path: "/tmp/\(name)/\(name).iso", length: total ?? 0, selected: true)] : nil,
            links: links)
    }
}
#endif
