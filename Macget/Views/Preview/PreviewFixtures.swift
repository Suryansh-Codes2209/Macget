#if DEBUG
import Foundation

/// The mockup's sample downloads (`docs/design/2026-12-friendly-ui`): two
/// running, three up next, ten finished and one waiting to retry. Used by the
/// SwiftUI previews and by the `-MacgetDemoData YES` launch argument, which
/// fills the window without touching the real queue.
enum PreviewFixtures {

    /// Which sample set to show.
    enum Sample: String {
        /// Main.png and Night.png.
        case main
        /// States.png: one of each kind of "Needs a look".
        case states
        /// Empty.png: nothing at all.
        case empty
    }

    static let wifi = LinkStat(linkID: "en0", displayName: "Wi-Fi", kind: .wifi,
                               speedBytesPerSec: 26_400_000, bytesThisSession: 2_440_000_000,
                               activeConnections: 10, status: .active, isEstimate: false)
    static let iphone = LinkStat(linkID: "en7", displayName: "iPhone USB", kind: .tethered,
                                 speedBytesPerSec: 15_200_000, bytesThisSession: 1_430_000_000,
                                 activeConnections: 6, status: .active, isEstimate: false)

    static let wifiLink = NetworkLink(id: "en0", displayName: "Wi-Fi", kind: .wifi,
                                      addresses: ["192.168.1.20"], isDefaultRoute: true)
    static let iphoneLink = NetworkLink(id: "en7", displayName: "iPhone USB", kind: .tethered,
                                        addresses: ["172.20.10.2"], isDefaultRoute: false)

    /// The mockup's speed chart: rising to 41.6 MB/s over the last minute.
    static let speedHistory: [Double] = {
        let bars: [Double] = [13, 15, 14, 17, 19, 18, 20, 22, 20, 23, 25, 23, 24, 27, 25, 24, 26, 28, 26, 27, 29, 27, 28, 30, 28, 29, 30, 29, 30, 29, 30, 30]
        return bars.flatMap { Array(repeating: $0 / 30 * 41_600_000, count: 8) }
    }()

    // Stable IDs so the demo inspection can find them.
    static let heroID = UUID(uuidString: "5E1D0000-0000-4000-8000-000000000001")!
    static let limitedID = UUID(uuidString: "5E1D0000-0000-4000-8000-000000000002")!

    static func active(now: Date = Date()) -> [DownloadRowItem] {
        [
            row("ubuntu-26.04-desktop-arm64.iso", id: heroID, host: "releases.ubuntu.com",
                status: .downloading, total: 6_250_000_000, fraction: 0.6192, speed: 41_600_000,
                threads: 16, created: now - 600, links: [wifi, iphone]),
            row("keynote-talk-4k.mp4", host: "vimeo.com", kind: .media, status: .downloading,
                total: 1_434_000_000, fraction: 0.21, speed: 9_300_000, threads: 1, created: now - 420,
                phase: .downloading),
        ]
    }

    static func queued(now: Date = Date(), includeTorrent: Bool = true) -> [DownloadRowItem] {
        var rows = [
            row("blender-5.2-macos-arm64.dmg", host: "download.blender.org", status: .queued,
                total: 412_000_000, fraction: 0, created: now - 200),
            row("imagenet-val.tar.zst", host: "image-net.org", status: .queued, total: 12_000_000_000,
                fraction: 0, created: now - 150),
        ]
        if includeTorrent {
            rows.append(row("Sintel 4K (torrent)", host: "webtorrent.io", kind: .torrent, status: .queued,
                            total: 4_300_000_000, fraction: 0, created: now - 100))
        }
        return rows
    }

    static func finished(now: Date = Date(), calendar: Calendar = .current) -> [DownloadRowItem] {
        let today = calendar.startOfDay(for: now)
        func at(_ dayOffset: Int, _ h: Int, _ m: Int) -> Date {
            calendar.date(byAdding: DateComponents(day: -dayOffset, hour: h, minute: m), to: today)!
        }
        // "Today" rows at mockup clock times when the day is far enough along;
        // otherwise minutes ago, so they never slide into yesterday or the future.
        var minutesAgo = 0
        func todayAt(_ h: Int, _ m: Int) -> Date {
            minutesAgo += 20
            let clock = at(0, h, m)
            return clock < now ? clock : max(today, now - Double(minutesAgo * 60))
        }
        return [
            row("xcode-26.4.xip", host: "developer.apple.com", status: .completed, total: 7_100_000_000,
                fraction: 1, created: todayAt(14, 2)),
            row("Moby Dick - Herman Melville.epub", host: "gutenberg.org", status: .completed, total: 1_200_000,
                fraction: 1, created: todayAt(13, 40)),
            row("design-system-assets.zip", host: "figma.com", status: .completed, total: 340_000_000,
                fraction: 1, created: todayAt(11, 15)),
            row("podcast-ep-213.mp3", host: "feeds.example.fm", status: .completed, total: 91_000_000,
                fraction: 1, created: todayAt(9, 30)),
            row("big-buck-bunny-1080p.mkv", host: "peach.blender.org", status: .completed,
                total: 2_600_000_000, fraction: 1, created: at(1, 21, 30)),
            row("debian-13-netinst", host: "cdimage.debian.org", kind: .torrent, status: .downloading,
                total: 658_000_000, fraction: 1, created: at(1, 19, 5), uploadSpeed: 310_000,
                uploaded: 921_000_000, isSeeding: true),
            row("figma-desktop-arm64.dmg", host: "desktop.figma.com", status: .completed, total: 218_000_000,
                fraction: 1, created: at(1, 10, 12)),
            row("pride-and-prejudice.epub", host: "standardebooks.org", status: .completed, total: 900_000,
                fraction: 1, created: at(5, 9, 12)),
            row("node-v24.2.0.pkg", host: "nodejs.org", status: .completed, total: 79_000_000,
                fraction: 1, created: at(9, 16, 40)),
            row("wikipedia-en-top-2026.zim", host: "download.kiwix.org", status: .completed,
                total: 4_900_000_000, fraction: 1, created: at(22, 8, 5)),
        ]
    }

    static func waiting(now: Date = Date()) -> DownloadRowItem {
        row("llama-weights-part3.tar", host: "huggingface.co", status: .paused, total: 18_000_000_000,
            fraction: 0.4111, created: now - 5000, error: "Waiting to retry — no data received.")
    }

    /// The other three kinds of "Needs a look", for States.png.
    static func problems(now: Date = Date()) -> [DownloadRowItem] {
        var sintel = row("Sintel 4K (torrent)", host: "webtorrent.io", kind: .torrent, status: .downloading,
                         total: nil, fraction: 0, speed: 0, created: now - 90)
        sintel.torrentPortStatus = .closedNoMapping
        return [
            row("broken-mirror.zip", host: "mirror.example.net", status: .failed, total: nil, fraction: 0,
                created: now - 4000, error: "Server returned HTTP 403."),
            row("sdk-tools-26.4.pkg", id: limitedID, host: "downloads.example.dev", status: .downloading,
                total: 2_000_000_000, fraction: 0.4, speed: 6_800_000, threads: 16, created: now - 300),
            sintel,
        ]
    }

    static func all(_ set: Sample = .main, now: Date = Date()) -> [DownloadRowItem] {
        // Insertion order: oldest first, as the engine reports it.
        switch set {
        case .main:
            return finished(now: now).reversed() + [waiting(now: now)] + active(now: now) + queued(now: now)
        case .states:
            return finished(now: now).reversed() + [waiting(now: now)] + active(now: now)
                + problems(now: now) + queued(now: now, includeTorrent: false)
        case .empty:
            return []
        }
    }

    /// Pieces: 256 of them for the hero, landed up to its progress with a
    /// dozen workers writing at the frontier. The host-limited sample reports
    /// a learned cap.
    static func inspection(for id: UUID, rows: [DownloadRowItem]) -> DownloadInspection? {
        guard let row = rows.first(where: { $0.id == id }), let total = row.totalBytes,
              row.kind == .httpFile, !row.status.isTerminal else { return nil }
        let n = 256
        let per = total / Int64(n)
        let landed = Int(Double(n) * row.fractionComplete) - 8
        let segments: [SegmentInfo] = (0..<n).map { i in
            let start = Int64(i) * per
            let end = i == n - 1 ? total - 1 : start + per - 1
            let size = end - start + 1
            let written: Int64
            let active: Bool
            if i < landed { written = size; active = false }
            else if i < landed + 16 && i % 3 != 1 { written = size * Int64(20 + (i * 37) % 60) / 100; active = row.status == .downloading }
            else { written = 0; active = false }
            return SegmentInfo(chunk: Chunk(startByte: start, endByte: end, bytesWritten: written), isActive: active)
        }
        let limited = id == limitedID
        return DownloadInspection(id: id, totalBytes: total, bytesDownloaded: row.bytesDownloaded,
                                  supportsRange: true, segments: segments,
                                  activeWorkers: row.status == .downloading ? (limited ? 4 : row.threadCount) : 0,
                                  effectiveThreads: limited ? 4 : row.threadCount, requestedThreads: row.threadCount,
                                  perHostCap: limited ? 4 : nil, demotedTo: nil,
                                  limitedBy: limited ? .learnedHostCap : .userSetting, splitCount: 3,
                                  isLive: row.status == .downloading)
    }

    static func row(_ name: String, id: UUID = UUID(), host: String, kind: DownloadKind = .httpFile,
                    status: DownloadStatus, total: Int64?, fraction: Double, speed: Double = 0,
                    threads: Int = 8, created: Date, error: String? = nil, phase: MediaPhase? = nil,
                    uploadSpeed: Double = 0, uploaded: Int64? = nil, isSeeding: Bool = false,
                    links: [LinkStat] = []) -> DownloadRowItem {
        let done = Int64(Double(total ?? 0) * fraction)
        let remaining = Double((total ?? 0) - done)
        var item = DownloadRowItem(
            id: id, filename: name,
            url: URL(string: "https://\(host)/downloads/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name)")!,
            destinationURL: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads/\(name)"),
            status: status, totalBytes: total, bytesDownloaded: done,
            speedBytesPerSec: speed, etaSeconds: speed > 0 && total != nil ? remaining / speed : nil,
            error: error, createdAt: created, threadCount: threads, supportsRange: true,
            priority: .normal, phase: phase, kind: kind,
            uploadSpeedBytesPerSec: uploadSpeed, uploadedBytes: uploaded,
            seeders: kind == .torrent ? 14 : nil, peers: kind == .torrent ? 31 : nil,
            isSeeding: isSeeding,
            torrentFiles: kind == .torrent ? [TorrentFileEntry(index: 1, path: "/tmp/\(name)/\(name).iso", length: total ?? 0, selected: true)] : nil,
            links: links)
        if status == .completed || isSeeding { item.completedAt = created }
        return item
    }
}
#endif
