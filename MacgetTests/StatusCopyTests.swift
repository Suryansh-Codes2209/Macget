import XCTest
@testable import Macget

/// "Needs a look" says what happened, what MacGet is doing and what you can do,
/// in plain words. Technical detail is kept for the secondary Details only.
final class StatusCopyTests: XCTestCase {

    private func copy(_ row: DownloadRowItem, _ reason: NeedsLookReason) -> StatusCopy {
        StatusCopy.make(NeedsLookItem(row: row, reason: reason))
    }

    func test_stalled_waitsAndOffersTryNow() {
        let row = makeRow("llama.tar", status: .paused, total: 18_000_000_000, done: 7_400_000_000,
                          error: "Waiting to retry — no data received.")
        let c = copy(row, .waiting("Waiting to retry — no data received."))
        XCTAssertEqual(c.status, "Waiting")
        XCTAssertEqual(c.tone, .waiting)
        XCTAssertEqual(c.message, "Nothing is coming through from this website right now. MacGet keeps trying on its own, and the 7.4 GB you already have is safe.")
        XCTAssertEqual(c.doing, "MacGet will try again on its own")
        XCTAssertEqual(c.primary, .tryNow)
        XCTAssertEqual(c.secondary, .pause)
        XCTAssertEqual(c.detail, "Waiting to retry — no data received.")
    }

    func test_offline_waitsForTheInternet() {
        let row = makeRow("a.zip", status: .paused, done: 0, error: "Waiting for network…")
        let c = copy(row, .waiting("Waiting for network…"))
        XCTAssertEqual(c.status, "Waiting for internet")
        XCTAssertEqual(c.message, "Your Mac isn’t connected to the internet right now. MacGet will carry on by itself when it’s back.")
        XCTAssertEqual(c.primary, .tryNow)
    }

    func test_refusedLink_asksForANewLink_andKeepsTheCodeInDetails() {
        let c = copy(makeRow("broken.zip", status: .failed), .failed("Server returned HTTP 403."))
        XCTAssertEqual(c.status, "Couldn’t download")
        XCTAssertEqual(c.tone, .problem)
        XCTAssertEqual(c.message, "The server refused this link. It may have expired. Paste a new link and MacGet will try again.")
        XCTAssertEqual(c.primary, .pasteNewLink)
        XCTAssertEqual(c.secondary, .remove)
        XCTAssertEqual(c.detail, "Server returned HTTP 403.")
        XCTAssertFalse(c.message.contains("403"))
    }

    func test_missingFile_isAlsoANewLinkProblem() {
        XCTAssertEqual(copy(makeRow("x", status: .failed), .failed("Unexpected HTTP status 404.")).primary, .pasteNewLink)
    }

    func test_diskFull_saysMakeRoom() {
        let c = copy(makeRow("x", status: .failed), .failed("Not enough disk space. Need 10 bytes, have 2."))
        XCTAssertEqual(c.status, "Not enough space")
        XCTAssertEqual(c.primary, .tryNow)
        XCTAssertEqual(StatusCopy.title(.tryNow, for: c), "Try again")
    }

    func test_password_saysSignIn() {
        let c = copy(makeRow("x", status: .failed), .failed("This download requires a username and password."))
        XCTAssertEqual(c.status, "Needs a password")
        XCTAssertEqual(c.primary, .tryNow)
    }

    func test_proxyPassword_saysItIsTheProxy() {
        let c = copy(makeRow("x", status: .failed), .failed("Proxy authentication required."))
        XCTAssertEqual(c.status, "Needs a password")
        XCTAssertTrue(c.message.contains("proxy"), c.message)
        XCTAssertEqual(c.primary, .tryNow)
    }

    func test_unknownFailure_isGenericButHonest() {
        let c = copy(makeRow("x", status: .failed), .failed("Chunk not found in download."))
        XCTAssertEqual(c.status, "Couldn’t download")
        XCTAssertEqual(c.message, "Something went wrong while downloading this file. Try again, or paste a new link if it keeps happening.")
        XCTAssertEqual(c.primary, .tryNow)
        XCTAssertEqual(c.secondary, .remove)
    }

    func test_hostLimited_explainsAndShowsProgress() {
        let row = makeRow("sdk.pkg", total: 2_000_000_000, done: 800_000_000, speed: 6_800_000, eta: 176)
        let c = copy(row, .hostLimited(.learnedHostCap))
        XCTAssertEqual(c.status, "Downloading slowly")
        XCTAssertEqual(c.tone, .info)
        XCTAssertEqual(c.message, "This website limits how fast you can download from it. MacGet is going as fast as it allows.")
        XCTAssertEqual(c.doing, "6.8 MB/s · about 3 min left")
        XCTAssertEqual(c.primary, .forgetLimit)
        XCTAssertEqual(c.secondary, .details)
        XCTAssertEqual(c.detail, ThreadLimitReason.learnedHostCap.displayText)
    }

    func test_demotedThisSession_hasNothingToForget() {
        let c = copy(makeRow("x"), .hostLimited(.demoted))
        XCTAssertNil(c.primary)
        XCTAssertEqual(c.secondary, .details)
    }

    func test_torrentPortClosed_offersLearnHow() {
        var row = makeRow("Sintel 4K (torrent)", kind: .torrent, total: nil)
        row.torrentPortStatus = .closedNoMapping
        let c = copy(row, .torrentPortClosed)
        XCTAssertEqual(c.status, "Getting torrent info…")
        XCTAssertEqual(c.message, "MacGet can’t reach other people sharing this file very well, so it may be slow. You can fix this with port forwarding.")
        XCTAssertEqual(c.primary, .learnHow)
        XCTAssertEqual(c.secondary, .pause)
        var known = row
        known = makeRow("Sintel", kind: .torrent, total: 4_000_000_000)
        XCTAssertEqual(copy(known, .torrentPortClosed).status, "May be slow")
    }

    func test_actionTitles() {
        let c = copy(makeRow("x"), .torrentPortClosed)
        XCTAssertEqual(StatusCopy.title(.tryNow, for: copy(makeRow("x", status: .paused), .waiting("Waiting for network…"))), "Try now")
        XCTAssertEqual(StatusCopy.title(.pause, for: c), "Pause")
        XCTAssertEqual(StatusCopy.title(.remove, for: c), "Remove")
        XCTAssertEqual(StatusCopy.title(.pasteNewLink, for: c), "Paste new link")
        XCTAssertEqual(StatusCopy.title(.learnHow, for: c), "Learn how")
        XCTAssertEqual(StatusCopy.title(.forgetLimit, for: c), "Forget limit")
        XCTAssertEqual(StatusCopy.title(.details, for: c), "Details")
    }
}
