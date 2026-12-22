import XCTest
@testable import Macget

/// A session the test plays by hand. Like the real one, `cancel` ends it with
/// `stopped`, carrying the pieces the test says are on disk.
private final class ScriptedSession: RustSessionHandle, @unchecked Sendable {
    let events: AsyncStream<RustEvent>
    private let continuation: AsyncStream<RustEvent>.Continuation
    private let lock = NSLock()
    private var _commands: [RustCommand] = []
    private var _spec: RustSpec?
    private var ended = false
    let piecesAtCancel: [RustPiece]

    init(piecesAtCancel: [RustPiece] = []) {
        self.piecesAtCancel = piecesAtCancel
        (events, continuation) = AsyncStream.makeStream(of: RustEvent.self)
    }

    var commands: [RustCommand] { lock.withLock { _commands } }
    var spec: RustSpec? { lock.withLock { _spec } }
    func started(_ spec: RustSpec) { lock.withLock { _spec = spec } }

    func emit(_ event: RustEvent) {
        guard lock.withLock({ if ended { return false }; ended = event.isTerminal; return true }) else { return }
        continuation.yield(event)
        if event.isTerminal { continuation.finish() }
    }

    func send(_ command: RustCommand) -> Bool {
        lock.withLock { _commands.append(command) }
        if command == .cancel { emit(.stopped(pieces: piecesAtCancel)) }
        return true
    }
}

final class RustDownloadJobTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-rustjob-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private actor Log {
        var states: [Download] = []
        var snapshots: [DownloadSnapshot] = []
        var asked: [String] = []
        func state(_ d: Download) { states.append(d) }
        func snapshot(_ s: DownloadSnapshot) { snapshots.append(s) }
        func ask(_ what: String) { asked.append(what) }
    }

    private let log = Log()

    private func download(_ name: String = "f.bin", chunks: [Chunk] = [], total: Int64? = nil, etag: String? = nil) -> Download {
        Download(url: URL(string: "https://example.com/\(name)")!, destinationFolder: dir, filename: name,
                 totalBytes: total, etag: etag, supportsRange: total != nil, chunks: chunks)
    }

    private func job(_ d: Download, _ session: ScriptedSession) -> RustDownloadJob {
        RustDownloadJob(
            download: d,
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            startSession: { session.started($0); return session },
            onStateChange: { [log] in await log.state($0) },
            onSnapshot: { [log] in await log.snapshot($0) },
            onAuthRequired: { [log] in await log.ask("auth") },
            onStalled: { [log] in await log.ask("stalled") }
        )
    }

    private func probed(total: Int64? = 100, ranges: Bool = true, disposition: String? = nil, type: String? = nil) -> RustEvent {
        .probed(.init(total: total, ranges: ranges, etag: "\"v1\"", lastModified: nil,
                      contentDisposition: disposition, contentType: type, protocol: "h2"))
    }

    private func progress(_ pieces: [RustPiece], workers: Int = 2, limitedBy: RustEvent.LimitedBy = .userSetting) -> RustEvent {
        .progress(.init(bytes: pieces.reduce(0) { $0 + $1.written }, total: 100, pieces: pieces,
                        workers: workers, cap: 8, limitedBy: limitedBy, protocol: "h2"))
    }

    private let half = [RustPiece(id: 1, start: 0, end: 49, written: 50, active: false),
                        RustPiece(id: 2, start: 50, end: 99, written: 10, active: true)]

    private func state(_ status: DownloadStatus, line: UInt = #line) async throws -> Download {
        for _ in 0..<250 {
            if let last = await log.states.last, last.status == status { return last }
            try await Task.sleep(for: .milliseconds(20))
        }
        let seen = await log.states.map(\.status)
        XCTFail("never reached \(status); saw \(seen)", line: line)
        throw CancellationError()
    }

    private func eventually(_ what: String, line: UInt = #line, _ check: () async -> Bool) async throws {
        for _ in 0..<250 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out: \(what)", line: line)
        throw CancellationError()
    }

    private func writePartial(_ d: Download, size: Int = 100) throws {
        try Data(repeating: 7, count: size).write(to: d.partialFileURL)
    }

    // MARK: Finishing

    func test_probeNamesTheFileThenDoneMovesIt() async throws {
        let session = ScriptedSession()
        let job = job(download("x"), session)
        await job.start()
        session.emit(probed(disposition: "attachment; filename=\"Real Name.pdf\""))
        let running = try await state(.downloading)
        XCTAssertEqual(running.filename, "Real Name.pdf")
        XCTAssertEqual(running.totalBytes, 100)
        XCTAssertEqual(running.etag, "\"v1\"")
        XCTAssertEqual(session.commands, [.begin(partialPath: running.partialFileURL.path)])

        try writePartial(running)
        session.emit(progress(half))
        try await eventually("a snapshot") { await self.log.snapshots.contains { $0.bytesDownloaded == 60 } }
        let inspection = await job.inspectionSnapshot()
        XCTAssertEqual(inspection.segments.map(\.isActive), [false, true])

        session.emit(.done(bytes: 100))
        let done = try await state(.completed)
        XCTAssertEqual(done.bytesDownloaded, 100)
        XCTAssertEqual(done.chunks.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Real Name.pdf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: running.partialFileURL.path))
    }

    func test_wrongChecksumFailsAndKeepsThePartial() async throws {
        let session = ScriptedSession()
        var d = download()
        d.expectedChecksum = String(repeating: "0", count: 64)
        d.checksumAlgorithm = .sha256
        let job = job(d, session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        try writePartial(d)
        session.emit(.done(bytes: 100))
        _ = try await state(.failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.partialFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.destinationURL.path))
    }

    /// The state write was lost after the file was moved: no second copy.
    func test_finishedFileAlreadyInPlaceIsAdopted() async throws {
        let session = ScriptedSession()
        let d = download(chunks: [Chunk(startByte: 0, endByte: 99, bytesWritten: 100)], total: 100, etag: "\"v1\"")
        try Data(count: 100).write(to: d.destinationURL)
        let job = job(d, session)
        await job.start()
        session.emit(probed())
        let done = try await state(.completed)
        XCTAssertEqual(done.filename, "f.bin")
        XCTAssertEqual(session.commands, [.cancel])
    }

    // MARK: Resuming

    /// Splits append, so recorded pieces can be out of file order; the engine
    /// refuses a table that isn't in order.
    func test_resumeSendsRecordedPiecesInFileOrder() async throws {
        let session = ScriptedSession()
        let tail = Chunk(startByte: 50, endByte: 99, bytesWritten: 10), head = Chunk(startByte: 0, endByte: 49, bytesWritten: 50)
        let d = download(chunks: [tail, head], total: 100, etag: "\"v0\"")
        try writePartial(d)
        let job = job(d, session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        XCTAssertEqual(session.commands, [.begin(
            partialPath: d.partialFileURL.path,
            resume: .init(pieces: [RustPiece(id: 1, start: 0, end: 49, written: 50),
                                   RustPiece(id: 2, start: 50, end: 99, written: 10)],
                          etag: "\"v0\"")   // the validator those bytes came with, not today's
        )])
        // The same pieces keep their ids, so the segment map doesn't jump.
        session.emit(progress(half))
        try await eventually("pieces") { await job.currentDownload.chunks.map(\.id) == [head.id, tail.id] }
    }

    func test_missingPartialStartsOver() async throws {
        let session = ScriptedSession()
        let d = download(chunks: [Chunk(startByte: 0, endByte: 99, bytesWritten: 40)], total: 100)
        let job = job(d, session)
        await job.start()
        session.emit(probed())
        let running = try await state(.downloading)
        XCTAssertEqual(running.bytesDownloaded, 0)
        XCTAssertEqual(session.commands, [.begin(partialPath: d.partialFileURL.path)])
    }

    /// The file was replaced on the server and nothing of the old one is left:
    /// the new size and validator apply, not the recorded ones.
    func test_startingOverTakesTheServersCurrentFile() async throws {
        let session = ScriptedSession()
        let d = download(chunks: [Chunk(startByte: 0, endByte: 79, bytesWritten: 40)], total: 80, etag: "\"v0\"")
        let job = job(d, session)
        await job.start()
        session.emit(probed())
        let running = try await state(.downloading)
        XCTAssertEqual(running.totalBytes, 100)
        XCTAssertEqual(running.etag, "\"v1\"")
        session.emit(progress(half))
        try writePartial(d)
        session.emit(.done(bytes: 100))
        let done = try await state(.completed)
        XCTAssertEqual(done.bytesDownloaded, 100)
    }

    func test_emptyFile() async throws {
        let session = ScriptedSession()
        let d = download()
        let job = job(d, session)
        await job.start()
        session.emit(probed(total: 0))
        _ = try await state(.downloading)
        try writePartial(d, size: 0)
        session.emit(.done(bytes: 0))
        let done = try await state(.completed)
        XCTAssertEqual(done.bytesDownloaded, 0)
        XCTAssertTrue(done.chunks.isEmpty)
    }

    func test_learnedHostCapIsPassedOn() async throws {
        let caps = HostCapStore(fileURL: dir.appendingPathComponent("caps.json"))
        await caps.recordCap(3, for: "example.com")
        await caps.flushNow()
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(probed())
        let d = try await state(.downloading)
        XCTAssertEqual(session.commands, [.begin(partialPath: d.partialFileURL.path, initialCap: 3)])
    }

    // MARK: Stopping

    func test_pauseKeepsThePiecesTheEngineReports() async throws {
        let session = ScriptedSession(piecesAtCancel: half)
        let job = job(download(), session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        await job.pause()
        let paused = await log.states.last
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(paused?.bytesDownloaded, 60)
        XCTAssertNil(paused?.error)
    }

    /// Cancelled while probing, the session reports no pieces. The progress of
    /// earlier runs must survive that.
    func test_pauseDuringProbeKeepsEarlierProgress() async throws {
        let session = ScriptedSession()
        let d = download(chunks: [Chunk(startByte: 0, endByte: 99, bytesWritten: 40)], total: 100)
        try writePartial(d)
        let job = job(d, session)
        await job.start()
        try await eventually("a session") { session.spec != nil }
        await job.pause()
        let paused = await log.states.last
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(paused?.bytesDownloaded, 40)
    }

    func test_pauseBeforeTheSessionStarts() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        await job.pause()
        let states = await log.states.map(\.status)
        XCTAssertEqual(states, [.paused])
    }

    func test_shutdownRecordsPausedWithProgress() async throws {
        let session = ScriptedSession(piecesAtCancel: half)
        let job = job(download(), session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        await job.suspend()
        let saved = await log.states.last
        XCTAssertEqual(saved?.status, .paused)
        XCTAssertEqual(saved?.bytesDownloaded, 60)
    }

    func test_cancelDeletesThePartial() async throws {
        let session = ScriptedSession(piecesAtCancel: half)
        let d = download()
        let job = job(d, session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        try writePartial(d)
        await job.cancelAndDiscard()
        let states = await log.states.map(\.status)
        XCTAssertEqual(states, [.downloading, .cancelled])
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.partialFileURL.path))
    }

    func test_stallWaitsToRetry() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        session.emit(.stalled)
        session.emit(.stopped(pieces: half))
        let parked = try await state(.paused)
        XCTAssertEqual(parked.error, HTTPDownloadJobMessages.waitingToRetry)
        XCTAssertEqual(parked.bytesDownloaded, 60)
        let asked = await log.asked
        XCTAssertEqual(asked, ["stalled"])
    }

    // MARK: Failing

    func test_failureKeepsProgress() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        session.emit(.failed(.init(kind: .httpStatus, message: "HTTP 404", httpStatus: 404, pieces: half)))
        let failed = try await state(.failed)
        XCTAssertEqual(failed.error, "Server returned HTTP 404.")
        XCTAssertEqual(failed.bytesDownloaded, 60)
    }

    func test_authRequiredAsksForCredentials() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(.failed(.init(kind: .authRequired, message: "HTTP 401", httpStatus: 401, pieces: [])))
        let failed = try await state(.failed)
        XCTAssertEqual(failed.error, "This download requires a username and password.")
        let asked = await log.asked
        XCTAssertEqual(asked, ["auth"])
    }

    func test_unknownSizeFails() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(probed(total: nil))
        _ = try await state(.failed)
        XCTAssertEqual(session.commands, [.cancel])
    }

    func test_stopNobodyAskedForIsAFailure() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(.stopped(pieces: []))
        _ = try await state(.failed)
    }

    // MARK: Settings

    func test_specCarriesHeadersAndConnections() async throws {
        let session = ScriptedSession()
        var d = download()
        d.threadCount = 5
        d.requestHeaders = ["Referer": "https://example.com/", "Cookie": "a=1"]
        let job = job(d, session)
        await job.start()
        try await eventually("a session") { session.spec != nil }
        XCTAssertEqual(session.spec?.connections, 5)
        XCTAssertEqual(session.spec?.headers, [["Cookie", "a=1"], ["Referer", "https://example.com/"]])
        await job.adjustThreadCount(99)
        XCTAssertEqual(session.commands, [.setConnections(16)])
        await job.pause()
    }
}
