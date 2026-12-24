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
    private lazy var caps = HostCapStore(fileURL: dir.appendingPathComponent("caps.json"))
    private struct RustEngineBusy: Error {}

    private final class Queue: @unchecked Sendable {
        private let lock = NSLock()
        private var sessions: [ScriptedSession]
        init(_ sessions: [ScriptedSession]) { self.sessions = sessions }
        func next() -> ScriptedSession? { lock.withLock { sessions.isEmpty ? nil : sessions.removeFirst() } }
    }

    /// Stands in for `DownloadCoordinator`: records what it is asked to do.
    private actor FakeSwiftJob: HTTPDownloadJob {
        private let lock = NSLock()
        private nonisolated(unsafe) var _download: Download?
        nonisolated var download: Download? { lock.withLock { _download } }
        private(set) var calls: [String] = []
        nonisolated func received(_ d: Download) { lock.withLock { _download = d } }

        func start() { calls.append("start") }
        func pause() { calls.append("pause") }
        func cancelAndDiscard() { calls.append("cancel") }
        func suspend() { calls.append("suspend") }
        func updateBonding(_ settings: BondingSettings) { calls.append("bonding") }
        func adjustThreadCount(_ target: Int) { calls.append("threads \(target)") }
        func diagnosticsReport() -> String { "swift" }
        func engineRun() -> EngineRun { EngineRun(engine: .swift, splits: 2) }
        func currentRecord() -> Download { download! }
        func inspectionSnapshot() -> DownloadInspection {
            DownloadInspection(id: UUID(), totalBytes: nil, bytesDownloaded: 0, supportsRange: false, segments: [],
                               activeWorkers: 0, effectiveThreads: 1, requestedThreads: 1, perHostCap: nil,
                               demotedTo: nil, limitedBy: .userSetting, splitCount: 0, isLive: true)
        }
    }

    private func download(_ name: String = "f.bin", chunks: [Chunk] = [], total: Int64? = nil, etag: String? = nil) -> Download {
        Download(url: URL(string: "https://example.com/\(name)")!, destinationFolder: dir, filename: name,
                 totalBytes: total, etag: etag, supportsRange: total != nil, chunks: chunks)
    }

    /// `sessions` are used in order, one per start.
    private func job(_ d: Download, _ sessions: ScriptedSession..., proxy: ProxyRoute? = .direct, routes: [String: ProxyRoute] = [:],
                     links: StubLinkProvider? = nil, bonding: BondingSettings = BondingSettings(enabled: true), fallback: FakeSwiftJob? = nil) -> RustDownloadJob {
        let queue = Queue(sessions)
        return RustDownloadJob(
            download: d,
            resolveProxy: { $0.host == d.url.host ? proxy : routes[$0.absoluteString] },
            linkProvider: links,
            bonding: bonding,
            hostCapStore: caps,
            startSession: { spec in
                guard let session = queue.next() else { throw RustEngineBusy() }
                session.started(spec)
                return session
            },
            makeFallback: fallback.map { job in { job.received($0); return job } },
            onStateChange: { [log] in await log.state($0) },
            onSnapshot: { [log] in await log.snapshot($0) },
            onAuthRequired: { [log] in await log.ask($0.key) },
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
        await caps.recordCap(3, for: "example.com")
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
        XCTAssertEqual(asked, ["example.com"])
    }

    func test_aProxyThatWantsAPasswordAsksForTheProxys() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(.failed(.init(kind: .authRequired, message: "HTTP 407", httpStatus: 407, proxy: .init(host: "proxy.local", port: 8080), pieces: [])))
        let failed = try await state(.failed)
        XCTAssertEqual(failed.error, "Proxy authentication required.")
        let asked = await log.asked
        XCTAssertEqual(asked, ["proxy://proxy.local:8080"])
    }

    /// In the spec and in the answer about a redirect's server.
    func test_storedProxyPasswordsGoWithTheProxy() async throws {
        let host = "\(UUID().uuidString.lowercased()).local"
        CredentialStore.shared.saveSession(host: SignIn.proxy(host: host, port: 1).key, user: "me", password: "SECRET")
        let route = ProxyRoute(hops: [.http(host: host, port: 1), .socks(host: host, port: 1), .http(host: host, port: 2)], perAddress: true)
        let session = ScriptedSession()
        let job = job(download(), session, proxy: route, routes: ["https://cdn.test:443": route])
        await job.start()
        try await eventually("a session") { session.spec != nil }
        let me = RustSpec.Credential(user: "me", password: "SECRET")
        let expected: [RustSpec.Proxy] = [.init(host: host, port: 1, credential: me), .init(kind: .socks5, host: host, port: 1, credential: me), .init(host: host, port: 2)]
        XCTAssertEqual(session.spec?.proxies, expected)
        XCTAssertNil(session.spec?.credential)
        session.emit(.routeNeeded(origin: "https://cdn.test:443"))
        let answer = RustCommand.setRoute(origin: "https://cdn.test:443", proxies: expected)
        try await eventually("an answer") { session.commands == [answer] }
        var dumped = ""
        dump(answer, to: &dumped)
        for text in ["\(answer)", String(reflecting: answer), dumped] { XCTAssertFalse(text.contains("SECRET"), text) }
        await job.pause()
    }

    // MARK: Falling back to Swift

    private func waitForFallback(_ swift: FakeSwiftJob) async throws {
        try await eventually("the fallback") { await swift.calls == ["start"] }
    }

    func test_whatRustCannotDoGoesToSwiftWithItsProgress() async throws {
        for kind in [RustEvent.FailureKind.unsupported, .internal] {
            let session = ScriptedSession(), swift = FakeSwiftJob()
            let job = job(download(), session, fallback: swift)
            await job.start()
            session.emit(probed())
            session.emit(.failed(.init(kind: kind, message: "x", httpStatus: nil, pieces: half)))
            try await waitForFallback(swift)
            XCTAssertEqual(swift.download?.bytesDownloaded, 60, "\(kind)")
            XCTAssertEqual(swift.download?.totalBytes, 100, "\(kind)")
            let states = await log.states.map(\.status)
            XCTAssertFalse(states.contains(.failed), "\(kind)")
        }
    }

    /// A crash inside the engine reports no pieces; the last progress stands.
    func test_crashKeepsTheLastProgress() async throws {
        let session = ScriptedSession(), swift = FakeSwiftJob()
        let job = job(download(), session, fallback: swift)
        await job.start()
        session.emit(probed())
        session.emit(progress(half))
        session.emit(.failed(.init(kind: .internal, message: "panic", httpStatus: nil, pieces: [])))
        try await waitForFallback(swift)
        XCTAssertEqual(swift.download?.bytesDownloaded, 60)
    }

    private func openProgress(_ bytes: Int64) -> RustEvent {
        .progress(.init(bytes: bytes, total: nil, pieces: [], workers: 1, cap: 1, limitedBy: .userSetting, protocol: "h2"))
    }

    func test_unknownSizeCountsUpAndLearnsTheSizeAtTheEnd() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(probed(total: nil))
        var d = try await state(.downloading)
        XCTAssertFalse(d.supportsRange)
        session.emit(openProgress(60))
        try await eventually("progress") { await job.currentDownload.bytesDownloaded == 60 }
        let first = await job.currentDownload
        XCTAssertNil(first.totalBytes)
        session.emit(openProgress(80))
        try await eventually("more") { await job.currentDownload.bytesDownloaded == 80 }
        let second = await job.currentDownload
        XCTAssertEqual(second.chunks.map(\.id), first.chunks.map(\.id), "the periodic save needs stable pieces")
        try writePartial(second, size: 100)
        session.emit(.done(bytes: 100))
        d = try await state(.completed)
        XCTAssertEqual(d.totalBytes, 100)
        XCTAssertEqual(d.bytesDownloaded, 100)
    }

    /// What a pause left behind can't be continued: the server only sends the
    /// whole file.
    func test_unknownSizeStartsFromTheBeginningAgain() async throws {
        var paused = download()
        paused.chunks = [Chunk(startByte: 0, endByte: -1, bytesWritten: 60)]
        try writePartial(paused, size: 60)
        let session = ScriptedSession()
        let job = job(paused, session)
        await job.start()
        session.emit(probed(total: nil))
        let d = try await state(.downloading)
        XCTAssertEqual(d.bytesDownloaded, 0)
        XCTAssertEqual(session.commands, [.begin(partialPath: paused.partialFileURL.path)])
        await job.pause()
    }

    func test_sessionThatWontStartFallsBack() async throws {
        let swift = FakeSwiftJob()
        let job = job(download(), fallback: swift)
        await job.start()
        try await waitForFallback(swift)
    }

    func test_afterFallingBackEverythingGoesToSwift() async throws {
        let swift = FakeSwiftJob()
        let job = job(download(), fallback: swift)
        await job.start()
        try await waitForFallback(swift)
        await job.adjustThreadCount(3)
        await job.updateBonding(BondingSettings())
        await job.pause()
        await job.suspend()
        await job.cancelAndDiscard()
        let calls = await swift.calls
        XCTAssertEqual(calls, ["start", "threads 3", "bonding", "pause", "suspend", "cancel"])
        let report = await job.diagnosticsReport()
        XCTAssertTrue(report.hasPrefix("swift\nRust engine handed over: "), report)
        let run = await job.engineRun()
        XCTAssertEqual(run.engine, .swift)
        XCTAssertEqual(run.splits, 2)
        XCTAssertNotNil(run.fallback)
        let states = await log.states
        XCTAssertTrue(states.isEmpty, "the Swift job reports its own state")
    }

    func test_pauseBeatsFallback() async throws {
        let session = ScriptedSession(piecesAtCancel: half), swift = FakeSwiftJob()
        let job = job(download(), session, fallback: swift)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        await job.pause()
        let calls = await swift.calls
        XCTAssertEqual(calls, [])
    }

    func test_realFailuresDoNotFallBack() async throws {
        for kind in [RustEvent.FailureKind.httpStatus, .authRequired, .tlsCertificate, .network, .truncated, .attemptsExhausted, .badURL, .wrongContentRange] {
            let session = ScriptedSession(), swift = FakeSwiftJob()
            let job = job(download(), session, fallback: swift)
            await job.start()
            session.emit(.failed(.init(kind: kind, message: "x", httpStatus: 404, pieces: [])))
            try await eventually("\(kind)") { await job.currentDownload.status == .failed }
            let calls = await swift.calls
            XCTAssertEqual(calls, [], "\(kind)")
        }
    }

    /// A server that is briefly full or out of reach when a download resumes:
    /// wait and retry, with the progress kept, instead of failing it.
    func test_temporaryFailureOnResumeWaitsToRetry() async throws {
        let failures: [(RustEvent.FailureKind, Int?)] = [(.httpStatus, 429), (.httpStatus, 503), (.httpStatus, 502), (.network, nil)]
        for (kind, status) in failures {
            let session = ScriptedSession()
            let resumed = download(chunks: [Chunk(startByte: 0, endByte: 99, bytesWritten: 40)], total: 100)
            let job = job(resumed, session)
            await job.start()
            session.emit(.failed(.init(kind: kind, message: "x", httpStatus: status, pieces: [])))
            try await eventually("\(kind) \(status ?? 0)") { await job.currentDownload.status == .paused }
            let parked = await job.currentDownload
            XCTAssertEqual(parked.error, HTTPDownloadJobMessages.waitingToRetry)
            XCTAssertEqual(parked.bytesDownloaded, 40)
        }
        let asked = await log.asked
        XCTAssertEqual(asked, Array(repeating: "stalled", count: failures.count))
    }

    /// The server's final word about the file still fails a resumed download.
    func test_missingFileOnResumeFails() async throws {
        let session = ScriptedSession()
        let job = job(download(chunks: [Chunk(startByte: 0, endByte: 99, bytesWritten: 40)], total: 100), session)
        await job.start()
        session.emit(.failed(.init(kind: .httpStatus, message: "HTTP 404", httpStatus: 404, pieces: [])))
        let failed = try await state(.failed)
        XCTAssertEqual(failed.bytesDownloaded, 40)
    }

    // MARK: Starting over, disk errors, learned limits

    func test_changedFileStartsOverOnceThenFails() async throws {
        let changed = RustEvent.failed(.init(kind: .validatorChanged, message: "x", httpStatus: nil, pieces: []))
        let first = ScriptedSession(), second = ScriptedSession()
        let d = download(chunks: [Chunk(startByte: 0, endByte: 79, bytesWritten: 40)], total: 80, etag: "\"v0\"")
        try writePartial(d, size: 80)
        let job = job(d, first, second)
        await job.start()
        first.emit(changed)
        try await eventually("a second session") { second.spec != nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.partialFileURL.path))
        second.emit(probed())
        let running = try await state(.downloading)
        XCTAssertEqual(running.totalBytes, 100)
        XCTAssertEqual(running.etag, "\"v1\"")
        XCTAssertEqual(second.commands, [.begin(partialPath: d.partialFileURL.path)], "resumed the old file")
        second.emit(changed)
        _ = try await state(.failed)
    }

    func test_diskErrorPauses() async throws {
        let session = ScriptedSession()
        let job = job(download(), session, fallback: FakeSwiftJob())
        await job.start()
        session.emit(probed())
        session.emit(.failed(.init(kind: .disk, message: "write: EIO", httpStatus: nil, pieces: half)))
        let paused = try await state(.paused)
        XCTAssertEqual(paused.error, "Could not write the file.")
        XCTAssertEqual(paused.bytesDownloaded, 60)
    }

    func test_learnedLimitsAreRemembered() async throws {
        func cap(after reason: RustEvent.CapReason, _ n: Int, host: String) async throws -> Int? {
            let session = ScriptedSession()
            var d = download()
            d = Download(url: URL(string: "https://\(host)/f.bin")!, destinationFolder: dir, filename: d.filename)
            let job = job(d, session)
            await job.start()
            session.emit(.capLearned(cap: n, reason: reason))
            session.emit(.failed(.init(kind: .network, message: "x", httpStatus: nil, pieces: [])))
            try await eventually("the end") { await job.currentDownload.status == .failed }
            return await caps.cap(for: host)
        }
        let demoted = try await cap(after: .demoted, 4, host: "a.example")
        XCTAssertEqual(demoted, 4)
        let throttled = try await cap(after: .throttled, 3, host: "b.example")
        XCTAssertEqual(throttled, 3)
        // Perhaps just a server too busy for anyone at that moment.
        let busy = try await cap(after: .throttled, 1, host: "c.example")
        XCTAssertNil(busy)
    }

    // MARK: Combined links

    private let wifi = BondingCoordinatorTests.wifi
    private let phone = BondingCoordinatorTests.tether
    private let both = [RustLink(id: "en0", default: true), RustLink(id: "en7")]

    private func split(_ links: [RustEvent.Link]) -> RustEvent {
        .progress(.init(bytes: 60, total: 100, pieces: half, workers: 2, cap: 8, limitedBy: .userSetting, protocol: "h2", links: links))
    }

    private func setLinks(_ session: ScriptedSession) -> [[RustLink]] {
        session.commands.compactMap { if case .setLinks(let l) = $0 { return l } else { return nil } }
    }

    func test_linksAreOfferedWithTheDefaultRouteMarked() async throws {
        let session = ScriptedSession()
        let job = job(download(), session, links: StubLinkProvider([wifi, phone]))
        await job.start()
        try await eventually("start") { session.spec != nil }
        XCTAssertEqual(session.spec?.links, both)
        await job.pause()
    }

    func test_noLinksWhenOffOrThroughAProxy() async throws {
        let proxied = ScriptedSession(), off = ScriptedSession()
        let first = job(download(), proxied, proxy: ProxyRoute(hops: [.http(host: "p", port: 1)], perAddress: false), links: StubLinkProvider([wifi, phone]))
        let second = job(download("g.bin"), off, links: StubLinkProvider([wifi, phone]), bonding: BondingSettings())
        for (job, session) in [(first, proxied), (second, off)] {
            await job.start()
            try await eventually("start") { session.spec != nil }
            XCTAssertNil(session.spec?.links)
            await job.pause()
        }
        await first.updateBonding(BondingSettings(enabled: true))
        XCTAssertTrue(setLinks(proxied).isEmpty)
    }

    func test_theEngineHearsAboutLinksComingAndGoing() async throws {
        let session = ScriptedSession(), provider = StubLinkProvider([wifi])
        let job = job(download(), session, links: provider)
        await job.start()
        session.emit(probed())
        session.emit(progress(half))
        try await eventually("progress") { await job.currentDownload.bytesDownloaded == 60 }
        XCTAssertTrue(setLinks(session).isEmpty, "nothing changed")
        provider.links = [wifi, phone]
        session.emit(progress(half))
        try await eventually("plugged in") { self.setLinks(session) == [self.both] }
        await job.updateBonding(BondingSettings(enabled: true, disabledLinkIDs: ["en7"]))
        await job.updateBonding(BondingSettings(enabled: false))
        XCTAssertEqual(setLinks(session), [both, [both[0]], []])
        await job.pause()
    }

    func test_snapshotsCarryTheSplit() async throws {
        let session = ScriptedSession(), provider = StubLinkProvider([wifi, phone])
        let job = job(download(), session, links: provider)
        await job.start()
        session.emit(probed())
        session.emit(split([.init(id: "en0", bytes: 40, connections: 1, status: .active), .init(id: "en7", bytes: 20, connections: 1, status: .active)]))
        try await eventually("two links") { await self.log.snapshots.last?.links.count == 2 }
        var links = await log.snapshots.last!.links
        XCTAssertEqual(links.map(\.displayName), ["Wi-Fi", "iPhone USB"])
        XCTAssertEqual(links.map(\.bytesThisSession), [40, 20])
        XCTAssertEqual(links.map(\.status), [.active, .active])
        // Unplugged: still listed, as down.
        provider.links = [wifi]
        session.emit(split([.init(id: "en0", bytes: 40, connections: 1, status: .active), .init(id: "en7", bytes: 20, connections: 0, status: .down)]))
        try await eventually("down") { await self.log.snapshots.last?.links.last?.status == .down }
        links = await log.snapshots.last!.links
        XCTAssertEqual(links.map(\.linkID), ["en0", "en7"])
        await job.pause()
    }

    func test_swiftTakesOverWithTheCurrentLinkSettings() async throws {
        let session = ScriptedSession(), swift = FakeSwiftJob()
        let job = job(download(), session, links: StubLinkProvider([wifi, phone]), fallback: swift)
        await job.start()
        try await eventually("start") { session.spec != nil }
        await job.updateBonding(BondingSettings(enabled: false))
        session.emit(.failed(.init(kind: .unsupported, message: "x", httpStatus: nil, pieces: [])))
        try await eventually("handover") { await swift.calls == ["start", "bonding"] }
    }

    // MARK: Details and diagnostics

    func test_detailsSayWhyConnectionsAreLimited() async throws {
        for (limit, shown) in [(RustEvent.LimitedBy.userSetting, ThreadLimitReason.userSetting), (.learnedHostCap, .learnedHostCap),
                               (.demoted, .demoted), (.throttled, .throttled)] {
            let session = ScriptedSession()
            let job = job(download(), session)
            await job.start()
            session.emit(probed())
            session.emit(progress(half, limitedBy: limit))
            try await eventually("progress") { await job.currentDownload.bytesDownloaded == 60 }
            let i = await job.inspectionSnapshot()
            XCTAssertEqual(i.limitedBy, shown)
            XCTAssertEqual(i.effectiveThreads, 8)
            XCTAssertEqual(i.activeWorkers, 2)
            XCTAssertEqual(i.demotedTo, [.demoted, .throttled].contains(shown) ? 8 : nil)
            await job.pause()
        }
    }

    func test_diagnosticsNameTheEngine() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        session.emit(probed())
        _ = try await state(.downloading)
        let report = await job.diagnosticsReport()
        XCTAssertTrue(report.contains("Engine: Rust \(RustEngine.version), h2"), report)
        session.emit(.failed(.init(kind: .network, message: "x", httpStatus: nil, pieces: [])))
        _ = try await state(.failed)
        let run = await job.engineRun()
        XCTAssertEqual(run.failureKind, "network")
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

    func test_specCarriesTheProxy() async throws {
        let session = ScriptedSession()
        let job = job(download(), session, proxy: ProxyRoute(hops: [.http(host: "proxy.local", port: 8080), .direct], perAddress: true))
        await job.start()
        try await eventually("a session") { session.spec != nil }
        XCTAssertEqual(session.spec?.proxies, [.init(host: "proxy.local", port: 8080), .direct])
        XCTAssertEqual(session.spec?.proxyPerOrigin, true)
        await job.pause()
    }

    func test_specCarriesASocksProxyAndNoLinks() async throws {
        let session = ScriptedSession()
        let job = job(download(), session, proxy: ProxyRoute(hops: [.socks(host: "socks.local", port: 1080)], perAddress: true),
                      links: StubLinkProvider([wifi, phone]))
        await job.start()
        try await eventually("a session") { session.spec != nil }
        XCTAssertEqual(session.spec?.proxies, [.init(kind: .socks5, host: "socks.local", port: 1080)])
        XCTAssertEqual(session.spec?.proxyPerOrigin, true)
        XCTAssertNil(session.spec?.links)
        await job.pause()
    }

    /// Without a proxy setting anywhere the engine gets none, and never asks.
    func test_specWithoutAProxy() async throws {
        let session = ScriptedSession()
        let job = job(download(), session)
        await job.start()
        try await eventually("a session") { session.spec != nil }
        XCTAssertNil(session.spec?.proxies)
        XCTAssertNil(session.spec?.proxyPerOrigin)
        await job.pause()
    }

    func test_answersWhichProxyLeadsToARedirectsServer() async throws {
        let session = ScriptedSession()
        let job = job(download(), session, proxy: ProxyRoute(hops: [.direct], perAddress: true),
                      routes: ["https://cdn.test:443": ProxyRoute(hops: [.http(host: "p", port: 1), .direct], perAddress: true)])
        await job.start()
        try await eventually("a session") { session.spec != nil }
        XCTAssertNil(session.spec?.proxies)
        XCTAssertEqual(session.spec?.proxyPerOrigin, true)
        session.emit(.routeNeeded(origin: "https://cdn.test:443"))
        try await eventually("an answer") { session.commands == [.setRoute(origin: "https://cdn.test:443", proxies: [.init(host: "p", port: 1), .direct])] }
        // No telling: the engine must hear that too, instead of waiting.
        session.emit(.routeNeeded(origin: "https://other.test:443"))
        try await eventually("an answer") { session.commands.last == .setRoute(origin: "https://other.test:443", proxies: []) }
        await job.pause()
    }

    /// Going ahead without a proxy the engine can't use would bypass it.
    func test_aProxyTheEngineCannotUseGoesToSwift() async throws {
        let session = ScriptedSession()
        let swift = FakeSwiftJob()
        let job = job(download(), session, proxy: nil, fallback: swift)
        await job.start()
        try await eventually("the fallback") { swift.download != nil }
        XCTAssertNil(session.spec)
    }
}
