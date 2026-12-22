import XCTest
@testable import Macget

/// Records every state a coordinator reports, for tests that care about the
/// path (e.g. "never went through .failed"), not just the end state.
actor CoordinatorStateLog {
    private(set) var states: [Download] = []
    func add(_ d: Download) { states.append(d) }
    var last: Download? { states.last }
}

/// A server that ignores Range (no `Accept-Ranges`, GET always 200 with the
/// whole body). The first `dropFirst` GETs die mid-body with a connection loss.
final class NoRangeFlakyURLProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var dropFirst = 0
    nonisolated(unsafe) static let tally = RequestTally()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let headers = ["Content-Length": String(Self.body.count)]
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        if request.httpMethod == "HEAD" {
            Self.tally.recordHead()
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.tally.recordGet()
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if Self.tally.getCount <= Self.dropFirst {
            client?.urlProtocol(self, didLoad: Self.body.prefix(Self.body.count / 3))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// First HEAD advertises Range + an ETag; every ranged GET answers 200 (the
/// file "changed"), which triggers the coordinator's restart-from-scratch.
/// Later HEADs answer only after `laterHeadDelay`, holding the restart in its
/// probe so a pause can land there.
final class ValidatorChangeURLProtocol: URLProtocol {
    nonisolated(unsafe) static let tally = RequestTally()
    nonisolated(unsafe) static var laterHeadDelay: TimeInterval = 3

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let total = 1_000_000
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Length": String(total), "Accept-Ranges": "bytes", "ETag": "\"v1\""])!
        if request.httpMethod == "HEAD" {
            Self.tally.recordHead()
            let delay = Self.tally.headCount == 1 ? 0 : Self.laterHeadDelay
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        Self.tally.recordGet()
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Every ranged GET fails with "cancelled", although nobody cancelled it.
final class SpuriousCancelURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.httpMethod == "HEAD" else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Length": "1000000", "Accept-Ranges": "bytes"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Coordinator-level reliability tests: transient failures must not fail a
/// download. Reuses `PacedRangeURLProtocol` (EndgameStressTests) as the server.
final class EngineReliabilityTests: XCTestCase {

    override func setUp() {
        super.setUp()
        PacedRangeURLProtocol.failProbability = 0
        PacedRangeURLProtocol.refuseProbability = 0
        PacedRangeURLProtocol.blips = []
        PacedRangeURLProtocol.sliceDelay = 0.001
        PacedRangeURLProtocol.failRequestNumber = -1
        PacedRangeURLProtocol.counter.reset()
    }

    override func tearDown() {
        PacedRangeURLProtocol.failProbability = 0
        PacedRangeURLProtocol.sliceDelay = 0.004
        PacedRangeURLProtocol.silentUntil = nil
        super.tearDown()
    }

    private func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [PacedRangeURLProtocol.self]
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-rel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Starts a coordinator and waits (up to `timeout`) for a terminal state.
    private func drive(_ d: Download, dir: URL, maxAttemptsPerChunk: Int = 5, stallTimeout: TimeInterval = 30,
                       timeout: TimeInterval = 60,
                       until done: @escaping (Download) -> Bool = { $0.status.isTerminal }) async throws -> (Download, CoordinatorStateLog) {
        let log = CoordinatorStateLog()
        let c = DownloadCoordinator(download: d, session: session(),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            maxAttemptsPerChunk: maxAttemptsPerChunk,
            stallTimeout: stallTimeout,
            onStateChange: { await log.add($0) }, onSnapshot: { _ in })
        await c.start()
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            try await Task.sleep(for: .milliseconds(100))
            if let last = await log.last, done(last) { break }
        }
        let out = await c.currentDownload
        await c.pause()
        return (out, log)
    }

    // MARK: 1B — attempts reset on progress / split / resume

    /// Every request drops partway through, but each one moves bytes. A piece
    /// that keeps progressing must never hit the attempt cap — even when it
    /// carries a large historical count from earlier sessions.
    func test_progressingPieceWithManyHistoricalErrorsCompletes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let total: Int64 = 4 * 1024 * 1024
        PacedRangeURLProtocol.totalBytes = total
        PacedRangeURLProtocol.failProbability = 1.0
        let half = total / 2
        try Data(count: Int(total)).write(to: dir.appendingPathComponent(".big.bin.macget-partial"))
        let d = Download(url: URL(string: "https://rel.example.com/big.bin")!, destinationFolder: dir, filename: "big.bin",
                         totalBytes: total, threadCount: 2, supportsRange: true,
                         chunks: [Chunk(startByte: 0, endByte: half - 1, attempts: 100),
                                  Chunk(startByte: half, endByte: total - 1, attempts: 100)])
        // maxAttemptsPerChunk 1 → hard cap of 5 attempts per piece.
        let (out, _) = try await drive(d, dir: dir, maxAttemptsPerChunk: 1, timeout: 90)
        XCTAssertEqual(out.status, .completed, "progressing piece hit the attempt cap: \(out.error ?? "nil")")
    }

    func test_splitHalvesStartWithZeroAttempts() {
        let chunk = Chunk(startByte: 0, endByte: 16 * 1024 * 1024 - 1, bytesWritten: 1024, attempts: 20)
        let decision = ChunkSplitter.nextSplit(chunks: [chunk])
        XCTAssertEqual(decision?.shrunken.attempts, 0)
        XCTAssertEqual(decision?.newChunk.attempts, 0)
    }

    // MARK: 1C — stall watchdog waits and retries instead of failing

    /// A link that stays silent through every stall restart parks the download
    /// in a waiting state with "Waiting to retry" text — it never fails.
    func test_exhaustedStallRestartsWaitInsteadOfFailing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        PacedRangeURLProtocol.totalBytes = 4 * 1024 * 1024
        PacedRangeURLProtocol.silentUntil = .distantFuture
        let d = Download(url: URL(string: "https://rel.example.com/stall.bin")!, destinationFolder: dir,
                         filename: "stall.bin", threadCount: 2)
        let (out, log) = try await drive(d, dir: dir, stallTimeout: 0.5, timeout: 20,
                                         until: { $0.status.isTerminal || $0.status == .paused })
        let states = await log.states.map(\.status)
        XCTAssertFalse(states.contains(.failed), "stall failed the download: \(states)")
        XCTAssertEqual(out.status, .paused)
        XCTAssertTrue(out.error?.contains("Waiting to retry") == true, "no waiting text: \(out.error ?? "nil")")
    }

    /// Through the engine: a stalled download waits, then retries on its own
    /// and completes once the link comes back.
    func test_engineRetriesStalledDownloadAutomatically() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        PacedRangeURLProtocol.totalBytes = 4 * 1024 * 1024
        PacedRangeURLProtocol.silentUntil = Date().addingTimeInterval(4)
        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        let engine = DownloadEngine(store: store, settings: AppSettings(defaultDestination: dir),
                                    session: session(), stallTimeout: 0.5, stallRetryDelays: [1])
        let id = await engine.add(url: URL(string: "https://rel.example.com/auto.bin")!, destinationFolder: dir,
                                  filename: "auto.bin", threadCount: 2)
        var seen: [DownloadStatus] = []
        var waitingTextSeen = false
        for _ in 0..<300 {
            try await Task.sleep(for: .milliseconds(100))
            guard let d = await engine.currentDownloads().first(where: { $0.id == id }) else { continue }
            if seen.last != d.status { seen.append(d.status) }
            if d.error?.contains("Waiting to retry") == true { waitingTextSeen = true }
            if d.status.isTerminal { break }
        }
        await engine.suspendAllForShutdown()
        XCTAssertFalse(seen.contains(.failed), "stall failed the download: \(seen)")
        XCTAssertTrue(waitingTextSeen, "never showed waiting text: \(seen)")
        XCTAssertEqual(seen.last, .completed, "never retried: \(seen)")
    }

    // MARK: Single-stream (no Range) retries

    /// A server without Range support can't resume mid-file, but one dropped
    /// connection must still not fail the download: retry from byte 0.
    func test_singleStreamRetriesTransientDropFromZero() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        NoRangeFlakyURLProtocol.body = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        NoRangeFlakyURLProtocol.dropFirst = 2
        NoRangeFlakyURLProtocol.tally.reset()
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [NoRangeFlakyURLProtocol.self]
        let log = CoordinatorStateLog()
        let coord = DownloadCoordinator(
            download: Download(url: URL(string: "https://norange.example.com/f.bin")!, destinationFolder: dir, filename: "f.bin"),
            session: URLSession(configuration: c),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            onStateChange: { await log.add($0) }, onSnapshot: { _ in })
        await coord.start()
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(100))
            if let last = await log.last, last.status.isTerminal { break }
        }
        let out = await coord.currentDownload
        XCTAssertEqual(out.status, .completed, "single-stream blip failed the download: \(out.error ?? "nil")")
        XCTAssertEqual(NoRangeFlakyURLProtocol.tally.getCount, 3)
        XCTAssertEqual(try? Data(contentsOf: dir.appendingPathComponent("f.bin")), NoRangeFlakyURLProtocol.body)
    }

    // MARK: restartFromScratch honours a pause

    /// A pause that lands while the validator-change restart is re-probing
    /// surfaces as `URLError.cancelled`; that is a pause, not a failure.
    func test_pauseDuringRestartFromScratchIsNotAFailure() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        ValidatorChangeURLProtocol.tally.reset()
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [ValidatorChangeURLProtocol.self]
        let log = CoordinatorStateLog()
        let coord = DownloadCoordinator(
            download: Download(url: URL(string: "https://changed.example.com/f.bin")!, destinationFolder: dir,
                               filename: "f.bin", threadCount: 1),
            session: URLSession(configuration: c),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            onStateChange: { await log.add($0) }, onSnapshot: { _ in })
        await coord.start()
        for _ in 0..<50 where ValidatorChangeURLProtocol.tally.headCount < 2 {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(ValidatorChangeURLProtocol.tally.headCount, 2, "precondition: restart never re-probed")
        await coord.pause()
        let states = await log.states.map(\.status)
        let out = await coord.currentDownload
        XCTAssertFalse(states.contains(.failed), "pause during restart reported a failure: \(states)")
        XCTAssertEqual(out.status, .paused)
    }

    // MARK: Resume disk-space pre-check

    /// A resume only needs room for what's left, not the whole file again —
    /// the partial already holds the rest.
    /// A "cancelled" error nobody asked for used to end the run without changing
    /// the status: the row read "Downloading" forever with no connections.
    func test_unexpectedCancelledErrorDoesNotLeaveTheDownloadHanging() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpuriousCancelURLProtocol.self]
        let ended = expectation(description: "terminal")
        let coordinator = DownloadCoordinator(
            download: Download(url: URL(string: "https://cancel.example.com/f.bin")!, destinationFolder: dir, filename: "f.bin"),
            session: URLSession(configuration: config),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            onStateChange: { if $0.status.isTerminal { ended.fulfill() } },
            onSnapshot: { _ in }
        )
        await coordinator.start()
        await fulfillment(of: [ended], timeout: 5)
        let status = await coordinator.currentDownload.status
        XCTAssertEqual(status, .failed)
    }

    func test_resumeDiskPrecheckCountsOnlyRemainingBytes() {
        let gb: Int64 = 1_000_000_000
        XCTAssertNil(DownloadCoordinator.preflightDiskShortfall(total: 10 * gb, alreadyWritten: 9 * gb, available: 2 * gb))
        XCTAssertEqual(DownloadCoordinator.preflightDiskShortfall(total: 10 * gb, alreadyWritten: 2 * gb, available: 2 * gb), 8 * gb)
        XCTAssertEqual(DownloadCoordinator.preflightDiskShortfall(total: 10 * gb, alreadyWritten: 0, available: 2 * gb), 10 * gb)
    }

    // MARK: pauseAll

    /// Pausing the running download frees its slot mid-loop; that must not
    /// start the next queued one before pauseAll reaches it.
    func test_pauseAllLeavesNothingRunning() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        PacedRangeURLProtocol.totalBytes = 32 * 1024 * 1024
        PacedRangeURLProtocol.sliceDelay = 0.02
        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        let engine = DownloadEngine(store: store,
                                    settings: AppSettings(defaultDestination: dir, maxConcurrentDownloads: 1),
                                    session: session())
        var ids: [UUID] = []
        for name in ["a.bin", "b.bin", "c.bin"] {
            ids.append(await engine.add(url: URL(string: "https://rel.example.com/\(name)")!, destinationFolder: dir,
                                        filename: name, threadCount: 2))
        }
        for _ in 0..<50 {
            if await engine.currentDownloads().first?.status == .downloading { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        await engine.pauseAll()
        try await Task.sleep(for: .seconds(2))
        let statuses = await engine.currentDownloads().map(\.status)
        await engine.suspendAllForShutdown()
        XCTAssertEqual(statuses, [.paused, .paused, .paused])
    }
}
