import Network
import XCTest
import CryptoKit
@testable import Macget

/// Correctness parity for HTTP download engines, run against `bench-server`
/// (`engine/bench-server`). Every scenario runs once per `ParityEngine` through
/// the `HTTPDownloadJob` protocol and asserts the same facts for each: the run
/// completes, the file has the expected SHA-256 and name, the partial file is
/// gone, and the pieces collapsed to one.
///
/// Skipped unless `MACGET_PARITY_SERVER` (the path to a built `bench-server`)
/// reaches the test runner:
///
///     (cd engine && cargo build --release -p bench-server)
///     TEST_RUNNER_MACGET_PARITY_SERVER=$PWD/engine/target/release/bench-server \
///     xcodebuild test … -only-testing:MacgetTests/EngineParityTests
final class EngineParityTests: XCTestCase {

    /// The engines under test.
    enum ParityEngine: String, CaseIterable {
        case swift, rust
    }

    private static let size: Int64 = 32 << 20

    // MARK: - Scenarios

    func test_plain() async throws {
        try await runEveryEngine(serverArgs: [])
    }

    /// Server answers HEAD with 405, so the probe falls back to a ranged GET.
    func test_noHead() async throws {
        try await runEveryEngine(serverArgs: ["--no-head"])
    }

    /// The second connection crawls at 256 KiB/s; the rest must finish its work.
    func test_slowConnection() async throws {
        try await runEveryEngine(serverArgs: ["--slow-conn", "2", "--slow-rate", "256K"])
    }

    /// At most 4 connections; extra ones get 429 + Retry-After.
    /// Before #38 the Swift engine counted each 429 as a failed attempt and
    /// could fail the whole download here; now about 2 to 4 s.
    func test_connectionLimitRejects() async throws {
        try await runEveryEngine(serverArgs: ["--max-conns", "4", "--over-limit", "reject"], deadline: .seconds(150))
    }

    /// Every connection is refused at first, then the server has room again.
    /// It keeps refusing a connection it has refused once, so retries must move
    /// to a new one. `URLSession` keeps the refused connection and reuses it,
    /// which left the Swift engine retrying forever.
    /// The Rust engine gets the refusals on its probe, which it must repeat.
    func test_refusedConnectionsAreNotReused() async throws {
        for engine in ParityEngine.allCases { try await getPastRefusals(engine) }
    }

    private func getPastRefusals(_ engine: ParityEngine) async throws {
        let bench = try BenchServer(binary: requireServer(), args: ["--max-conns", "4", "--over-limit", "reject"])
        defer { bench.stop() }
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Someone else holds every slot.
        let others = (0..<4).map { _ in
            NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(bench.port))!, using: .tcp)
        }
        defer { others.forEach { $0.cancel() } }
        others.forEach { $0.start(queue: .global()) }
        let ready = ContinuousClock().now + .seconds(5)
        while !others.allSatisfy({ $0.state == .ready }) {
            guard ContinuousClock().now < ready else { throw Timeout(what: "the server's slots to fill") }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Already planned, as on a resume, so Swift skips its probe.
        var download = newDownload(bench, dir: dir)
        download.totalBytes = Self.size
        download.supportsRange = true
        download.chunks = ChunkPlanner.plan(totalBytes: Self.size, requestedThreads: 8)
        let recorder = Recorder()
        let job = makeJob(engine, download: download, dir: dir, recorder: recorder)
        await job.start()
        try await Task.sleep(for: .milliseconds(1_500))
        let early = await recorder.bytes
        XCTAssertEqual(early, 0, "\(engine): the server wasn't full")
        others.forEach { $0.cancel() }

        let final: Download
        do {
            final = try await recorder.waitForTerminal(deadline: .seconds(20))
        } catch {
            let report = await job.diagnosticsReport()
            XCTFail("\(engine) never got past the refusals.\n\(report)")
            await job.cancelAndDiscard()
            throw error
        }
        try assertCompleted(final, engine: engine, expectedSHA: bench.expectedSHA(Self.size))
    }

    /// At most 4 connections; extra ones are accepted and never answered.
    func test_connectionLimitSilent() async throws {
        try await runEveryEngine(serverArgs: ["--max-conns", "4", "--over-limit", "silent"], deadline: .seconds(150))
    }

    /// Pause partway through, then finish with a fresh job from the persisted
    /// pieces, the way a relaunch resumes. Either engine must be able to finish
    /// what either engine started.
    func test_pauseAndResume() async throws {
        let server = try requireServer()
        for engine in ParityEngine.allCases {
            for resumer in ParityEngine.allCases {
                try await pauseAndResume(server: server, first: engine, then: resumer)
            }
        }
    }

    private func pauseAndResume(server: URL, first engine: ParityEngine, then resumer: ParityEngine) async throws {
        let label = "\(engine) then \(resumer)"
        // 8 connections x 1 MiB/s: about 4 s for 32 MiB, time enough to pause.
        let bench = try BenchServer(binary: server, args: ["--rate-per-conn", "1M"])
        defer { bench.stop() }
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = Recorder()
        let job = makeJob(engine, download: newDownload(bench, dir: dir), dir: dir, recorder: first)
        await job.start()
        try await first.waitForBytes(atLeast: Self.size / 4, deadline: .seconds(30))
        await job.pause()
        let paused = try await first.waitForStatus(.paused, deadline: .seconds(10))
        let kept = paused.chunks.reduce(Int64(0)) { $0 + $1.bytesWritten }
        XCTAssertGreaterThan(kept, 0, "\(label): pause kept no progress")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paused.partialFileURL.path),
                      "\(label): pause removed the partial file")

        let second = Recorder()
        let resumed = makeJob(resumer, download: paused, dir: dir, recorder: second)
        await resumed.start()
        let final = try await second.waitForTerminal(deadline: .seconds(60))
        try assertCompleted(final, engine: resumer, expectedSHA: bench.expectedSHA(Self.size))
        let firstResumedBytes = await second.firstBytes
        XCTAssertGreaterThanOrEqual(firstResumedBytes ?? 0, kept,
                                    "\(label): resume started below the bytes kept at pause")
    }

    /// Cancel mid-download removes the partial and leaves nothing behind.
    func test_cancel() async throws {
        let server = try requireServer()
        for engine in ParityEngine.allCases {
            let bench = try BenchServer(binary: server, args: ["--rate-per-conn", "1M"])
            defer { bench.stop() }
            let dir = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let recorder = Recorder()
            let job = makeJob(engine, download: newDownload(bench, dir: dir), dir: dir, recorder: recorder)
            await job.start()
            try await recorder.waitForBytes(atLeast: 1 << 20, deadline: .seconds(30))
            await job.cancelAndDiscard()
            let final = try await recorder.waitForTerminal(deadline: .seconds(5))
            XCTAssertEqual(final.status, .cancelled, "\(engine)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: final.partialFileURL.path), "\(engine): partial left behind")
        }
    }

    /// Quit and relaunch with the hidden setting on: `DownloadEngine` picks the
    /// Rust engine, saves the pieces on quit, and carries on from them.
    func test_rustSurvivesRelaunch() async throws {
        let bench = try BenchServer(binary: requireServer(), args: ["--rate-per-conn", "1M"])
        defer { bench.stop() }
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = dir.appendingPathComponent("queue.json")
        var settings = AppSettings()
        settings.completionNotificationsEnabled = false

        let store = DownloadStore(fileURL: queue)
        await store.upsert(newDownload(bench, dir: dir))
        let before = DownloadEngine(store: store, settings: settings, preferredEngine: { .rust })
        await before.loadPersistedAndResume()
        let running = try await watch(before, until: { $0.bytesDownloaded >= Self.size / 4 }, deadline: .seconds(30))
        let id = running.id
        await before.suspendAllForShutdown()
        await store.flushIfNeeded()

        let savedRows = await DownloadStore(fileURL: queue).load()
        let saved = try XCTUnwrap(savedRows.first)
        XCTAssertGreaterThanOrEqual(saved.bytesDownloaded, Self.size / 4, "quit lost progress")

        let after = DownloadEngine(store: DownloadStore(fileURL: queue), settings: settings, preferredEngine: { .rust })
        await after.loadPersistedAndResume()
        // A row saved as paused at quit isn't restarted by itself.
        await after.resume(id)
        _ = try await watch(after, until: { !$0.isLive && $0.bytesDownloaded == Self.size }, deadline: .seconds(60))
        let finalRows = await after.currentDownloads()
        let final = try XCTUnwrap(finalRows.first)
        try assertCompleted(final, engine: .rust, expectedSHA: bench.expectedSHA(Self.size))
    }

    /// The app dies mid-download: no pause, no quit, nothing flushed. What the
    /// queue file last said must be nearly up to date, and must only claim bytes
    /// that are really in the partial, or a resume leaves holes in the file.
    func test_progressSurvivesCrash() async throws {
        let server = try requireServer()
        for engine in ParityEngine.allCases {
            let bench = try BenchServer(binary: server, args: ["--rate-per-conn", "1M"])
            defer { bench.stop() }
            let dir = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let queue = dir.appendingPathComponent("queue.json")
            var settings = AppSettings()
            settings.completionNotificationsEnabled = false
            let preferred: HTTPEngine = engine == .rust ? .rust : .swift

            let store = DownloadStore(fileURL: queue)
            await store.upsert(newDownload(bench, dir: dir))
            let doomed = DownloadEngine(store: store, settings: settings, preferredEngine: { preferred },
                                        progressSaveInterval: .milliseconds(300))
            await doomed.loadPersistedAndResume()
            _ = try await watch(doomed, until: { $0.bytesDownloaded >= Self.size / 2 }, deadline: .seconds(30))

            // The moment of the crash: the queue file first, then the partial,
            // both as they are on disk.
            let crashed = dir.appendingPathComponent("crashed", isDirectory: true)
            try FileManager.default.createDirectory(at: crashed, withIntermediateDirectories: true)
            let rows = await DownloadStore(fileURL: queue).load()
            var saved = try XCTUnwrap(rows.first)
            try FileManager.default.copyItem(at: saved.partialFileURL,
                                             to: crashed.appendingPathComponent(saved.partialFileURL.lastPathComponent))
            await doomed.cancel(saved.id)

            XCTAssertEqual(saved.status, .downloading, "\(engine)")
            XCTAssertGreaterThanOrEqual(saved.bytesDownloaded, Self.size / 8, "\(engine): the crash lost the progress")

            saved.destinationFolder = crashed
            let after = DownloadStore(fileURL: crashed.appendingPathComponent("queue.json"))
            await after.upsert(saved)
            let relaunched = DownloadEngine(store: after, settings: settings, preferredEngine: { preferred })
            await relaunched.loadPersistedAndResume()
            let end = ContinuousClock().now + .seconds(60)
            while await relaunched.currentDownloads().first?.status.isTerminal != true, ContinuousClock().now < end {
                try await Task.sleep(for: .milliseconds(50))
            }
            let finalRows = await relaunched.currentDownloads()
            try assertCompleted(try XCTUnwrap(finalRows.first), engine: engine, expectedSHA: bench.expectedSHA(Self.size))
        }
    }

    /// Combined connections through the whole app: the default route plus a
    /// second link, for which the loopback interface stands in. Rust only: the
    /// Swift engine's pinned connections can't use loopback, and
    /// `BondingCoordinatorTests` covers it with a stub.
    func test_combinedLinks() async throws {
        let server = try requireServer()
        let links = [NetworkLink(id: "en0", displayName: "Wi-Fi", kind: .wifi, addresses: ["127.0.0.1"], isDefaultRoute: true),
                     NetworkLink(id: "lo0", displayName: "iPhone USB", kind: .tethered, addresses: ["127.0.0.1"], isDefaultRoute: false)]
        let bench = try BenchServer(binary: server, args: ["--rate-per-conn", "2M"])
        defer { bench.stop() }
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var settings = AppSettings()
        settings.completionNotificationsEnabled = false
        settings.bonding = BondingSettings(enabled: true)
        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        await store.upsert(newDownload(bench, dir: dir))
        let app = DownloadEngine(store: store, settings: settings, linkProvider: StubLinkProvider(links),
                                 preferredEngine: { .rust })
        let events = app.events
        let watcher = Task {
            var most: [String: Int64] = [:]
            for await event in events {
                switch event {
                case .snapshot(let s): for l in s.links { most[l.linkID] = max(most[l.linkID] ?? 0, l.bytesThisSession) }
                case .stateChanged(let d) where d.status.isTerminal: return most
                default: break
                }
            }
            return most
        }
        await app.loadPersistedAndResume()
        let end = ContinuousClock().now + .seconds(30)
        while await app.currentDownloads().first?.status.isTerminal != true, ContinuousClock().now < end {
            try await Task.sleep(for: .milliseconds(50))
        }
        let rows = await app.currentDownloads()
        try assertCompleted(try XCTUnwrap(rows.first), engine: .rust, expectedSHA: bench.expectedSHA(Self.size))
        let ran = await app.diagnostics(for: rows[0].id) ?? ""
        XCTAssertTrue(ran.contains("Engine: Rust"), ran)
        let carried = await watcher.value
        XCTAssertGreaterThan(carried["en0"] ?? 0, 0, "\(carried)")
        XCTAssertGreaterThan(carried["lo0"] ?? 0, 0, "\(carried)")
        await app.suspendAllForShutdown()
    }

    /// A server that never says how big the file is.
    func test_unknownSize() async throws {
        let body = Data((0..<3_000_000).map { UInt8($0 % 251) })
        let server = try NoLengthServer(body: body)
        defer { server.stop() }
        let port = try await server.port()
        for engine in ParityEngine.allCases {
            let dir = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let recorder = Recorder()
            let download = Download(url: URL(string: "http://127.0.0.1:\(port)/f.bin")!, destinationFolder: dir, filename: "parity.bin")
            let job = makeJob(engine, download: download, dir: dir, recorder: recorder)
            await job.start()
            let final = try await recorder.waitForTerminal(deadline: .seconds(20))
            try assertCompleted(final, engine: engine, expectedSHA: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
            XCTAssertEqual(final.totalBytes, Int64(body.count), "\(engine)")
            XCTAssertEqual(final.bytesDownloaded, Int64(body.count), "\(engine)")
            XCTAssertFalse(final.supportsRange, "\(engine)")
        }
    }

    /// Rust can't answer a Digest challenge, so the Swift engine takes over and
    /// finishes without the user noticing.
    func test_rustFallsBackToSwift() async throws {
        let body = Data((0..<200_000).map { UInt8($0 % 251) })
        let server = try NoLengthServer(body: body, digestFirst: true)
        defer { server.stop() }
        let port = try await server.port()
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var settings = AppSettings()
        settings.completionNotificationsEnabled = false
        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        await store.upsert(Download(url: URL(string: "http://127.0.0.1:\(port)/f.bin")!, destinationFolder: dir, filename: "f.bin"))
        let statsURL = dir.appendingPathComponent("stats.jsonl")
        let engine = DownloadEngine(store: store, settings: settings, preferredEngine: { .rust },
                                    statsLog: EngineStatsLog(fileURL: statsURL))
        await engine.loadPersistedAndResume()
        let end = ContinuousClock().now + .seconds(30)
        while await engine.currentDownloads().first?.status != .completed, ContinuousClock().now < end {
            try await Task.sleep(for: .milliseconds(50))
        }
        let rows = await engine.currentDownloads()
        XCTAssertEqual(rows.first?.status, .completed, rows.first?.error ?? "")
        XCTAssertEqual(try rows.first.map { try Data(contentsOf: $0.destinationURL) }, body)

        // The finished download still says which engine ran it, and why.
        let id = try XCTUnwrap(rows.first?.id)
        while !FileManager.default.fileExists(atPath: statsURL.path), ContinuousClock().now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        let report = await engine.diagnostics(for: id) ?? ""
        XCTAssertTrue(report.contains("Engine: Swift (Rust handed over: "), report)
        let stats = try String(contentsOf: statsURL, encoding: .utf8)
        XCTAssertTrue(stats.contains(#""engine":"swift""#) && stats.contains(#""fallback":"#), stats)
        XCTAssertFalse(stats.contains("127.0.0.1") || stats.contains("f.bin"), "stats must not say what was downloaded: \(stats)")
        await engine.suspendAllForShutdown()
    }

    /// Answers every request with the whole body, no Content-Length, and closes.
    /// `digestFirst`: asks for a Digest sign-in, but only the first time.
    private final class NoLengthServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "no-length-server")

        private var challenge: Bool // only touched on `queue`

        init(body: Data, digestFirst: Bool = false) throws {
            challenge = digestFirst
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self, queue] connection in
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
                    if let self, challenge {
                        challenge = false
                        let refusal = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"x\", nonce=\"n\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(refusal.utf8), contentContext: .finalMessage, isComplete: true,
                                        completion: .contentProcessed { _ in })
                        return
                    }
                    var reply = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8)
                    if data?.starts(with: Data("HEAD".utf8)) != true { reply.append(body) }
                    connection.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                }
            }
            listener.start(queue: queue)
        }

        func port() async throws -> UInt16 {
            for _ in 0..<250 {
                if let port = listener.port?.rawValue, port != 0 { return port }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw Timeout(what: "the test server")
        }

        func stop() { listener.cancel() }
    }

    private func watch(_ engine: DownloadEngine, until done: (DownloadInspection) -> Bool, deadline: Duration) async throws -> DownloadInspection {
        let end = ContinuousClock().now + deadline
        while ContinuousClock().now < end {
            if let d = await engine.currentDownloads().first, let i = await engine.inspection(for: d.id), done(i) { return i }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Timeout(what: "the engine")
    }

    // MARK: - Running

    private func runEveryEngine(serverArgs: [String], deadline: Duration = .seconds(60)) async throws {
        let server = try requireServer()
        for engine in ParityEngine.allCases {
            let bench = try BenchServer(binary: server, args: serverArgs)
            defer { bench.stop() }
            let dir = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let recorder = Recorder()
            let job = makeJob(engine, download: newDownload(bench, dir: dir), dir: dir, recorder: recorder)
            await job.start()
            let final: Download
            do {
                final = try await recorder.waitForTerminal(deadline: deadline)
            } catch {
                let report = await job.diagnosticsReport()
                XCTFail("\(engine) didn't finish in time.\n\(report)")
                await job.cancelAndDiscard()
                throw error
            }
            try assertCompleted(final, engine: engine, expectedSHA: bench.expectedSHA(Self.size))
        }
    }

    private func makeJob(_ engine: ParityEngine, download: Download, dir: URL, recorder: Recorder) -> any HTTPDownloadJob {
        switch engine {
        case .swift:
            return DownloadCoordinator(
                download: download,
                session: URLSessionFactory.makeSession(),
                // A private store, so learned caps never leak between scenarios or into the app.
                hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent(".hostcaps.json")),
                systemProxyCheck: { _ in false },
                onStateChange: { await recorder.state($0) },
                onSnapshot: { await recorder.snapshot($0) }
            )
        case .rust:
            return RustDownloadJob(
                download: download,
                hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent(".hostcaps.json")),
                onStateChange: { await recorder.state($0) },
                onSnapshot: { await recorder.snapshot($0) }
            )
        }
    }

    private func newDownload(_ bench: BenchServer, dir: URL) -> Download {
        var d = Download(url: bench.url(forSize: Self.size), destinationFolder: dir, filename: "parity.bin")
        d.threadCount = 8
        return d
    }

    private func assertCompleted(_ d: Download, engine: ParityEngine, expectedSHA: String) throws {
        XCTAssertEqual(d.status, .completed, "\(engine): \(d.error ?? "no error")")
        guard d.status == .completed else { return }
        XCTAssertEqual(d.destinationURL.lastPathComponent, "parity.bin", "\(engine): final filename")
        XCTAssertEqual(try Self.sha256(of: d.destinationURL), expectedSHA, "\(engine): file contents")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.partialFileURL.path), "\(engine): partial left behind")
        XCTAssertLessThanOrEqual(d.chunks.count, 1, "\(engine): pieces not collapsed")
    }

    // MARK: - Helpers

    private func requireServer() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["MACGET_PARITY_SERVER"], !path.isEmpty else {
            throw XCTSkip("Parity: set TEST_RUNNER_MACGET_PARITY_SERVER to a built bench-server")
        }
        return URL(fileURLWithPath: path)
    }

    private func scratchDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func sha256(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let data = try fh.read(upToCount: 4 << 20), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    struct Timeout: Error, CustomStringConvertible {
        let what: String
        var description: String { "Timed out waiting for \(what)" }
    }

    /// Collects a job's callbacks and lets the test wait on them.
    private actor Recorder {
        private(set) var latest: Download?
        private(set) var bytes: Int64 = 0
        private(set) var firstBytes: Int64?

        func state(_ d: Download) { latest = d }

        func snapshot(_ s: DownloadSnapshot) {
            bytes = s.bytesDownloaded
            if firstBytes == nil, s.bytesDownloaded > 0 { firstBytes = s.bytesDownloaded }
        }

        func waitForTerminal(deadline: Duration) async throws -> Download {
            try await poll("a finished download", deadline: deadline) { self.latest.flatMap { $0.status.isTerminal ? $0 : nil } }
        }

        func waitForStatus(_ status: DownloadStatus, deadline: Duration) async throws -> Download {
            try await poll("status \(status)", deadline: deadline) { self.latest.flatMap { $0.status == status ? $0 : nil } }
        }

        func waitForBytes(atLeast n: Int64, deadline: Duration) async throws {
            _ = try await poll("\(n) bytes", deadline: deadline) { self.bytes >= n ? true : nil }
        }

        private func poll<T>(_ what: String, deadline: Duration, _ check: () -> T?) async throws -> T {
            let clock = ContinuousClock()
            let end = clock.now + deadline
            while clock.now < end {
                if let value = check() { return value }
                try await Task.sleep(for: .milliseconds(50))
            }
            if let value = check() { return value }
            throw Timeout(what: what)
        }
    }

    /// One `bench-server serve` process on a free loopback port.
    private final class BenchServer {
        private let process = Process()
        /// Signalled on exit. `Process.waitUntilExit()` can miss the exit and
        /// wait forever when called from a Swift concurrency thread.
        private let exited = DispatchSemaphore(value: 0)
        private let binary: URL
        let port: Int

        init(binary: URL, args: [String]) throws {
            self.binary = binary
            let out = Pipe()
            process.executableURL = binary
            process.arguments = ["serve", "--port", "0"] + args
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [exited] _ in exited.signal() }
            try process.run()
            // First line: "listening 127.0.0.1:<port>".
            var line = Data()
            let handle = out.fileHandleForReading
            while !line.contains(UInt8(ascii: "\n")) {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                line.append(chunk)
            }
            let text = String(decoding: line, as: UTF8.self)
            guard let portText = text.split(separator: ":").last?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let port = Int(portText) else {
                process.terminate()
                throw Timeout(what: "bench-server to print its port (got \"\(text)\")")
            }
            self.port = port
        }

        func url(forSize size: Int64) -> URL {
            URL(string: "http://127.0.0.1:\(port)/gen/\(size).bin")!
        }

        func expectedSHA(_ size: Int64) throws -> String {
            let p = Process()
            let out = Pipe()
            p.executableURL = binary
            p.arguments = ["sha256", String(size)]
            p.standardOutput = out
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()  // returns when it exits
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func stop() {
            if process.isRunning { process.terminate() }
            _ = exited.wait(timeout: .now() + 5)
        }
    }
}
