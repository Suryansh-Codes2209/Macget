import Foundation

/// The status pill on a card or Library row.
enum PillState: Equatable {
    case downloading, merging, preparing, waiting(String), queued, paused, done, failed
    /// Drawn in `ink2`, which is only 3.8:1 on `surface` in Day; so the pill's
    /// label uses `text` and keeps `ink2` for its dot, fill and border.
    case seeding
    case cancelled

    var label: String {
        switch self {
        case .downloading: return "Downloading"
        case .merging:     return "Merging"
        case .preparing:   return "Preparing"
        case .waiting:     return "Waiting"
        case .queued:      return "Queued"
        case .paused:      return "Paused"
        case .done:        return "Done"
        case .failed:      return "Failed"
        case .seeding:     return "Seeding"
        case .cancelled:   return "Cancelled"
        }
    }

    /// Whether the dot breathes (only while bytes are moving).
    var isLive: Bool { self == .downloading || self == .merging }
}

/// What the progress rail draws.
enum RailState: Equatable {
    case running(Double)
    case paused(Double)
    case indeterminate
    case done

    var fraction: Double {
        switch self {
        case .running(let f), .paused(let f): return f
        case .indeterminate: return 0
        case .done: return 1
        }
    }
}

/// Everything a card or row says about one download, decided in one place.
struct RowPresentation: Equatable {
    let pill: PillState
    let rail: RailState
    let primaryMeta: String                      // "24.1 MB/s", or the size once finished
    let secondaryMeta: String                    // "1 min left", "joining audio + video", "Waiting to retry…"
    let notes: [String]                          // e.g. "Port closed: fewer peers"
    let isOnStage: Bool
    /// "62" for the hero's big numerals; nil when the size is unknown.
    let percentText: String?

    static let portClosedNote = "Port closed: fewer peers"

    static func make(_ row: DownloadRowItem) -> RowPresentation {
        make(row, portNote: TrackDBridge.portNote(for: row))
    }

    static func make(_ row: DownloadRowItem, portNote: TorrentPortNote) -> RowPresentation {
        let fraction = row.fractionComplete
        let known = (row.totalBytes ?? 0) > 0
        let percent = known ? "\(Int((fraction * 100).rounded(.down)))" : nil
        let notes = (row.isTorrent && portNote == .closed) ? [portClosedNote] : []
        let size = ByteFormatter.string(row.totalBytes)

        func make(_ pill: PillState, _ rail: RailState, _ primary: String, _ secondary: String,
                  onStage: Bool) -> RowPresentation {
            RowPresentation(pill: pill, rail: rail, primaryMeta: primary, secondaryMeta: secondary,
                            notes: notes, isOnStage: onStage, percentText: percent)
        }

        if let waiting = TrackDBridge.waitingText(for: row) {
            return make(.waiting(waiting), .paused(fraction), ByteFormatter.speedString(row.speedBytesPerSec),
                        waiting, onStage: true)
        }

        switch row.status {
        case .downloading where row.isSeeding:
            let ratio = row.ratio.map { String(format: "Torrent · ratio %.1f", $0) } ?? "Torrent"
            return make(.seeding, .done, size, ratio, onStage: false)
        case .downloading:
            let speed = ByteFormatter.speedString(row.speedBytesPerSec)
            switch row.phase {
            case .merging?:
                return make(.merging, .indeterminate, speed, "joining audio + video", onStage: true)
            case .preparing?:
                return make(.preparing, .indeterminate, speed, MediaPhase.preparing.label, onStage: true)
            case .downloading? where fraction == 0:
                return make(.downloading, .indeterminate, speed, MediaPhase.downloading.label, onStage: true)
            default:
                let rail: RailState = known ? .running(fraction) : .indeterminate
                let left = row.etaSeconds.flatMap { $0 > 0 ? timeLeft($0) : nil }
                    ?? (known ? "" : "\(ByteFormatter.string(row.bytesDownloaded)) so far")
                return make(.downloading, rail, speed, left, onStage: true)
            }
        case .queued:
            return make(.queued, .paused(fraction), size, "starts when a slot frees", onStage: false)
        case .paused:
            let stopped = known ? "Stopped at \(percent!)%" : "Paused"
            return make(.paused, .paused(fraction), size, stopped, onStage: false)
        case .completed:
            return make(.done, .done, size, row.url.host ?? "", onStage: false)
        case .failed:
            return make(.failed, .paused(fraction), size, row.error ?? "Failed", onStage: false)
        case .cancelled:
            return make(.cancelled, .paused(fraction), size, "Cancelled", onStage: false)
        }
    }

    /// "6 s left", "3 min left", "1.5 h left".
    static func timeLeft(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded())) s left" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min left" }
        return String(format: "%.1f h left", seconds / 3600)
    }
}
