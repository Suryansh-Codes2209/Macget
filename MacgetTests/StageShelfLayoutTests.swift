import XCTest
@testable import Macget

/// The layout that replaces the sidebar filters. Lenses and search narrow the
/// Library only: a running download is never hidden by them.
final class StageShelfLayoutTests: XCTestCase {

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }()

    /// Saturday 2027-01-16 15:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_800_111_600)

    private func layout(_ items: [DownloadRowItem], lenses: Set<LibraryLens> = [], search: String = "",
                        pinned: UUID? = nil, showAll: Bool = false) -> StageShelfLayout {
        StageShelfLayout.make(items: items, lenses: lenses, search: search, pinnedHeroID: pinned,
                              showAllActive: showAll, now: now, calendar: calendar)
    }

    private func libraryNames(_ l: StageShelfLayout) -> [String] {
        l.library.flatMap(\.rows).map(\.filename)
    }

    func test_lenses_filterOnlyTheLibrary_activeDownloadsStayOnStage() {
        let items = [
            makeRow("ubuntu.iso", status: .downloading),
            makeRow("talk.mp4", status: .downloading),
            makeRow("queued.zip", status: .queued),
            makeRow("done.mkv", status: .completed),
            makeRow("done.dmg", status: .completed),
        ]
        let l = layout(items, lenses: [.books])
        XCTAssertEqual(l.hero?.filename, "ubuntu.iso")
        XCTAssertEqual(l.compact.map(\.filename), ["talk.mp4"])
        XCTAssertEqual(l.upNext.map(\.filename), ["queued.zip"])
        XCTAssertEqual(libraryNames(l), [])
    }

    func test_multipleLenses_combineAsUnion() {
        let items = [
            makeRow("a.mkv", status: .completed),
            makeRow("b.zip", status: .completed),
            makeRow("c.epub", status: .completed),
        ]
        XCTAssertEqual(Set(libraryNames(layout(items, lenses: [.video, .archives]))), ["a.mkv", "b.zip"])
    }

    func test_emptyLensSet_showsEverything() {
        let items = [makeRow("a.mkv", status: .completed), makeRow("c.epub", status: .failed)]
        XCTAssertEqual(Set(libraryNames(layout(items))), ["a.mkv", "c.epub"])
    }

    func test_search_filtersLibraryOnly() {
        let items = [
            makeRow("ubuntu.iso", status: .downloading),
            makeRow("moby-dick.epub", status: .completed),
            makeRow("other.zip", url: "https://mirror.example.net/MOBY/other.zip", status: .completed),
            makeRow("xcode.xip", status: .completed),
        ]
        let l = layout(items, search: "moby")
        XCTAssertEqual(l.hero?.filename, "ubuntu.iso", "search never hides a running download")
        XCTAssertEqual(Set(libraryNames(l)), ["moby-dick.epub", "other.zip"], "matches name or URL, any case")
    }

    func test_lensCounts_ignoreLensesAndSearch() {
        let items = [
            makeRow("a.mkv", status: .completed),
            makeRow("b.mkv", status: .completed),
            makeRow("c.zip", status: .completed),
            makeRow("d.mkv", status: .downloading),
        ]
        let l = layout(items, lenses: [.archives], search: "c")
        XCTAssertEqual(l.lensCounts[.video], 2)
        XCTAssertEqual(l.lensCounts[.archives], 1)
        XCTAssertEqual(l.lensCounts[.books] ?? 0, 0)
        XCTAssertEqual(l.libraryCount, 3)
    }

    func test_hero_isPinnedRow_whenItIsStillActive() {
        let a = makeRow("a.iso"), b = makeRow("b.iso"), c = makeRow("c.iso")
        let l = layout([a, b, c], pinned: b.id)
        XCTAssertEqual(l.hero?.id, b.id)
        XCTAssertEqual(l.compact.map(\.id), [a.id, c.id])
    }

    func test_hero_fallsBackToFirstActive_whenPinFinishes() {
        let a = makeRow("a.iso"), b = makeRow("b.iso", status: .completed)
        let l = layout([a, b], pinned: b.id)
        XCTAssertEqual(l.hero?.id, a.id)
    }

    func test_stageOrder_isInsertionOrder_notSpeed() {
        let items = [makeRow("slow", speed: 1), makeRow("fast", speed: 1_000_000), makeRow("mid", speed: 500)]
        let l = layout(items)
        XCTAssertEqual(l.hero?.filename, "slow")
        XCTAssertEqual(l.compact.map(\.filename), ["fast", "mid"])
    }

    func test_compact_capsAtThree_andReportsHiddenCount() {
        let items = (0..<6).map { makeRow("f\($0)") }
        let l = layout(items)
        XCTAssertEqual(l.hero?.filename, "f0")
        XCTAssertEqual(l.compact.map(\.filename), ["f1", "f2", "f3"])
        XCTAssertEqual(l.hiddenActiveCount, 2)
    }

    func test_showAllActive_liftsTheCap() {
        let items = (0..<6).map { makeRow("f\($0)") }
        let l = layout(items, showAll: true)
        XCTAssertEqual(l.compact.count, 5)
        XCTAssertEqual(l.hiddenActiveCount, 0)
    }

    func test_queuedRows_goToUpNext() {
        let items = [makeRow("q1", status: .queued), makeRow("run"), makeRow("q2", status: .queued)]
        let l = layout(items)
        XCTAssertEqual(l.upNext.map(\.filename), ["q1", "q2"])
        XCTAssertEqual(l.hero?.filename, "run")
    }

    func test_pausedFailedCancelledAndSeeding_goToLibrary() {
        let items = [
            makeRow("p", status: .paused),
            makeRow("f", status: .failed, error: "403"),
            makeRow("c", status: .cancelled),
            makeRow("s", status: .downloading, kind: .torrent, isSeeding: true),
            makeRow("ok", status: .completed),
        ]
        let l = layout(items)
        XCTAssertNil(l.hero)
        XCTAssertEqual(Set(libraryNames(l)), ["p", "f", "c", "s", "ok"])
    }

    func test_waitingRow_staysOnStage() {
        // The engine pauses a download when the network drops and says why.
        let items = [makeRow("w", status: .paused, error: "Waiting for network…"), makeRow("p", status: .paused)]
        let l = layout(items)
        XCTAssertEqual(l.hero?.filename, "w")
        XCTAssertEqual(libraryNames(l), ["p"])
    }

    func test_library_groupsByWhenTheDownloadFinished_notWhenItStarted() {
        // Started yesterday evening, finished this morning: it belongs under Today.
        var overnight = makeRow("overnight.iso", status: .completed,
                                createdAt: now.addingTimeInterval(-20 * 3600))
        overnight.completedAt = now.addingTimeInterval(-6 * 3600)
        let started = makeRow("never-finished.zip", status: .failed,
                              createdAt: now.addingTimeInterval(-20 * 3600))
        let l = layout([overnight, started])
        XCTAssertEqual(l.library.map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(l.library.first?.rows.map(\.filename), ["overnight.iso"])
        XCTAssertEqual(l.library.last?.rows.map(\.filename), ["never-finished.zip"],
                       "rows that never finished fall back to when they were added")
    }

    func test_library_groupsByDay_newestFirst_withTodayYesterdayWeekdayTitles() {
        let hour: TimeInterval = 3600, day: TimeInterval = 86_400
        let items = [
            makeRow("today-early", status: .completed, createdAt: now - 5 * hour),
            makeRow("today-late", status: .completed, createdAt: now - 1 * hour),
            makeRow("yesterday", status: .completed, createdAt: now - day),
            makeRow("monday", status: .completed, createdAt: now - 5 * day),      // Mon 11 Jan
            makeRow("old", status: .completed, createdAt: now - 20 * day),        // Sun 27 Dec 2026
        ]
        let l = layout(items)
        XCTAssertEqual(l.library.map(\.title), ["Today", "Yesterday", "Monday", "Dec 27, 2026"])
        XCTAssertEqual(l.library[0].rows.map(\.filename), ["today-late", "today-early"])
    }

    func test_stageIsEmpty_whenNothingActiveOrQueued() {
        XCTAssertTrue(layout([makeRow("done", status: .completed)]).stageIsEmpty)
        XCTAssertFalse(layout([makeRow("q", status: .queued)]).stageIsEmpty)
        XCTAssertTrue(layout([]).stageIsEmpty)
    }
}
