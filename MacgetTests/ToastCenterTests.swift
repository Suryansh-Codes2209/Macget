import XCTest
@testable import Macget

/// The completion toast: shows when a download finishes while the window is
/// open, stays 6 s, longer while hovered.
@MainActor
final class ToastCenterTests: XCTestCase {

    private func done(_ row: DownloadRowItem) -> DownloadRowItem {
        makeRow(row.filename, id: row.id, status: .completed, total: row.totalBytes, done: row.totalBytes ?? 0)
    }

    private func spin() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
    }

    func test_showsToast_whenARowBecomesCompleted() async {
        let center = ToastCenter(sleep: { _ in try? await Task.sleep(for: .seconds(60)) })
        let row = makeRow("moby-dick.epub", total: 1_200_000, done: 10)
        center.rowsChanged([row])
        XCTAssertNil(center.current)
        center.rowsChanged([done(row)])
        XCTAssertEqual(center.current?.title, "moby-dick.epub finished")
        XCTAssertEqual(center.current?.subtitle, "1.2 MB · tmp")
    }

    func test_noToast_forRowsAlreadyCompletedAtFirstCall() {
        let center = ToastCenter(sleep: { _ in try? await Task.sleep(for: .seconds(60)) })
        let old = makeRow("old.zip", status: .completed)
        center.rowsChanged([old])
        center.rowsChanged([old])
        XCTAssertNil(center.current)
    }

    /// The window asks before the engine has loaded the queue, so the first
    /// call sees an empty list; the history that arrives next must not toast.
    func test_emptyFirstCall_isNotTheBaseline() {
        let center = ToastCenter(sleep: { _ in try? await Task.sleep(for: .seconds(60)) })
        center.rowsChanged([])
        center.rowsChanged([makeRow("old.zip", status: .completed)])
        XCTAssertNil(center.current)
    }

    func test_dismissesAfterLifetime() async {
        let gate = Gate()
        let center = ToastCenter(sleep: { _ in await gate.wait() })
        let row = makeRow("a.zip")
        center.rowsChanged([row])
        center.rowsChanged([done(row)])
        XCTAssertNotNil(center.current)
        await gate.open()
        await spin()
        XCTAssertNil(center.current)
    }

    func test_hoverHoldsTheToast() async {
        let gate = Gate()
        let center = ToastCenter(sleep: { _ in await gate.wait() })
        let row = makeRow("a.zip")
        center.rowsChanged([row])
        center.rowsChanged([done(row)])
        center.setHovering(true)
        await gate.open()
        await spin()
        XCTAssertNotNil(center.current, "a hovered toast stays")
        center.setHovering(false)
        await spin()
        XCTAssertNil(center.current, "leaving restarts the clock, which here has already run out")
    }

    func test_newerCompletionReplacesTheCurrentToast() {
        let center = ToastCenter(sleep: { _ in try? await Task.sleep(for: .seconds(60)) })
        let a = makeRow("a.zip"), b = makeRow("b.zip")
        center.rowsChanged([a, b])
        center.rowsChanged([done(a), b])
        center.rowsChanged([done(a), done(b)])
        XCTAssertEqual(center.current?.title, "b.zip finished")
        center.dismiss()
        XCTAssertNil(center.current)
    }
}

/// A sleep the test releases by hand.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
