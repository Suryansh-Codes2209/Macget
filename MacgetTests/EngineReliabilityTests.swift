import XCTest
@testable import Macget

/// Records every state a coordinator reports, for tests that care about the
/// path (e.g. "never went through .failed"), not just the end state.
actor CoordinatorStateLog {
    private(set) var states: [Download] = []
    func add(_ d: Download) { states.append(d) }
    var last: Download? { states.last }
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
    private func drive(_ d: Download, dir: URL, maxAttemptsPerChunk: Int = 5,
                       timeout: TimeInterval = 60) async throws -> (Download, CoordinatorStateLog) {
        let log = CoordinatorStateLog()
        let c = DownloadCoordinator(download: d, session: session(),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            maxAttemptsPerChunk: maxAttemptsPerChunk,
            onStateChange: { await log.add($0) }, onSnapshot: { _ in })
        await c.start()
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            try await Task.sleep(for: .milliseconds(100))
            if let last = await log.last, last.status.isTerminal { break }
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
}
