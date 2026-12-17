import Foundation

/// Time left, the way a person would say it.
enum PlainTime {
    /// When a finished row landed, as short as its group allows: the
    /// Today/Yesterday heading already says the day, so those show only the
    /// time; Earlier shows the day and month (and the year if it differs).
    static func finished(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                         locale: Locale = .current) -> String {
        var style: Date.FormatStyle
        if calendar.isDate(date, inSameDayAs: now)
            || calendar.date(byAdding: .day, value: -1, to: now).map({ calendar.isDate(date, inSameDayAs: $0) }) == true {
            style = Date.FormatStyle(date: .omitted, time: .shortened)
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            style = Date.FormatStyle().month(.abbreviated).day()
        } else {
            style = Date.FormatStyle().month(.abbreviated).day().year()
        }
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }

    /// "Less than a minute", "About 2 min", "About 1 h 20 min". Nil when unknown.
    static func left(_ seconds: TimeInterval?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 45 { return "Less than a minute" }
        if seconds < 3600 { return "About \(max(1, Int((seconds / 60).rounded()))) min" }
        let minutes = Int((seconds / 60).rounded())
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "About \(h) h" : "About \(h) h \(m) min"
    }

    /// For a row's meta line: "about 2 min left".
    static func inline(_ seconds: TimeInterval?) -> String? {
        left(seconds).map { $0.prefix(1).lowercased() + $0.dropFirst() + " left" }
    }
}

enum PlainBytes {
    /// "3.87 of 6.25 GB", "870 MB of 6.25 GB", or "870 MB so far" when the
    /// total isn't known.
    static func progress(_ done: Int64, of total: Int64?) -> String {
        let doneText = ByteFormatter.string(done)
        guard let total, total > 0 else { return "\(doneText) so far" }
        let totalText = ByteFormatter.string(total)
        let d = doneText.split(separator: " "), t = totalText.split(separator: " ")
        if d.count == 2, t.count == 2, d[1] == t[1] { return "\(d[0]) of \(totalText)" }
        return "\(doneText) of \(totalText)"
    }
}

/// Network link names as people say them.
enum PlainLinks {
    /// "iPhone USB" → "iPhone", for the toolbar and subtitles.
    static func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: " USB", with: "")
    }

    /// "iPhone USB" → "iPhone (USB)", for the connections list.
    static func longName(_ name: String) -> String {
        name.hasSuffix(" USB") ? String(name.dropLast(4)) + " (USB)" : name
    }

    /// "Wi-Fi + iPhone".
    static func joined(_ names: [String]) -> String {
        names.map(shortName).joined(separator: " + ")
    }
}

/// The figures on a download's card and row, decided in one place.
struct DownloadFigures: Equatable {
    /// "62%", or nil when the size isn't known.
    let percent: String?
    /// "41.6 MB/s", or "—" when nothing is moving.
    let speed: String
    /// "About 1 min", or nil when it can't be said.
    let left: String?
    /// "3.87 of 6.25 GB".
    let size: String
    /// What's happening when it isn't simply downloading: "Joining the sound
    /// and picture…", "Getting ready…".
    let phase: String?
    /// The compact row's one line: "9.3 MB/s · about 2 min left".
    let rowMeta: String
    /// The bar should sweep rather than fill.
    let isIndeterminate: Bool
    let fraction: Double

    static func make(_ row: DownloadRowItem) -> DownloadFigures {
        let known = (row.totalBytes ?? 0) > 0
        let fraction = row.fractionComplete
        // Rounded, but never "100%" before the last byte lands.
        let percentValue = min(Int((fraction * 100).rounded()), fraction < 1 ? 99 : 100)
        let percent = known ? "\(percentValue)%" : nil
        let speed = ByteFormatter.speedString(row.speedBytesPerSec)
        let left = row.status == .downloading ? PlainTime.left(row.etaSeconds) : nil
        let size = PlainBytes.progress(row.bytesDownloaded, of: row.totalBytes)

        var phase: String?
        switch row.phase {
        case .merging?: phase = "Joining the sound and picture…"
        case .preparing?: phase = "Getting ready…"
        default: break
        }
        if row.isTorrent, !known, row.status == .downloading { phase = "Getting torrent info…" }

        let rowMeta: String
        switch row.status {
        case .paused:
            if row.error == "Outside scheduled hours" {
                rowMeta = "Waits for your scheduled hours"
            } else {
                rowMeta = known ? "Paused at \(percentValue)%" : "Paused"
            }
        case .queued:
            rowMeta = ByteFormatter.string(row.totalBytes)
        default:
            if let phase {
                rowMeta = phase
            } else if row.speedBytesPerSec <= 0 {
                rowMeta = "Starting…"
            } else if let inline = PlainTime.inline(row.etaSeconds) {
                rowMeta = "\(speed) · \(inline)"
            } else {
                rowMeta = speed
            }
        }

        return DownloadFigures(percent: percent, speed: speed, left: left, size: size, phase: phase,
                               rowMeta: rowMeta,
                               isIndeterminate: row.status == .downloading && (!known || phase != nil),
                               fraction: fraction)
    }

    /// "From releases.ubuntu.com · Using Wi-Fi + iPhone".
    static func source(_ row: DownloadRowItem) -> String {
        if row.isTorrent { return "Torrent" }
        var parts = ["From \(row.url.host ?? row.url.absoluteString)"]
        if row.links.count >= 2 {
            parts.append("Using " + PlainLinks.joined(row.links.map(\.displayName)))
        }
        return parts.joined(separator: " · ")
    }
}
