import XCTest
@testable import Macget

/// `DownloadEngine`'s queue around a scripted Rust engine.
final class DownloadQueueTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func engine(_ downloads: ScriptedDownloads, settings: AppSettings, links: [NetworkLink] = [],
                        stallRetryDelays: [TimeInterval] = [1]) -> DownloadEngine {
        DownloadEngine(store: DownloadStore(fileURL: dir.appendingPathComponent("queue.json")), settings: settings,
                       startSession: downloads.start, linkProvider: StubLinkProvider(links), stallRetryDelays: stallRetryDelays)
    }

    private func add(_ name: String, to engine: DownloadEngine) async -> UUID {
        await engine.add(url: URL(string: "https://example.com/\(name)")!, destinationFolder: dir, filename: name, threadCount: 2)
    }

    private func wait(_ what: String, _ check: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out: \(what)")
        throw CancellationError()
    }

    /// A download being probed is still `.queued`, and the scheduler picks by
    /// status. Running it again in that window used to start a second job, and
    /// the two raced for one partial file.
    func test_aDownloadBeingProbedIsNotStartedTwice() async throws {
        let downloads = ScriptedDownloads(probeDelay: 0.5)
        let engine = engine(downloads, settings: AppSettings(defaultDestination: dir, maxConcurrentDownloads: 3))
        _ = await add("movie.bin", to: engine)
        try await wait("the start") { downloads.specs.count == 1 }
        // Pausing an unknown id does nothing but run the scheduler again.
        await engine.pause(UUID())
        try await wait("the end") { await engine.currentDownloads().first?.status.isTerminal == true }
        let rows = await engine.currentDownloads()
        XCTAssertEqual(rows.first?.status, .completed, rows.first?.error ?? "")
        XCTAssertEqual(downloads.specs.count, 1)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("movie.bin")), downloads.body)
        await engine.suspendAllForShutdown()
    }

    /// A stalled download waits, then retries on its own.
    func test_aStalledDownloadIsRetriedAutomatically() async throws {
        let downloads = ScriptedDownloads(answers: [.stall])
        let engine = engine(downloads, settings: AppSettings(defaultDestination: dir))
        let id = await add("auto.bin", to: engine)
        try await wait("the wait") { await engine.currentDownloads().first?.error?.contains("Waiting to retry") == true }
        let waiting = await engine.currentDownloads().first?.status
        XCTAssertEqual(waiting, .paused)
        try await wait("the retry") { await engine.currentDownloads().first { $0.id == id }?.status == .completed }
        XCTAssertEqual(downloads.specs.count, 2)
        await engine.suspendAllForShutdown()
    }

    /// Pausing the running download frees its slot mid-loop; that must not
    /// start the next queued one before pauseAll reaches it.
    func test_pauseAllLeavesNothingRunning() async throws {
        let downloads = ScriptedDownloads(then: .hang)
        let engine = engine(downloads, settings: AppSettings(defaultDestination: dir, maxConcurrentDownloads: 1))
        for name in ["a.bin", "b.bin", "c.bin"] { _ = await add(name, to: engine) }
        try await wait("the first") { await engine.currentDownloads().first?.status == .downloading }
        await engine.pauseAll()
        try await Task.sleep(for: .seconds(1))
        let statuses = await engine.currentDownloads().map(\.status)
        XCTAssertEqual(statuses, [.paused, .paused, .paused])
        XCTAssertEqual(downloads.specs.count, 1)
        await engine.suspendAllForShutdown()
    }

    /// `ProxyRoute` reads this Mac's settings, and links aren't used through a
    /// proxy, so with one set there is nothing to see here.
    func test_combinedLinksReachTheEngine() async throws {
        let route = await ProxyRoute.resolve(for: URL(string: "https://example.com/big.bin")!, settings: AppSettings())
        try XCTSkipIf(route?.hops != [.direct], "this Mac uses a proxy")
        var settings = AppSettings(defaultDestination: dir)
        settings.bonding = BondingSettings(enabled: true)
        let downloads = ScriptedDownloads()
        let engine = engine(downloads, settings: settings, links: [StubLinkProvider.wifi, StubLinkProvider.tether])
        _ = await add("big.bin", to: engine)
        try await wait("the start") { downloads.specs.count == 1 }
        XCTAssertEqual(downloads.specs.first?.links, [RustLink(id: "en0", default: true), RustLink(id: "en7", default: false)])
        await engine.suspendAllForShutdown()
    }

    /// A resume only needs room for what's left: the partial holds the rest.
    func test_resumeDiskPrecheckCountsOnlyRemainingBytes() {
        let gb: Int64 = 1_000_000_000
        XCTAssertNil(DownloadFiles.preflightDiskShortfall(total: 10 * gb, alreadyWritten: 9 * gb, available: 2 * gb))
        XCTAssertEqual(DownloadFiles.preflightDiskShortfall(total: 10 * gb, alreadyWritten: 2 * gb, available: 2 * gb), 8 * gb)
        XCTAssertEqual(DownloadFiles.preflightDiskShortfall(total: 10 * gb, alreadyWritten: 0, available: 2 * gb), 10 * gb)
    }
}
