import CryptoKit
import XCTest
@testable import Macget

/// The torrent messages, checked against the fixtures the Rust tests use.
final class RustTorrentMessagesTests: XCTestCase {
    private func fixture(_ name: String) throws -> [Data] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fixtures/\(name)", withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { Data($0.utf8) }
    }

    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    func test_eventsDecode() throws {
        func progress(_ state: RustTorrentEvent.Progress.State) -> RustTorrentEvent {
            .progress(.init(state: state, bytes: 600, total: 1000, uploaded: 50, downloadSpeed: 100, uploadSpeed: 20, peers: 5, seeders: 3))
        }
        let events = try fixture("torrent_events.jsonl").map { try JSONDecoder().decode(RustTorrentEvent.self, from: $0) }
        XCTAssertEqual(events, [
            .resolving,
            .metadata(.init(name: "set", infoHash: "08ada5a7a6183aae1e09d831df6748d566095a10", total: 1000, private: true,
                            files: [.init(index: 1, path: "/tmp/downloads/set/a.bin", length: 400, selected: true),
                                    .init(index: 3, path: "/tmp/downloads/set/sub/b.bin", length: 600, selected: false)],
                            torrent: Data("de".utf8))),
            progress(.checking), progress(.downloading), progress(.seeding),
            .done(uploaded: 1000), .stopped(uploaded: 50),
        ] + RustTorrentEvent.FailureKind.allCases.map { .failed($0, message: "why") })
        XCTAssertEqual(events.map(\.isTerminal), Array(repeating: false, count: 5) + Array(repeating: true, count: 8))
    }

    func test_whatTheAppSendsIsAsInTheFixtures() throws {
        func check(_ values: [any Encodable], _ file: String) throws {
            XCTAssertEqual(try values.map { try object(JSONEncoder().encode($0)) }, try fixture(file).map(object), file)
        }
        try check([RustTorrentCommand.setFiles([1, 3]), RustTorrentCommand.cancel], "torrent_commands.jsonl")
        try check([
            RustTorrentSpec(magnet: "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10", folder: "/tmp/downloads",
                            publicTrackers: ["udp://tracker.example.com:1337/announce"]),
            RustTorrentSpec(torrent: Data("de".utf8), folder: "/tmp/downloads", files: [1, 3], resume: true, verify: true,
                            maxPeers: 200, seedRatio: 1.5, seedMinutes: 60, uploaded: 1000, peers: ["127.0.0.1:6881"]),
        ], "torrent_specs.jsonl")
        XCTAssertEqual(try object(JSONEncoder().encode(RustTorrentOptions(
            port: 6881, dht: true, requireEncryption: true, folder: "/tmp/state", uploadLimit: 1_000_000, downloadLimit: 2_000_000
        ))), try object(fixture("torrent_options.jsonl")[1]))
    }

    func test_anUnreadableEndIsStillAnEnd() {
        XCTAssertEqual(RustTorrentEvent.parse(Data(#"{"type":"done"}"#.utf8)), .failed(.internal, message: "unreadable done event"))
        XCTAssertNil(RustTorrentEvent.parse(Data(#"{"type":"progress"}"#.utf8)))
    }
}

/// A torrent the test plays by hand. Like the real one, `cancel` ends it.
final class ScriptedTorrent: RustTorrentHandle, @unchecked Sendable {
    let spec: RustTorrentSpec
    let events: AsyncStream<RustTorrentEvent>
    private let continuation: AsyncStream<RustTorrentEvent>.Continuation
    private let lock = NSLock()
    private var _commands: [RustTorrentCommand] = []
    private var ended = false

    init(_ spec: RustTorrentSpec) {
        self.spec = spec
        (events, continuation) = AsyncStream.makeStream(of: RustTorrentEvent.self)
    }

    var commands: [RustTorrentCommand] { lock.withLock { _commands } }

    func emit(_ events: RustTorrentEvent...) {
        for event in events {
            guard lock.withLock({ if ended { return false }; ended = event.isTerminal; return true }) else { return }
            continuation.yield(event)
            if event.isTerminal { continuation.finish() }
        }
    }

    func send(_ command: RustTorrentCommand) -> Bool {
        lock.withLock { _commands.append(command) }
        if command == .cancel { emit(.stopped(uploaded: 7)) }
        return true
    }
}

final class ScriptedTorrents: TorrentEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var _started: [ScriptedTorrent] = []
    private var _forgotten: [String] = []
    private var _shutdowns = 0
    var started: [ScriptedTorrent] { lock.withLock { _started } }
    var forgotten: [String] { lock.withLock { _forgotten } }
    var shutdowns: Int { lock.withLock { _shutdowns } }
    let portStatus = TorrentPortStatus.closedNoMapping

    func start(_ spec: RustTorrentSpec, options: TorrentEngineOptions) async throws -> any RustTorrentHandle {
        let t = ScriptedTorrent(spec)
        lock.withLock { _started.append(t) }
        return t
    }
    func apply(_ options: TorrentEngineOptions) async {}
    func forget(infoHash: String) async { lock.withLock { _forgotten.append(infoHash) } }
    func shutdown() async { lock.withLock { _shutdowns += 1 } }
}

/// `TorrentJob` and the queue around it, on a scripted engine.
final class TorrentJobTests: XCTestCase {
    private var dir: URL!
    private let torrents = ScriptedTorrents()
    private let infoHash = "c9e15763f722f23e98a29decdfae341b98d53056"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-torrent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func makeEngine(_ change: (inout AppSettings) -> Void = { _ in }, downloads: ScriptedDownloads = ScriptedDownloads()) -> DownloadEngine {
        var settings = AppSettings(defaultDestination: dir, maxConcurrentDownloads: 1)
        change(&settings)
        return DownloadEngine(store: DownloadStore(fileURL: dir.appendingPathComponent("queue.json")), settings: settings,
                              startSession: downloads.start, torrentEngine: torrents, linkProvider: StubLinkProvider([]))
    }

    private func addMagnet(to engine: DownloadEngine) async throws -> (UUID, ScriptedTorrent) {
        let before = torrents.started.count
        let magnet = URL(string: "magnet:?xt=urn:btih:\(infoHash)&dn=set")!
        let added = await engine.addTorrent(magnet: magnet, destinationFolder: dir)
        let id = try XCTUnwrap(added)
        try await wait("the start") { self.torrents.started.count == before + 1 }
        return (id, torrents.started[before])
    }

    private func wait(_ what: String, _ check: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out: \(what)")
        throw CancellationError()
    }

    private func row(_ id: UUID, _ engine: DownloadEngine) async -> Download? {
        await engine.currentDownloads().first { $0.id == id }
    }

    private func metadata(selected: Set<Int> = [1, 2], size: Int64 = 500) -> RustTorrentEvent {
        .metadata(.init(name: "Real: name", infoHash: infoHash, total: 2 * size, private: false,
                        files: [1, 2].map { .init(index: $0, path: dir.appendingPathComponent("Real: name/\($0).bin").path, length: size, selected: selected.contains($0)) },
                        torrent: Data("de".utf8)))
    }

    private func progress(_ state: RustTorrentEvent.Progress.State, _ bytes: Int64, of total: Int64 = 1000) -> RustTorrentEvent {
        .progress(.init(state: state, bytes: bytes, total: total, uploaded: 5, downloadSpeed: 2048, uploadSpeed: 20, peers: 5, seeders: 3))
    }

    func test_pauseFreesTheSlotAndResumeCarriesOn() async throws {
        let engine = makeEngine()
        let (id, first) = try await addMagnet(to: engine)
        XCTAssertNotNil(first.spec.magnet)
        XCTAssertNil(first.spec.resume, "nothing in the folder is ours yet")
        first.emit(.resolving, metadata(), progress(.checking, 900), progress(.downloading, 400))
        try await wait("progress") { await self.row(id, engine)?.chunks.isEmpty == false }

        await engine.pause(id)
        var d = await row(id, engine)
        XCTAssertEqual(d?.status, .paused)
        XCTAssertEqual(d?.filename, "Real: name", "as on disk")
        XCTAssertEqual(d?.bytesDownloaded, 400, "what was read while checking isn't progress")
        XCTAssertEqual(d?.uploadedBytes, 7)
        let file = await engine.add(url: URL(string: "https://example.com/a.bin")!, destinationFolder: dir, filename: "a.bin", threadCount: 1)
        try await wait("the file") { await self.row(file, engine)?.status == .completed }

        await engine.resume(id)
        try await wait("the resume") { self.torrents.started.count == 2 }
        let spec = torrents.started[1].spec
        XCTAssertEqual(spec.resume, true)
        XCTAssertEqual(spec.torrent, Data("de".utf8), "not looked up again")
        XCTAssertNil(spec.magnet)
        XCTAssertEqual(spec.uploaded, 7)
        d = await row(id, engine)
        XCTAssertEqual(d?.status, .downloading)
        await engine.suspendAllForShutdown()
        XCTAssertEqual(torrents.shutdowns, 1)
        d = await row(id, engine)
        XCTAssertEqual(d?.status, .downloading, "launch starts it again")
    }

    func test_seedingHoldsNoSlotAndEnds() async throws {
        let engine = makeEngine()
        let snapshots = Task { () -> [DownloadSnapshot] in
            var all: [DownloadSnapshot] = []
            for await case .snapshot(let s) in engine.events where s.torrentPortStatus != nil {
                all.append(s)
                if s.status == .completed, !s.isSeeding { break }
            }
            return all
        }
        let (id, torrent) = try await addMagnet(to: engine)
        try Data().write(to: dir.appendingPathComponent("Real: name.aria2"))
        torrent.emit(metadata(), progress(.downloading, 400), progress(.seeding, 1000))
        try await wait("the end") { await self.row(id, engine)?.status == .completed }
        let file = await engine.add(url: URL(string: "https://example.com/a.bin")!, destinationFolder: dir, filename: "a.bin", threadCount: 1)
        try await wait("the file") { await self.row(file, engine)?.status == .completed }
        torrent.emit(.done(uploaded: 1000))
        try await wait("the uploaded bytes") { await self.row(id, engine)?.uploadedBytes == 1000 }
        let all = await snapshots.value
        XCTAssertEqual(all.map(\.isSeeding), [false, true, false])
        XCTAssertEqual(all.last?.uploadSpeedBytesPerSec, 0)
        XCTAssertEqual(all.first?.etaSeconds ?? 0, 600.0 / 2048, accuracy: 0.001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Real: name.aria2").path))
        await engine.suspendAllForShutdown()
    }

    /// The file in the way is somebody else's: neither a retry nor a removal
    /// may touch it.
    func test_aFileInTheWayStaysSafe() async throws {
        let engine = makeEngine()
        let theirs = dir.appendingPathComponent("Real: name")
        try Data("theirs".utf8).write(to: theirs)
        let (id, first) = try await addMagnet(to: engine)
        first.emit(metadata(), .failed(.fileExists, message: "“Real: name” is already in this folder"))
        try await wait("the failure") { await self.row(id, engine)?.status == .failed }
        let error = await row(id, engine)?.error
        XCTAssertTrue(error?.contains("already there") == true, error ?? "")
        await engine.resume(id)
        try await wait("the retry") { self.torrents.started.count == 2 }
        XCTAssertNil(torrents.started[1].spec.resume)
        await engine.remove(id, deleteFile: true)
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
        XCTAssertEqual(torrents.forgotten, [])
    }

    func test_removingWithFilesDeletesOurs() async throws {
        let engine = makeEngine()
        let (id, torrent) = try await addMagnet(to: engine)
        let ours = dir.appendingPathComponent("Real: name")
        try FileManager.default.createDirectory(at: ours, withIntermediateDirectories: true)
        torrent.emit(metadata(), progress(.downloading, 400))
        try await wait("progress") { await self.row(id, engine)?.chunks.isEmpty == false }
        await engine.remove(id, deleteFile: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ours.path))
        XCTAssertEqual(torrents.forgotten, [infoHash])
        XCTAssertEqual(torrent.commands, [.cancel])
    }

    func test_choosingFilesWhileRunningAndAfterFinishing() async throws {
        let engine = makeEngine()
        let (id, torrent) = try await addMagnet(to: engine)
        torrent.emit(metadata(), progress(.downloading, 400))
        try await wait("progress") { await self.row(id, engine)?.chunks.isEmpty == false }
        await engine.updateTorrentFileSelection(id, selectedIndices: [2])
        XCTAssertEqual(torrent.commands, [.setFiles([2])], "no restart")
        torrent.emit(progress(.seeding, 500, of: 500))
        try await wait("the end") { await self.row(id, engine)?.status == .completed }
        var d = await row(id, engine)
        XCTAssertEqual(d?.totalBytes, 500)
        XCTAssertEqual(d?.torrentFiles?.map(\.selected), [false, true])

        await engine.updateTorrentFileSelection(id, selectedIndices: [1, 2])
        try await wait("the second run") { self.torrents.started.count == 2 }
        XCTAssertEqual(torrents.started[1].spec.resume, true)
        XCTAssertNil(torrents.started[1].spec.files, "all of them")
        d = await row(id, engine)
        XCTAssertNil(d?.completedAt)
        await engine.suspendAllForShutdown()
    }

    func test_aTorrentThatDoesNotFitFails() async throws {
        let engine = makeEngine()
        let (id, torrent) = try await addMagnet(to: engine)
        torrent.emit(metadata(size: 1 << 60))
        try await wait("the failure") { await self.row(id, engine)?.status == .failed }
        let error = await row(id, engine)?.error
        XCTAssertTrue(error?.contains("disk space") == true, error ?? "")
        XCTAssertEqual(torrent.commands, [.cancel])
    }

    func test_specFollowsTheSettings() async {
        func spec(_ options: TorrentEngineOptions) async -> RustTorrentSpec {
            await TorrentJob(download: Download(url: URL(string: "magnet:?xt=urn:btih:\(infoHash)")!, destinationFolder: dir, filename: "t", kind: .torrent),
                             options: options, engine: torrents, onStateChange: { _ in }, onSnapshot: { _ in }).makeSpec()
        }
        var s = await spec(TorrentEngineOptions(seedRatio: 1.5, seedMinutes: 30))
        XCTAssertEqual(s.seedRatio, 1.5); XCTAssertEqual(s.seedMinutes, 30)
        XCTAssertEqual(s.publicTrackers, TorrentTrackers.bundled)
        s = await spec(TorrentEngineOptions(seedRatio: 0, seedMinutes: 30))
        XCTAssertNil(s.seedRatio); XCTAssertEqual(s.seedMinutes, 30)
        s = await spec(TorrentEngineOptions(seedRatio: 1, seedMinutes: 0, addPublicTrackers: false))
        XCTAssertEqual(s.seedRatio, 1); XCTAssertNil(s.seedMinutes); XCTAssertNil(s.publicTrackers)
        s = await spec(TorrentEngineOptions(seedRatio: 0, seedMinutes: 0))
        XCTAssertNil(s.seedRatio); XCTAssertEqual(s.seedMinutes, 0, "don't seed")
    }
}

/// The linked engine itself, offline: no port, no DHT, no trackers.
final class RustTorrentsTests: XCTestCase {
    private let options = TorrentEngineOptions(seedRatio: 0, seedMinutes: 0, listenPort: 0, dhtEnabled: false, addPublicTrackers: false)

    func test_finishesFromWhatIsOnDiskAndRefusesWhatIsNotATorrent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-torrents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Data((0..<20_000).map { UInt8($0 & 0xFF) })
        try body.write(to: dir.appendingPathComponent("a.bin"))
        var torrent = Data("d4:infod6:lengthi20000e4:name5:a.bin12:piece lengthi32768e6:pieces20:".utf8)
        torrent.append(contentsOf: Insecure.SHA1.hash(data: body))
        torrent.append(Data("ee".utf8))

        let mapper = PortMapper(transport: NoRouter(), gateway: { nil })
        let engine = RustTorrents(portMapper: mapper, folder: dir.appendingPathComponent("state"))
        func run(_ spec: RustTorrentSpec, _ options: TorrentEngineOptions) async throws -> [RustTorrentEvent] {
            var all: [RustTorrentEvent] = []
            for await e in try await engine.start(spec, options: options).events { all.append(e) }
            return all
        }
        var spec = RustTorrentSpec(torrent: torrent, folder: dir.path, seedMinutes: 0)
        let refused = try await run(spec, options)
        guard case .failed(.fileExists, _)? = refused.last else { return XCTFail("\(refused)") }
        XCTAssertFalse(refused.contains { if case .progress = $0 { true } else { false } })
        spec.resume = true
        // Another DHT or encryption setting: the engine opens anew in between.
        var changed = options
        changed.requireEncryption = true
        let done = try await run(spec, changed)
        XCTAssertEqual(done.last, .done(uploaded: 0))
        guard case .metadata(let m)? = done.first else { return XCTFail("\(done)") }
        XCTAssertEqual(m.files.map(\.path), [dir.appendingPathComponent("a.bin").path])
        let bad = try await run(RustTorrentSpec(torrent: Data("not a torrent".utf8), folder: dir.path), changed)
        guard case .failed(.badTorrent, _)? = bad.last else { return XCTFail("\(bad)") }
        await engine.shutdown()
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("a.bin")), body)
    }

    private struct NoRouter: PortMappingTransport {
        func exchange(_ request: Data, gateway: String) async throws -> Data { throw URLError(.timedOut) }
    }
}
