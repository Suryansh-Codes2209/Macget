import XCTest
@testable import Macget

/// The numbers on the Downloads page, said the way a person would say them.
final class PlainLanguageTests: XCTestCase {

    func test_timeLeft_isRoundedAndPlain() {
        XCTAssertEqual(PlainTime.left(20), "Less than a minute")
        XCTAssertEqual(PlainTime.left(57), "About 1 min")
        XCTAssertEqual(PlainTime.left(122), "About 2 min")
        XCTAssertEqual(PlainTime.left(59 * 60), "About 59 min")
        XCTAssertEqual(PlainTime.left(3600 + 20 * 60), "About 1 h 20 min")
        XCTAssertEqual(PlainTime.left(3 * 3600), "About 3 h")
        XCTAssertEqual(PlainTime.left(-1), nil)
        XCTAssertEqual(PlainTime.left(.infinity), nil)
    }

    func test_inlineTimeLeft_isLowercaseWithLeft() {
        XCTAssertEqual(PlainTime.inline(122), "about 2 min left")
        XCTAssertEqual(PlainTime.inline(10), "less than a minute left")
    }

    func test_progress_sharesTheUnitWhenItCan() {
        XCTAssertEqual(PlainBytes.progress(3_870_000_000, of: 6_250_000_000), "3.87 of 6.25 GB")
        XCTAssertEqual(PlainBytes.progress(870_000_000, of: 6_250_000_000), "870 MB of 6.25 GB")
        XCTAssertEqual(PlainBytes.progress(870_000_000, of: nil), "870 MB so far")
    }

    func test_figures_forARunningDownload() {
        let row = makeRow("u.iso", total: 6_250_000_000, done: 3_880_000_000, speed: 41_600_000, eta: 57)
        let f = DownloadFigures.make(row)
        XCTAssertEqual(f.percent, "62%")
        XCTAssertEqual(f.speed, "41.6 MB/s")
        XCTAssertEqual(f.left, "About 1 min")
        XCTAssertEqual(f.size, "3.88 of 6.25 GB")
        XCTAssertEqual(f.rowMeta, "41.6 MB/s · about 1 min left")
        XCTAssertNil(f.phase)
    }

    func test_figures_forMergingMedia_sayWhatIsHappening() {
        let row = makeRow("k.mp4", kind: .media, total: 100, done: 100, speed: 0, phase: .merging)
        let f = DownloadFigures.make(row)
        XCTAssertEqual(f.phase, "Joining the sound and picture…")
        XCTAssertEqual(f.rowMeta, "Joining the sound and picture…")
        XCTAssertTrue(f.isIndeterminate)
    }

    func test_figures_unknownSize_hasNoPercent() {
        let row = makeRow("s", total: nil, done: 5_000_000, speed: 1_000_000)
        let f = DownloadFigures.make(row)
        XCTAssertNil(f.percent)
        XCTAssertEqual(f.size, "5 MB so far")
        XCTAssertTrue(f.isIndeterminate)
    }

    func test_figures_stalledButRunning_saysStarting() {
        let row = makeRow("s", total: 1_000_000, done: 0, speed: 0)
        XCTAssertEqual(DownloadFigures.make(row).rowMeta, "Starting…")
    }

    func test_figures_paused() {
        let row = makeRow("p", status: .paused, total: 1_000, done: 410)
        XCTAssertEqual(DownloadFigures.make(row).rowMeta, "Paused at 41%")
    }

    func test_source_mentionsHostAndLinks() {
        let wifi = LinkStat(linkID: "en0", displayName: "Wi-Fi", kind: .wifi, speedBytesPerSec: 1,
                            bytesThisSession: 1, activeConnections: 1, status: .active, isEstimate: false)
        let phone = LinkStat(linkID: "en7", displayName: "iPhone USB", kind: .tethered, speedBytesPerSec: 1,
                             bytesThisSession: 1, activeConnections: 1, status: .active, isEstimate: false)
        let row = makeRow("u.iso", url: "https://releases.ubuntu.com/u.iso", links: [wifi, phone])
        XCTAssertEqual(DownloadFigures.source(row), "From releases.ubuntu.com · Using Wi-Fi + iPhone")
        XCTAssertEqual(DownloadFigures.source(makeRow("x", url: "https://a.org/x")), "From a.org")
        XCTAssertEqual(DownloadFigures.source(makeRow("t", kind: .torrent)), "Torrent")
    }

    func test_linkName_dropsTheTransportSuffix() {
        XCTAssertEqual(PlainLinks.shortName("iPhone USB"), "iPhone")
        XCTAssertEqual(PlainLinks.shortName("Wi-Fi"), "Wi-Fi")
        XCTAssertEqual(PlainLinks.longName("iPhone USB"), "iPhone (USB)")
    }
}

final class FinishedTimeTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let locale = Locale(identifier: "en_US")
    private var now: Date { cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 15))! }

    /// The formatter puts a narrow no-break space before AM/PM.
    private func finished(_ d: Date) -> String {
        PlainTime.finished(d, now: now, calendar: cal, locale: locale).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    func test_today_showsTimeOnly() {
        let d = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 14, minute: 2))!
        XCTAssertEqual(finished(d), "2:02 PM")
    }

    func test_yesterday_showsTimeOnly_becauseTheGroupSaysYesterday() {
        let d = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 21, minute: 30))!
        XCTAssertEqual(finished(d), "9:30 PM")
    }

    func test_earlier_showsDayAndMonth() {
        let d = cal.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 9))!
        XCTAssertEqual(finished(d), "Dec 13")
    }

    func test_earlierInAnotherYear_addsTheYear() {
        let d = cal.date(from: DateComponents(year: 2025, month: 11, day: 2, hour: 9))!
        XCTAssertEqual(finished(d), "Nov 2, 2025")
    }
}
