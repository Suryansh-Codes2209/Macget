import XCTest
@testable import Macget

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
        SlowProbeURLProtocol.body = Data((0..<100_000).map { UInt8($0 & 0xFF) })
        SlowProbeURLProtocol.probeDelay = 0
        SlowProbeURLProtocol.tally.reset()
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        let orphan = Download(url: URL(string: "https://example.com/orphan.bin")!,
                              destinationFolder: dir, filename: "orphan.bin",
                              status: .downloading, threadCount: 1)
        await store.upsert(orphan)
        await store.flushIfNeeded()

        let engine = DownloadEngine(store: store, settings: AppSettings(defaultDestination: dir, resumeOnLaunch: true),
                                    session: stubSession(SlowProbeURLProtocol.self))
        await engine.loadPersistedAndResume()
        try await Task.sleep(for: .seconds(3))

        let status = await engine.currentDownloads().first?.status
        XCTAssertGreaterThan(SlowProbeURLProtocol.tally.headCount + SlowProbeURLProtocol.tally.getCount, 0,
                             "no request was ever made for the persisted .downloading item")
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

    /// H3: a failed torrent job is never removed from `torrents`, so it keeps a
    /// concurrency slot forever and blocks its own resume.
    func test_H3_failedTorrentReleasesItsSlot() async throws {
        try XCTSkipIf(TorrentToolLocator.locate() == nil, "aria2c not installed")
        SlowProbeURLProtocol.body = Data((0..<100_000).map { UInt8($0 & 0xFF) })
        SlowProbeURLProtocol.probeDelay = 0
        SlowProbeURLProtocol.tally.reset()
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        let settings = AppSettings(defaultDestination: dir, defaultThreadCount: 1, maxConcurrentDownloads: 1,
                                   torrentsEnabled: true, torrentDHTEnabled: false,
                                   torrentAddPublicTrackers: false, torrentAutoPortMapping: false)
        let engine = DownloadEngine(store: store, settings: settings, session: stubSession(SlowProbeURLProtocol.self))

        // Not a valid .torrent -> aria2 rejects the add -> TorrentJob.fail().
        let tid = await engine.addTorrent(torrentData: Data("not a torrent".utf8), destinationFolder: dir, suggestedName: "bad")
        var tStatus: DownloadStatus?
        for _ in 0..<100 {
            tStatus = await engine.currentDownloads().first(where: { $0.id == tid })?.status
            if tStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("H3 torrent status = \(String(describing: tStatus))")
        XCTAssertEqual(tStatus, .failed, "precondition: torrent should have failed")

        let hid = await engine.add(url: URL(string: "https://example.com/after.bin")!, destinationFolder: dir,
                                   filename: "after.bin", threadCount: 1)
        try await Task.sleep(for: .seconds(3))
        let hStatus = await engine.currentDownloads().first(where: { $0.id == hid })?.status
        print("H3 http status = \(String(describing: hStatus)) head=\(SlowProbeURLProtocol.tally.headCount)")

        // And the failed torrent itself can never be retried.
        await engine.resume(tid!)
        try await Task.sleep(for: .seconds(3))
        let retried = await engine.currentDownloads().first(where: { $0.id == tid })?.status
        print("H3 torrent after resume = \(String(describing: retried))")

        await engine.suspendAllForShutdown()
        await Aria2Daemon.shared.shutdown()
        XCTAssertEqual(hStatus, .completed, "HTTP download never got the slot held by the failed torrent")
        XCTAssertNotEqual(retried, .queued, "resumed torrent is stranded in .queued")
    }

    /// H3b: a paused torrent releases its slot, and Resume re-adds it to aria2
    /// instead of stranding it in .queued (or failing "already registered").
    func test_H3b_pausedTorrentReleasesSlotAndResumes() async throws {
        try XCTSkipIf(TorrentToolLocator.locate() == nil, "aria2c not installed")
        SlowProbeURLProtocol.body = Data((0..<100_000).map { UInt8($0 & 0xFF) })
        SlowProbeURLProtocol.probeDelay = 0
        SlowProbeURLProtocol.tally.reset()
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DownloadStore(fileURL: dir.appendingPathComponent("queue.json"))
        let settings = AppSettings(defaultDestination: dir, defaultThreadCount: 1, maxConcurrentDownloads: 1,
                                   torrentsEnabled: true, torrentDHTEnabled: false,
                                   torrentAddPublicTrackers: false, torrentAutoPortMapping: false)
        let engine = DownloadEngine(store: store, settings: settings, session: stubSession(SlowProbeURLProtocol.self))
        // No DHT, no trackers: the magnet sits in its metadata phase, "downloading".
        let hash = (0..<40).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
        let tid = await engine.addTorrent(magnet: URL(string: "magnet:?xt=urn:btih:\(hash)&dn=idle")!, destinationFolder: dir)!
        func status(_ id: UUID) async -> DownloadStatus? { await engine.currentDownloads().first(where: { $0.id == id })?.status }
        for _ in 0..<100 where await status(tid) != .downloading { try await Task.sleep(for: .milliseconds(100)) }
        let started = await status(tid)
        XCTAssertEqual(started, .downloading, "precondition: torrent should be running")

        await engine.pause(tid)
        let hid = await engine.add(url: URL(string: "https://example.com/after-pause.bin")!, destinationFolder: dir,
                                   filename: "after-pause.bin", threadCount: 1)
        for _ in 0..<50 where await status(hid) != .completed { try await Task.sleep(for: .milliseconds(100)) }
        let hStatus = await status(hid)

        await engine.resume(tid)
        for _ in 0..<50 where await status(tid) != .downloading { try await Task.sleep(for: .milliseconds(100)) }
        let resumed = await status(tid)
        let err = await engine.currentDownloads().first(where: { $0.id == tid })?.error

        await engine.suspendAllForShutdown()
        await Aria2Daemon.shared.shutdown()
        XCTAssertEqual(hStatus, .completed, "HTTP download never got the slot held by the paused torrent")
        XCTAssertEqual(resumed, .downloading, "resumed torrent is \(String(describing: resumed)) (\(err ?? "no error"))")
    }
}
