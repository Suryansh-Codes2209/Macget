import Foundation

/// A page in the main window's sidebar.
enum SidebarPage: String, Hashable, CaseIterable, Identifiable {
    case downloads, finished, needsALook, books

    var id: String { rawValue }

    var title: String {
        switch self {
        case .downloads:  return "Downloads"
        case .finished:   return "Finished"
        case .needsALook: return "Needs a look"
        case .books:      return "Free books"
        }
    }
}

/// Why a download is on the "Needs a look" page.
enum NeedsLookReason: Equatable {
    /// Parked and retrying on its own; the engine's text ("Waiting for network…",
    /// "Waiting to retry — no data received.").
    case waiting(String)
    /// Stopped with an error; the engine's raw message.
    case failed(String)
    /// Running with fewer connections than asked for, because of the host.
    case hostLimited(ThreadLimitReason)
    /// A torrent whose listening port can't be reached from outside.
    case torrentPortClosed

    /// Problems first, then things MacGet is handling, then information.
    fileprivate var rank: Int {
        switch self {
        case .failed: return 0
        case .waiting: return 1
        case .hostLimited, .torrentPortClosed: return 2
        }
    }
}

struct NeedsLookItem: Identifiable, Equatable {
    let row: DownloadRowItem
    let reason: NeedsLookReason
    var id: UUID { row.id }
}

/// One group of the Finished page: "Today", "Yesterday" or "Earlier".
struct FinishedGroup: Equatable, Identifiable {
    let title: String
    let rows: [DownloadRowItem]
    var id: String { title }
}

/// Where every download sits in the window. Pure, so the bucketing rules are
/// testable.
///
/// - Downloads page: moving bytes, paused by you, and Up next.
/// - Finished: completed, sharing (seeding) and cancelled.
/// - Needs a look: failed, waiting to retry, held back by the host, and
///   torrents that can't be reached. A host-limited download or a torrent with
///   a closed port keeps downloading, so it is on both pages.
///
/// Filters and search narrow the Finished list only. A running or queued
/// download is never hidden by them.
struct DownloadsLayout: Equatable {
    static let recentCount = 2

    let downloading: [DownloadRowItem]
    let paused: [DownloadRowItem]
    let upNext: [DownloadRowItem]
    /// Newest first.
    let finished: [DownloadRowItem]
    let needsALook: [NeedsLookItem]

    /// The sidebar's Downloads count: everything still to do.
    var downloadsCount: Int { downloading.count + paused.count + upNext.count }
    var recentlyFinished: [DownloadRowItem] {
        Array(finished.filter { $0.status == .completed }.prefix(Self.recentCount))
    }
    var hasNothingToDo: Bool { downloadsCount == 0 }

    /// The expanded card: the selected download, or the first one.
    func hero(selected: UUID?) -> DownloadRowItem? {
        downloading.first { $0.id == selected } ?? downloading.first
    }

    /// Every other running download, as compact rows.
    func others(selected: UUID?) -> [DownloadRowItem] {
        let heroID = hero(selected: selected)?.id
        return downloading.filter { $0.id != heroID }
    }

    static func make(items: [DownloadRowItem],
                     hostLimits: [UUID: ThreadLimitReason] = [:]) -> DownloadsLayout {
        var downloading: [DownloadRowItem] = []
        var paused: [DownloadRowItem] = []
        var upNext: [DownloadRowItem] = []
        var finished: [DownloadRowItem] = []
        var needs: [NeedsLookItem] = []

        for row in items {
            if let waiting = TrackDBridge.waitingText(for: row) {
                needs.append(NeedsLookItem(row: row, reason: .waiting(waiting)))
                continue
            }
            switch row.status {
            case .downloading where row.isSeeding:
                finished.append(row)
            case .downloading:
                downloading.append(row)
                if let limit = hostLimits[row.id], limit != .userSetting {
                    needs.append(NeedsLookItem(row: row, reason: .hostLimited(limit)))
                } else if TrackDBridge.portNote(for: row) == .closed {
                    needs.append(NeedsLookItem(row: row, reason: .torrentPortClosed))
                }
            case .paused:
                paused.append(row)
            case .queued:
                upNext.append(row)
            case .failed:
                needs.append(NeedsLookItem(row: row, reason: .failed(row.error ?? "")))
            case .completed, .cancelled:
                finished.append(row)
            }
        }

        // A stable sort: within a rank, queue order.
        let ranked = needs.enumerated().sorted {
            ($0.element.reason.rank, $0.offset) < ($1.element.reason.rank, $1.offset)
        }.map(\.element)

        return DownloadsLayout(
            downloading: downloading,
            paused: paused,
            upNext: upNext,
            finished: finished.sorted { finishedDate($0) > finishedDate($1) },
            needsALook: ranked
        )
    }

    /// A finished row sits under when it finished; rows that never finished
    /// (cancelled) use when they were added.
    static func finishedDate(_ row: DownloadRowItem) -> Date { row.completedAt ?? row.createdAt }

    static func filterCounts(_ finished: [DownloadRowItem]) -> [LibraryLens: Int] {
        var counts: [LibraryLens: Int] = [:]
        for row in finished { counts[LibraryLens.of(row), default: 0] += 1 }
        return counts
    }

    static func finishedGroups(_ finished: [DownloadRowItem], filters: Set<LibraryLens>, search: String,
                               now: Date, calendar: Calendar) -> [FinishedGroup] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let visible = finished.filter { row in
            (filters.isEmpty || filters.contains(LibraryLens.of(row)))
                && (query.isEmpty
                    || row.filename.lowercased().contains(query)
                    || row.url.absoluteString.lowercased().contains(query))
        }
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        var buckets: [String: [DownloadRowItem]] = [:]
        for row in visible {
            let day = calendar.startOfDay(for: finishedDate(row))
            let title = day >= today ? "Today" : (day >= yesterday ? "Yesterday" : "Earlier")
            buckets[title, default: []].append(row)
        }
        return ["Today", "Yesterday", "Earlier"].compactMap { title in
            buckets[title].map { FinishedGroup(title: title, rows: $0.sorted { finishedDate($0) > finishedDate($1) }) }
        }
    }
}
