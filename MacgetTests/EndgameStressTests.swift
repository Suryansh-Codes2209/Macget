import XCTest
@testable import Macget

final class PacedRangeURLProtocol: URLProtocol {
    nonisolated(unsafe) static var totalBytes: Int64 = 0
    nonisolated(unsafe) static var sliceDelay: TimeInterval = 0.004
    nonisolated(unsafe) static var failProbability: Double = 0
    nonisolated(unsafe) static var refuseProbability: Double = 0
    nonisolated(unsafe) static let counter = RequestTally()
    nonisolated(unsafe) static var failRequestNumber = -1
    nonisolated(unsafe) static var failCode: URLError.Code = .cannotFindHost
    nonisolated(unsafe) static var epoch = Date()
    nonisolated(unsafe) static var blips: [(Double, Double)] = []
    /// While set and in the future, the server keeps connections open but sends
    /// nothing — a live-but-silent link, which only the stall watchdog catches.
    nonisolated(unsafe) static var silentUntil: Date?
    static var isSilent: Bool { silentUntil.map { Date() < $0 } ?? false }
    static var inBlip: Bool { let t = Date().timeIntervalSince(epoch); return blips.contains { t >= $0.0 && t < $0.1 } }
    static let queue = DispatchQueue(label: "paced", attributes: .concurrent)

    private let lock = NSLock()
    private var stopped = false
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    static func byte(_ o: Int64) -> UInt8 { UInt8(truncatingIfNeeded: (o &* 31) &+ (o >> 16)) }
    static func slice(_ lower: Int64, _ count: Int) -> Data {
        var d = Data(count: count)
        d.withUnsafeMutableBytes { p in
            let b = p.bindMemory(to: UInt8.self)
            for i in 0..<count { b[i] = byte(lower + Int64(i)) }
        }
        return d
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let total = Self.totalBytes
        if request.httpMethod == "HEAD" {
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(total), "Accept-Ranges": "bytes", "ETag": "\"v1\""])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.counter.recordGet()
        if Self.inBlip { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        if Self.counter.getCount == Self.failRequestNumber { client?.urlProtocol(self, didFailWithError: URLError(Self.failCode)); return }
        guard let h = request.value(forHTTPHeaderField: "Range"), h.hasPrefix("bytes=") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        let parts = h.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        let lower = Int64(parts[0])!, upper = Int64(parts[1])!
        if Double.random(in: 0..<1) < Self.refuseProbability {
            let resp = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": String(upper - lower + 1),
                           "Content-Range": "bytes \(lower)-\(upper)/\(total)", "Accept-Ranges": "bytes"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        let failAfter: Int64? = Double.random(in: 0..<1) < Self.failProbability
            ? Int64.random(in: 0...(upper - lower)) : nil
        Self.queue.async { [self] in
            var off = lower
            while off <= upper {
                if isStopped { return }
                while Self.isSilent, !isStopped { Thread.sleep(forTimeInterval: 0.05) }
                if isStopped { return }
                if Self.inBlip { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
                if let failAfter, off - lower >= failAfter {
                    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
                }
                let n = Int(min(65536, upper - off + 1))
                client?.urlProtocol(self, didLoad: Self.slice(off, n))
                off += Int64(n)
                Thread.sleep(forTimeInterval: Self.sliceDelay)
            }
            if isStopped { return }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
}

private actor StateLog {
    var states: [(DownloadStatus, String?, Int64, Int)] = []
    func add(_ d: Download) { states.append((d.status, d.error, d.bytesDownloaded, d.chunks.count)) }
}

final class EndgameStressTests: XCTestCase {
    /// E1–E3 are timing-based soak tests (minutes each, wall-clock deadlines) and
    /// flake on shared CI runners. Run them locally with
    /// `TEST_RUNNER_MACGET_STRESS=1 xcodebuild test … -only-testing:MacgetTests/EndgameStressTests`.
    static var stressEnabled: Bool { ProcessInfo.processInfo.environment["MACGET_STRESS"] == "1" }

    private func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [PacedRangeURLProtocol.self]
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }

    private func runOnce(total: Int64, threads: Int, label: String) async throws -> String {
        PacedRangeURLProtocol.totalBytes = total
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-endgame-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var d = Download(url: URL(string: "https://endgame.example.com/big.bin")!, destinationFolder: dir, filename: "big.bin")
        d.threadCount = threads
        let log = StateLog()
        let c = DownloadCoordinator(download: d, session: session(),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            onStateChange: { await log.add($0) }, onSnapshot: { _ in })
        await c.start()
        let start = Date()
        var terminalAt: Date?
        while Date().timeIntervalSince(start) < 240 {
            try await Task.sleep(for: .milliseconds(100))
            let s = await log.states
            if terminalAt == nil, s.contains(where: { $0.0.isTerminal }) { terminalAt = Date() }
            if let t = terminalAt, Date().timeIntervalSince(t) > 1.0 { break }
        }
        let states = await log.states
        let insp = await c.inspectionSnapshot()
        var verdict = states.map { "\($0.0.rawValue)[\($0.1 ?? "")] bytes=\($0.2) chunks=\($0.3)" }.joined(separator: " -> ")
        verdict += " | splits=\(insp.splitCount) t=\(String(format: "%.1f", Date().timeIntervalSince(start)))s"
        let final = dir.appendingPathComponent("big.bin")
        if let fh = try? FileHandle(forReadingFrom: final) {
            var off: Int64 = 0; var bad: Int64 = -1
            while let data = try fh.read(upToCount: 1 << 20), !data.isEmpty {
                let exp = PacedRangeURLProtocol.slice(off, data.count)
                if data != exp { bad = off; break }
                off += Int64(data.count)
            }
            verdict += " | file size=\(off) firstBadMiB=\(bad)"
        } else { verdict += " | NO FINAL FILE" }
        print("ENDGAME \(label): \(verdict)")
        return verdict
    }

    func test_E3_blipDrainsWave() async throws {
        try XCTSkipUnless(Self.stressEnabled, "Soak test: run with TEST_RUNNER_MACGET_STRESS=1")
        PacedRangeURLProtocol.failProbability = 0; PacedRangeURLProtocol.refuseProbability = 0
        PacedRangeURLProtocol.sliceDelay = 0.02
        var bad: [String] = []
        for (i, blip) in [(3.0, 20.0), (8.5, 25.0), (9.5, 26.0), (2.0, 12.0)].enumerated() {
            PacedRangeURLProtocol.epoch = Date(); PacedRangeURLProtocol.blips = [blip]
            let v = try await runOnce(total: 256 * 1024 * 1024 + 777, threads: 8, label: "E3#\(i)")
            if !v.contains("completed[]") || v.contains("failed") || v.contains("NO FINAL") || !v.contains("firstBadMiB=-1") { bad.append(v) }
            else { bad.append("OK " + v) }
        }
        PacedRangeURLProtocol.blips = []; PacedRangeURLProtocol.sliceDelay = 0.004
        XCTAssertTrue(bad.allSatisfy { $0.hasPrefix("OK") }, bad.joined(separator: "\n"))
    }

    private func drive(_ d: Download, dir: URL) async throws -> Download? {
        let log = StateLog()
        let c = DownloadCoordinator(download: d, session: session(),
            hostCapStore: HostCapStore(fileURL: dir.appendingPathComponent("caps.json")),
            onStateChange: { await log.add($0) }, onSnapshot: { _ in })
        await c.start()
        for _ in 0..<600 {
            try await Task.sleep(for: .milliseconds(100))
            if await log.states.contains(where: { $0.0.isTerminal }) { break }
        }
        return await c.currentDownload
    }

    /// One DNS hiccup on one ranged request must not fail the whole download.
    func test_E4_singleTransientDNSErrorDoesNotFailDownload() async throws {
        XCTAssertTrue(DownloadCoordinator.isRetryable(URLError(.cannotFindHost)), "cannotFindHost treated as permanent")
        XCTAssertTrue(DownloadCoordinator.isRetryable(URLError(.secureConnectionFailed)), "secureConnectionFailed treated as permanent")
        XCTAssertTrue(DownloadCoordinator.isRetryable(URLError(.cannotDecodeContentData)), "cannotDecodeContentData treated as permanent")
        XCTAssertTrue(DownloadCoordinator.isRetryable(URLError(.dataNotAllowed)), "dataNotAllowed treated as permanent")
        XCTAssertFalse(DownloadCoordinator.isRetryable(URLError(.badURL)))
        XCTAssertFalse(DownloadCoordinator.isRetryable(URLError(.serverCertificateUntrusted)))
        XCTAssertFalse(DownloadCoordinator.isRetryable(URLError(.userAuthenticationRequired)))
        XCTAssertFalse(DownloadCoordinator.isRetryable(URLError(.fileDoesNotExist)))

        PacedRangeURLProtocol.failProbability = 0; PacedRangeURLProtocol.refuseProbability = 0
        PacedRangeURLProtocol.blips = []; PacedRangeURLProtocol.sliceDelay = 0.004
        PacedRangeURLProtocol.totalBytes = 48 * 1024 * 1024
        PacedRangeURLProtocol.counter.reset()
        PacedRangeURLProtocol.failCode = .cannotFindHost
        PacedRangeURLProtocol.failRequestNumber = 12   // a late (endgame) request
        defer { PacedRangeURLProtocol.failRequestNumber = -1 }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-e4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var d = Download(url: URL(string: "https://endgame.example.com/big.bin")!, destinationFolder: dir, filename: "big.bin")
        d.threadCount = 8
        let first = try await drive(d, dir: dir)
        XCTAssertEqual(first?.status, .completed, "transient DNS error failed the download: \(first?.error ?? "nil")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("big.bin").path))
    }

    /// Resume of a record whose pieces are all complete but whose partial is gone,
    /// while the finished file already sits at the destination (crash between the
    /// move and the state write): adopt the existing file, never fabricate a
    /// zero-filled "(2)" copy.
    func test_E5_resumeWithCompleteChunksAndFinalFileAdoptsIt() async throws {
        PacedRangeURLProtocol.failRequestNumber = -1
        let total: Int64 = 4 * 1024 * 1024
        PacedRangeURLProtocol.totalBytes = total
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-e5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try PacedRangeURLProtocol.slice(0, Int(total)).write(to: dir.appendingPathComponent("big.bin"))  // the real, already-finalized file
        let d = Download(url: URL(string: "https://endgame.example.com/big.bin")!, destinationFolder: dir, filename: "big.bin",
                         totalBytes: total, status: .queued, threadCount: 8, supportsRange: true,
                         chunks: [Chunk(startByte: 0, endByte: total - 1, bytesWritten: total)])
        PacedRangeURLProtocol.counter.reset()
        let out = try await drive(d, dir: dir)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()) ?? []
        XCTAssertEqual(out?.status, .completed)
        XCTAssertEqual(out?.filename, "big.bin")
        XCTAssertEqual(names.filter { !$0.hasPrefix(".") && $0 != "caps.json" }, ["big.bin"], "a duplicate was created: \(names)")
        let data = try Data(contentsOf: dir.appendingPathComponent("big.bin"))
        XCTAssertEqual(data, PacedRangeURLProtocol.slice(0, Int(total)))
    }

    /// Resume of a record with recorded progress but no partial file on disk
    /// (deleted, or a different volume) must re-download those bytes instead of
    /// treating the zero-filled holes of a fresh sparse file as done.
    func test_E5b_resumeWithProgressButMissingPartialRedownloads() async throws {
        PacedRangeURLProtocol.failRequestNumber = -1
        PacedRangeURLProtocol.failProbability = 0; PacedRangeURLProtocol.refuseProbability = 0
        PacedRangeURLProtocol.blips = []; PacedRangeURLProtocol.sliceDelay = 0.001
        let total: Int64 = 4 * 1024 * 1024
        PacedRangeURLProtocol.totalBytes = total
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-e5b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let half = total / 2
        let d = Download(url: URL(string: "https://endgame.example.com/big.bin")!, destinationFolder: dir, filename: "big.bin",
                         totalBytes: total, status: .queued, threadCount: 2, supportsRange: true,
                         chunks: [Chunk(startByte: 0, endByte: half - 1, bytesWritten: half),
                                  Chunk(startByte: half, endByte: total - 1, bytesWritten: half / 2)])
        let out = try await drive(d, dir: dir)
        XCTAssertEqual(out?.status, .completed)
        let data = try Data(contentsOf: dir.appendingPathComponent(out?.filename ?? "?"))
        XCTAssertEqual(data, PacedRangeURLProtocol.slice(0, Int(total)), "resumed file contains fabricated bytes")
    }

    func test_E1_cleanServer() async throws {
        try XCTSkipUnless(Self.stressEnabled, "Soak test: run with TEST_RUNNER_MACGET_STRESS=1")
        PacedRangeURLProtocol.failProbability = 0; PacedRangeURLProtocol.refuseProbability = 0
        var bad: [String] = []
        for i in 0..<6 {
            let v = try await runOnce(total: 48 * 1024 * 1024 + 12345, threads: 8, label: "E1#\(i)")
            if !v.contains("completed[]") || v.contains("failed") || v.contains("NO FINAL") || !v.contains("firstBadMiB=-1") { bad.append(v) }
        }
        XCTAssertTrue(bad.isEmpty, bad.joined(separator: "\n"))
    }

    func test_E2_flakyServer() async throws {
        try XCTSkipUnless(Self.stressEnabled, "Soak test: run with TEST_RUNNER_MACGET_STRESS=1")
        PacedRangeURLProtocol.failProbability = 0.25; PacedRangeURLProtocol.refuseProbability = 0.1
        var bad: [String] = []
        for i in 0..<5 {
            let v = try await runOnce(total: 48 * 1024 * 1024 + 12345, threads: 8, label: "E2#\(i)")
            if !v.contains("completed[]") || v.contains("failed") || v.contains("NO FINAL") || !v.contains("firstBadMiB=-1") { bad.append(v) }
        }
        XCTAssertTrue(bad.isEmpty, bad.joined(separator: "\n"))
    }
}
