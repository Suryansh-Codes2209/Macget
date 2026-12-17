import XCTest
@testable import Macget

/// Where every download sits in the sidebar's pages. Filters and search narrow
/// the Finished list only: a running download is never hidden by them.
final class DownloadsLayoutTests: XCTestCase {

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }()

    /// Saturday 2027-01-16 15:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_800_111_600)

    private func done(_ name: String, at date: Date, kind: DownloadKind = .httpFile) -> DownloadRowItem {
        var r = makeRow(name, status: .completed, kind: kind, done: 1_000_000, createdAt: date - 60)
        r.completedAt = date
        return r
    }

    func test_buckets_downloadingPausedUpNextFinished() {
        let items = [
            makeRow("a.iso", status: .downloading),
            makeRow("b.zip", status: .paused),
            makeRow("c.dmg", status: .queued),
            done("d.pkg", at: now - 100),
            makeRow("e.tar", status: .cancelled),
            makeRow("f", status: .downloading, kind: .torrent, isSeeding: true),
        ]
        let l = DownloadsLayout.make(items: items)
        XCTAssertEqual(l.downloading.map(\.filename), ["a.iso"])
        XCTAssertEqual(l.paused.map(\.filename), ["b.zip"])
        XCTAssertEqual(l.upNext.map(\.filename), ["c.dmg"])
        XCTAssertEqual(Set(l.finished.map(\.filename)), ["d.pkg", "e.tar", "f"])
        XCTAssertEqual(l.downloadsCount, 3)
        XCTAssertTrue(l.needsALook.isEmpty)
    }

    func test_waitingRow_goesToNeedsALook_notDownloading() {
        let waiting = makeRow("llama.tar", status: .paused, error: "Waiting to retry — no data received.")
        let l = DownloadsLayout.make(items: [waiting])
        XCTAssertTrue(l.downloading.isEmpty)
        XCTAssertTrue(l.paused.isEmpty)
        XCTAssertEqual(l.needsALook.map(\.reason), [.waiting("Waiting to retry — no data received.")])
    }

    func test_failedRow_goesToNeedsALook() {
        let failed = makeRow("broken.zip", status: .failed, error: "Server returned HTTP 403.")
        let l = DownloadsLayout.make(items: [failed])
        XCTAssertEqual(l.needsALook.map(\.reason), [.failed("Server returned HTTP 403.")])
        XCTAssertTrue(l.finished.isEmpty)
    }

    func test_hostLimitedRow_staysDownloading_andIsAlsoInNeedsALook() {
        let row = makeRow("sdk.pkg", status: .downloading)
        let l = DownloadsLayout.make(items: [row], hostLimits: [row.id: .learnedHostCap])
        XCTAssertEqual(l.downloading.map(\.filename), ["sdk.pkg"])
        XCTAssertEqual(l.needsALook.map(\.reason), [.hostLimited(.learnedHostCap)])
    }

    func test_userSettingLimit_isNotAProblem() {
        let row = makeRow("sdk.pkg", status: .downloading)
        let l = DownloadsLayout.make(items: [row], hostLimits: [row.id: .userSetting])
        XCTAssertTrue(l.needsALook.isEmpty)
    }

    func test_torrentWithClosedPort_isInNeedsALook_whileDownloading() {
        var t = makeRow("Sintel", status: .downloading, kind: .torrent)
        t.torrentPortStatus = .closedNoMapping
        var seeding = makeRow("Debian", status: .downloading, kind: .torrent, isSeeding: true)
        seeding.torrentPortStatus = .closedNoMapping
        let l = DownloadsLayout.make(items: [t, seeding])
        XCTAssertEqual(l.needsALook.map(\.row.filename), ["Sintel"])
        XCTAssertEqual(l.needsALook.first?.reason, .torrentPortClosed)
    }

    func test_needsALook_ordersProblemsBeforeWaitingBeforeInfo() {
        var t = makeRow("t", status: .downloading, kind: .torrent)
        t.torrentPortStatus = .closedNoMapping
        let items = [t,
                     makeRow("w", status: .paused, error: "Waiting for network…"),
                     makeRow("f", status: .failed, error: "boom")]
        XCTAssertEqual(DownloadsLayout.make(items: items).needsALook.map(\.row.filename), ["f", "w", "t"])
    }

    func test_recentlyFinished_isTheNewestTwoCompleted() {
        let items = [done("old", at: now - 9000), done("new", at: now - 10), done("mid", at: now - 500),
                     makeRow("x", status: .cancelled)]
        let l = DownloadsLayout.make(items: items)
        XCTAssertEqual(l.recentlyFinished.map(\.filename), ["new", "mid"])
        XCTAssertEqual(l.finished.first?.filename, "new")
    }

    func test_hero_isTheSelectedDownload_elseTheFirst() {
        let a = makeRow("a", status: .downloading), b = makeRow("b", status: .downloading)
        let l = DownloadsLayout.make(items: [a, b])
        XCTAssertEqual(l.hero(selected: b.id)?.filename, "b")
        XCTAssertEqual(l.hero(selected: nil)?.filename, "a")
        XCTAssertEqual(l.hero(selected: UUID())?.filename, "a")
        XCTAssertEqual(l.others(selected: b.id).map(\.filename), ["a"])
    }

    func test_finishedGroups_todayYesterdayEarlier_newestFirst() {
        let items = [done("t1", at: now - 3600), done("t2", at: now - 60), done("y", at: now - 86_400),
                     done("e1", at: now - 5 * 86_400), done("e2", at: now - 40 * 86_400)]
        let groups = DownloadsLayout.finishedGroups(DownloadsLayout.make(items: items).finished,
                                                    filters: [], search: "", now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Today", "Yesterday", "Earlier"])
        XCTAssertEqual(groups.map { $0.rows.map(\.filename) }, [["t2", "t1"], ["y"], ["e1", "e2"]])
    }

    func test_finishedGroups_filterAndSearch_combine() {
        let items = [done("movie.mkv", at: now - 10), done("book.epub", at: now - 20),
                     done("other.mkv", at: now - 30)]
        let finished = DownloadsLayout.make(items: items).finished
        let video = DownloadsLayout.finishedGroups(finished, filters: [.video], search: "", now: now, calendar: calendar)
        XCTAssertEqual(video.flatMap(\.rows).map(\.filename), ["movie.mkv", "other.mkv"])
        let both = DownloadsLayout.finishedGroups(finished, filters: [.video], search: "MOV", now: now, calendar: calendar)
        XCTAssertEqual(both.flatMap(\.rows).map(\.filename), ["movie.mkv"])
        XCTAssertEqual(DownloadsLayout.filterCounts(finished)[.video], 2)
    }

    func test_isEmpty_whenNothingIsActivePausedOrQueued() {
        XCTAssertTrue(DownloadsLayout.make(items: [done("x", at: now)]).hasNothingToDo)
        XCTAssertFalse(DownloadsLayout.make(items: [makeRow("q", status: .queued)]).hasNothingToDo)
    }
}
