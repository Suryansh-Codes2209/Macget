import XCTest
@testable import Macget

/// Counts what a stub server was asked for.
final class RequestTally: @unchecked Sendable {
    private let lock = NSLock()
    private var heads = 0, gets = 0
    var headCount: Int { lock.withLock { heads } }
    var getCount: Int { lock.withLock { gets } }
    func recordHead() { lock.withLock { heads += 1 } }
    func recordGet() { lock.withLock { gets += 1 } }
    func reset() { lock.withLock { heads = 0; gets = 0 } }
}

/// HEAD -> 405, GET -> 200 (Range ignored) whose body never finishes.
final class EndlessBodyURLProtocol: URLProtocol {
    nonisolated(unsafe) static let tally = RequestTally()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.httpMethod == "HEAD" {
            Self.tally.recordHead()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.tally.recordGet()
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Length": "92000000000"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 65536))
        // never finishes: a 92 GB body is still arriving
    }
    override func stopLoading() {}
}

final class StuckReproTests: XCTestCase {

    private func stubSession(_ cls: AnyClass) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [cls]
        return URLSession(configuration: config)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-stuck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// H1: a record persisted as `.downloading` (crash, force-quit, Xcode stop,
    /// or the lost shutdown write in H2) is never scheduled on relaunch.
    func test_H1_persistedDownloadingItemIsResumedOnLaunch() async throws {
        let downloads = ScriptedDownloads()
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        let orphan = Download(url: URL(string: "https://example.com/orphan.bin")!,
                              destinationFolder: dir, filename: "orphan.bin",
                              status: .downloading, threadCount: 1)
        await store.upsert(orphan)
        await store.flushIfNeeded()

        let engine = DownloadEngine(store: store, settings: AppSettings(defaultDestination: dir, resumeOnLaunch: true),
                                    startSession: downloads.start)
        await engine.loadPersistedAndResume()
        try await Task.sleep(for: .seconds(3))

        let status = await engine.currentDownloads().first?.status
        XCTAssertEqual(downloads.specs.count, 1, "the persisted .downloading item was never started")
        XCTAssertEqual(status, .completed, "item is stranded in \(String(describing: status))")
        await engine.suspendAllForShutdown()
    }

    /// H2: two upserts inside the 500 ms debounce — the first is lost.
    func test_H2_storeKeepsBothUpsertsInsideDebounceWindow() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        var a = Download(url: URL(string: "https://example.com/a")!, destinationFolder: dir, filename: "a", status: .downloading)
        var b = Download(url: URL(string: "https://example.com/b")!, destinationFolder: dir, filename: "b", status: .downloading)
        await store.upsert(a); await store.upsert(b)
        await store.flushIfNeeded()
        let seeded = await store.load()
        print("H2 seeded count = \(seeded.count)")
        // shutdown: both coordinators report .paused back-to-back
        a.status = .paused; b.status = .paused
        await store.upsert(a)
        await store.upsert(b)
        await store.flushIfNeeded()
        let loaded = await store.load()
        print("H2 statuses = \(loaded.map { "\($0.filename)=\($0.status.rawValue)" })")
        XCTAssertEqual(loaded.count, 2)
        XCTAssertTrue(loaded.allSatisfy { $0.status == .paused }, "a state change was lost: \(loaded.map(\.status))")
    }

    /// H4: HEAD rejected + server ignores Range -> the probe buffers the whole body.
    func test_H4_probeDoesNotWaitForWholeBodyWhenRangeIgnored() async throws {
        EndlessBodyURLProtocol.tally.reset()
        let session = stubSession(EndlessBodyURLProtocol.self)
        let done = expectation(description: "probe returns")
        let task = Task {
            let r = try? await RangeProbe.probe(url: URL(string: "https://example.com/big.iso")!, session: session)
            print("H4 probe result total=\(String(describing: r?.totalBytes)) ranges=\(String(describing: r?.acceptsRanges))")
            done.fulfill()
        }
        let result = await XCTWaiter().fulfillment(of: [done], timeout: 5)
        print("H4 head=\(EndlessBodyURLProtocol.tally.headCount) get=\(EndlessBodyURLProtocol.tally.getCount)")
        task.cancel()
        XCTAssertEqual(result, .completed, "probe still waiting on the response body after 5 s")
    }
}
