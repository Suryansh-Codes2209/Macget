import XCTest
@testable import Macget

/// What a card or row says about a download: its pill, its rail, its meta.
final class RowPresentationTests: XCTestCase {

    func test_downloading_showsSpeedAndTimeLeft() {
        let p = RowPresentation.make(makeRow("ubuntu.iso", total: 1000, done: 620, speed: 24_100_000, eta: 70))
        XCTAssertEqual(p.pill, .downloading)
        XCTAssertEqual(p.rail, .running(0.62))
        XCTAssertEqual(p.primaryMeta, "24.1 MB/s")
        XCTAssertEqual(p.secondaryMeta, "1 min left")
        XCTAssertEqual(p.percentText, "62")
        XCTAssertTrue(p.isOnStage)
    }

    func test_timeLeft_readsInSecondsMinutesOrHours() {
        XCTAssertEqual(RowPresentation.timeLeft(6), "6 s left")
        XCTAssertEqual(RowPresentation.timeLeft(150), "3 min left")
        XCTAssertEqual(RowPresentation.timeLeft(5400), "1.5 h left")
    }

    func test_mediaMerging_isIndeterminate_withMergingPill() {
        let p = RowPresentation.make(makeRow("talk.mp4", kind: .media, total: 1000, done: 210, phase: .merging))
        XCTAssertEqual(p.pill, .merging)
        XCTAssertEqual(p.rail, .indeterminate)
        XCTAssertEqual(p.secondaryMeta, "joining audio + video")
        XCTAssertTrue(p.isOnStage)
    }

    func test_mediaPreparing_isIndeterminate() {
        let p = RowPresentation.make(makeRow("talk.mp4", kind: .media, total: nil, done: 0, phase: .preparing))
        XCTAssertEqual(p.pill, .preparing)
        XCTAssertEqual(p.rail, .indeterminate)
        XCTAssertEqual(p.secondaryMeta, "Preparing…")
    }

    func test_paused_usesPausedRail() {
        let p = RowPresentation.make(makeRow("llama.tar", status: .paused, total: 1000, done: 410))
        XCTAssertEqual(p.pill, .paused)
        XCTAssertEqual(p.rail, .paused(0.41))
        XCTAssertEqual(p.secondaryMeta, "Stopped at 41%")
        XCTAssertFalse(p.isOnStage)
    }

    func test_completed_isDone() {
        let p = RowPresentation.make(makeRow("xcode.xip", status: .completed, total: 7_100_000_000, done: 7_100_000_000))
        XCTAssertEqual(p.pill, .done)
        XCTAssertEqual(p.rail, .done)
        XCTAssertEqual(p.primaryMeta, "7.1 GB")
        XCTAssertFalse(p.isOnStage)
    }

    func test_failed_carriesTheErrorText() {
        let p = RowPresentation.make(makeRow("broken.zip", status: .failed, total: nil, error: "403 from mirror.example.net"))
        XCTAssertEqual(p.pill, .failed)
        XCTAssertEqual(p.secondaryMeta, "403 from mirror.example.net")
        XCTAssertEqual(p.primaryMeta, "—")
    }

    func test_seedingTorrent_showsRatio() {
        let p = RowPresentation.make(makeRow("debian-13-netinst", status: .downloading, kind: .torrent,
                                             total: 1000, done: 1000, uploadSpeed: 50_000,
                                             uploaded: 1400, isSeeding: true))
        XCTAssertEqual(p.pill, .seeding)
        XCTAssertEqual(p.secondaryMeta, "Torrent · ratio 1.4")
        XCTAssertEqual(p.rail, .done)
        XCTAssertFalse(p.isOnStage)
    }

    func test_waitingText_makesWaitingPill_andKeepsRowOnStage() {
        let p = RowPresentation.make(makeRow("w.iso", status: .paused, total: 1000, done: 300,
                                             error: "Waiting to retry…"))
        XCTAssertEqual(p.pill, .waiting("Waiting to retry…"))
        XCTAssertEqual(p.rail, .paused(0.3))
        XCTAssertEqual(p.secondaryMeta, "Waiting to retry…")
        XCTAssertTrue(p.isOnStage)
    }

    func test_completedRow_withStaleWaitingText_isNotWaiting() {
        let p = RowPresentation.make(makeRow("w.iso", status: .completed, total: 10, done: 10,
                                             error: "Waiting for network…"))
        XCTAssertEqual(p.pill, .done)
        XCTAssertFalse(p.isOnStage)
    }

    func test_portClosed_addsNote_onlyForTorrents() {
        let torrent = makeRow("t", kind: .torrent, total: 100, done: 10)
        XCTAssertEqual(RowPresentation.make(torrent, portNote: .closed).notes, ["Port closed: fewer peers"])
        XCTAssertEqual(RowPresentation.make(torrent, portNote: .open).notes, [])
        XCTAssertEqual(RowPresentation.make(torrent, portNote: .unknown).notes, [])
        XCTAssertEqual(RowPresentation.make(makeRow("h.zip"), portNote: .closed).notes, [])
    }

    func test_unknownSize_hasNoPercent() {
        let p = RowPresentation.make(makeRow("stream.bin", total: nil, done: 5_000_000, speed: 1_000_000))
        XCTAssertNil(p.percentText)
        XCTAssertEqual(p.rail, .indeterminate)
        XCTAssertEqual(p.pill, .downloading)
    }
}
