import Foundation

/// One day's worth of Library rows.
struct LibraryDay: Equatable, Identifiable {
    let id: Date          // start of the day
    let title: String     // "Today", "Yesterday", "Monday", "Dec 27, 2026"
    let rows: [DownloadRowItem]
}

/// Where every download sits in the window: the Stage ("Now"), the Up next
/// deck, or the day-grouped Library. Pure, so the bucketing rules are testable.
///
/// Lenses and search narrow the Library and nothing else. A running or queued
/// download is never hidden by them; that was the old sidebar's failure.
struct StageShelfLayout: Equatable {
    static let maxCompact = 3

    let hero: DownloadRowItem?
    let compact: [DownloadRowItem]               // at most `maxCompact` unless showing all
    let hiddenActiveCount: Int                   // active items beyond hero + compact
    let upNext: [DownloadRowItem]
    let library: [LibraryDay]
    let libraryCount: Int                        // before lenses and search
    let lensCounts: [LibraryLens: Int]           // before lenses and search

    var stageIsEmpty: Bool { hero == nil && upNext.isEmpty }

    /// True when the row belongs on the Stage: moving bytes, or waiting to retry.
    static func isOnStage(_ row: DownloadRowItem) -> Bool {
        if row.status == .downloading && !row.isSeeding { return true }
        return TrackDBridge.waitingText(for: row) != nil
    }

    static func make(items: [DownloadRowItem], lenses: Set<LibraryLens>, search: String,
                     pinnedHeroID: UUID?, showAllActive: Bool,
                     now: Date, calendar: Calendar) -> StageShelfLayout {
        var stage: [DownloadRowItem] = []
        var upNext: [DownloadRowItem] = []
        var shelf: [DownloadRowItem] = []
        for row in items {
            if isOnStage(row) {
                stage.append(row)
            } else if row.status == .queued {
                upNext.append(row)
            } else {
                shelf.append(row)
            }
        }

        let hero = stage.first { $0.id == pinnedHeroID } ?? stage.first
        let rest = stage.filter { $0.id != hero?.id }
        let compact = showAllActive ? rest : Array(rest.prefix(maxCompact))

        var lensCounts: [LibraryLens: Int] = [:]
        for row in shelf { lensCounts[LibraryLens.of(row), default: 0] += 1 }

        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let visible = shelf.filter { row in
            (lenses.isEmpty || lenses.contains(LibraryLens.of(row)))
                && (query.isEmpty
                    || row.filename.lowercased().contains(query)
                    || row.url.absoluteString.lowercased().contains(query))
        }

        return StageShelfLayout(
            hero: hero,
            compact: compact,
            hiddenActiveCount: rest.count - compact.count,
            upNext: upNext,
            library: groupByDay(visible, now: now, calendar: calendar),
            libraryCount: shelf.count,
            lensCounts: lensCounts
        )
    }

    /// The Library is a record of what landed, so a row sits under the day it
    /// finished; rows that never finished (failed, paused) use when they were added.
    static func libraryDate(_ row: DownloadRowItem) -> Date { row.completedAt ?? row.createdAt }

    static func groupByDay(_ rows: [DownloadRowItem], now: Date, calendar: Calendar) -> [LibraryDay] {
        let buckets = Dictionary(grouping: rows) { calendar.startOfDay(for: libraryDate($0)) }
        return buckets.keys.sorted(by: >).map { day in
            LibraryDay(id: day,
                       title: dayTitle(day, now: now, calendar: calendar),
                       rows: buckets[day]!.sorted { libraryDate($0) > libraryDate($1) })
        }
    }

    static func dayTitle(_ day: Date, now: Date, calendar: Calendar) -> String {
        let today = calendar.startOfDay(for: now)
        let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2...6:
            let f = DateFormatter()
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.locale = calendar.locale ?? .current
            f.setLocalizedDateFormatFromTemplate("EEEE")
            return f.string(from: day)
        default:
            let f = DateFormatter()
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.locale = calendar.locale ?? .current
            f.dateStyle = .medium
            f.timeStyle = .none
            return f.string(from: day)
        }
    }
}
