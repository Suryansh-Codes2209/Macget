import Foundation
import OSLog

/// A running torrent, so tests can script one.
protocol RustTorrentHandle: Sendable {
    /// Ends after the terminal event.
    var events: AsyncStream<RustTorrentEvent> { get }
    @discardableResult func send(_ command: RustTorrentCommand) -> Bool
}

/// What `TorrentJob` and `DownloadEngine` need from the torrent engine.
protocol TorrentEngine: Sendable {
    /// Starts one torrent, and first what all of them share.
    func start(_ spec: RustTorrentSpec, options: TorrentEngineOptions) async throws -> any RustTorrentHandle
    var portStatus: TorrentPortStatus { get async }
    /// Speed limits apply at once, the rest when the engine next starts.
    func apply(_ options: TorrentEngineOptions) async
    /// Drops what the engine noted about a torrent's files.
    func forget(infoHash: String) async
    /// Stops every torrent and waits until its data is safe.
    func shutdown() async
}

enum TorrentError: Error, LocalizedError {
    case engineUnavailable
    case failed(RustTorrentEvent.FailureKind, String)

    /// `StatusCopy` picks its message from this text.
    var errorDescription: String? {
        switch self {
        case .engineUnavailable: "Could not start the torrent engine."
        case .failed(let kind, let message):
            switch kind {
            case .badTorrent: "This isn’t a torrent MacGet can read."
            case .noSources: "This link names nobody to ask for the file. Turn on DHT in Settings › Torrents and try again."
            case .duplicate: "This torrent is already in the queue."
            case .fileExists: "A file with this name is already there: \(message)."
            case .disk where message.localizedCaseInsensitiveContains("no space"): "Not enough disk space."
            case .disk: "Could not write the file: \(message)"
            case .internal: "The torrent engine had an internal error."
            }
        }
    }
}

/// One torrent running in the Rust engine.
private struct RustTorrentSession: RustTorrentHandle {
    let events: AsyncStream<RustTorrentEvent>
    private let handle: UInt64

    init(_ spec: RustTorrentSpec) throws {
        (events, handle) = try RustWire.start(spec, with: mg_torrent_start, cancel: RustTorrentCommand.cancel)
    }

    func send(_ command: RustTorrentCommand) -> Bool { RustWire.send(command, to: handle) }
}

/// The torrent side of the Rust engine (`engine/macget-torrent`): one listening
/// port, one DHT and one pair of speed limits for all torrents. Opens with the
/// first torrent, so people who never use torrents never listen on a port.
actor RustTorrents: TorrentEngine {
    static let shared = RustTorrents(portMapper: .shared)

    /// Opening and closing block, and must not overlap.
    private let queue = DispatchQueue(label: "com.macget.torrents", qos: .userInitiated)
    private let portMapper: PortMapper
    private let folder: URL
    private let log = Logger(subsystem: "com.macget", category: "Torrents")

    /// What the engine was opened with; nil while it is closed.
    private var opened: RustTorrentOptions?
    private var running = 0
    private var mapping: Task<Void, Never>?
    private(set) var portStatus: TorrentPortStatus = .unknown

    init(portMapper: PortMapper, folder: URL = AppSupport.directory.appendingPathComponent("torrents", isDirectory: true)) {
        self.portMapper = portMapper
        self.folder = folder
    }

    func start(_ spec: RustTorrentSpec, options: TorrentEngineOptions) async throws -> any RustTorrentHandle {
        // Counted before the first suspension, so that a second torrent
        // starting meanwhile doesn't close the engine under this one.
        let idle = running == 0
        running += 1
        do {
            try await open(options, mayReopen: idle)
            let session = try RustTorrentSession(spec)
            return Counted(session: session) { [weak self] in await self?.ended() }
        } catch {
            running -= 1
            throw error
        }
    }

    private func ended() { running -= 1 }

    private func open(_ options: TorrentEngineOptions, mayReopen: Bool) async throws {
        let wanted = options.wire(folder: folder)
        let isNew = opened == nil
        // A port, DHT or encryption setting changed since. It can only be
        // taken over while nothing runs.
        let reopen = mayReopen && opened.map { !$0.sharesLaunchOptions(with: wanted) } ?? false
        if isNew || reopen { opened = wanted }
        if reopen { await unmapPort() }
        let json = try RustWire.json(wanted)
        let folder = folder
        let port = await onQueue {
            if reopen { mg_torrents_close() }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return Int(json.withCString { mg_torrents_open($0) })
        }
        guard port >= 0 else {
            opened = nil
            log.error("The torrent engine didn't start (\(port))")
            throw TorrentError.engineUnavailable
        }
        guard isNew || reopen else { return }
        log.info("Torrent engine open, port \(port)")
        guard options.autoPortMapping else { portStatus = .unknown; return }
        guard let port = UInt16(exactly: port), port > 0 else { portStatus = .closedNoMapping; return }
        // Asking the router can take seconds; torrents needn't wait for it.
        mapping = Task { portStatus = await portMapper.map(internalPort: port) }
    }

    func apply(_ options: TorrentEngineOptions) async {
        guard opened != nil else { return }
        let up = UInt64(max(0, options.maxUploadBytesPerSec ?? 0)), down = UInt64(max(0, options.maxDownloadBytesPerSec ?? 0))
        await onQueue { mg_torrents_set_limits(up, down) }
    }

    func forget(infoHash: String) {
        guard !infoHash.isEmpty, infoHash.allSatisfy(\.isHexDigit) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(infoHash).pieces.json"))
    }

    func shutdown() async {
        guard opened != nil else { return }
        opened = nil
        await onQueue { mg_torrents_close() }
        await unmapPort()
    }

    private func unmapPort() async {
        // A mapping made after this would stay on the router.
        await mapping?.value
        mapping = nil
        await portMapper.unmapAll()
        portStatus = .unknown
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: work()) } }
    }

    /// Says when the torrent has ended.
    private struct Counted: RustTorrentHandle {
        let events: AsyncStream<RustTorrentEvent>
        private let session: RustTorrentSession

        init(session: RustTorrentSession, onEnd: @escaping @Sendable () async -> Void) {
            self.session = session
            let (stream, continuation) = AsyncStream.makeStream(of: RustTorrentEvent.self)
            events = stream
            Task {
                for await event in session.events {
                    if event.isTerminal { await onEnd() }
                    continuation.yield(event)
                }
                continuation.finish()
            }
            // Nobody listens any more: stop it, but still count its end.
            continuation.onTermination = { reason in
                if case .cancelled = reason { _ = session.send(.cancel) }
            }
        }

        func send(_ command: RustTorrentCommand) -> Bool { session.send(command) }
    }
}

/// The part of `AppSettings` that torrents need.
struct TorrentEngineOptions: Sendable, Equatable {
    /// Stop seeding at this share ratio. 0: no such limit.
    var seedRatio: Double = 1.0
    /// Stop seeding after this long. 0: no such limit. Both 0: don't seed.
    var seedMinutes: Int = 60
    /// Taken by someone else: one of the next nine. 0: don't listen (tests).
    var listenPort: Int = 6881
    var dhtEnabled: Bool = true
    var maxUploadBytesPerSec: Int?
    var maxDownloadBytesPerSec: Int?
    /// Per torrent.
    var maxPeers: Int = 200
    /// Refuse peers that won't encrypt. Hides BitTorrent from a provider that
    /// slows it down, at the cost of the peers that can't.
    var requireEncryption: Bool = false
    /// Add `TorrentTrackers.bundled` to torrents that aren't private.
    var addPublicTrackers: Bool = true
    /// Read everything on disk again when a torrent resumes.
    var verifyOnResume: Bool = false
    /// Ask the router to forward the port (NAT-PMP). Off unless the settings
    /// say so, so tests never touch the network.
    var autoPortMapping: Bool = false

    func wire(folder: URL) -> RustTorrentOptions {
        RustTorrentOptions(port: listenPort > 0 ? listenPort : nil, dht: dhtEnabled, requireEncryption: requireEncryption,
                           folder: folder.path, uploadLimit: maxUploadBytesPerSec, downloadLimit: maxDownloadBytesPerSec)
    }
}

extension TorrentEngineOptions {
    init(settings: AppSettings) {
        self.init(
            seedRatio: settings.torrentSeedRatio,
            seedMinutes: settings.torrentSeedMinutes,
            listenPort: settings.torrentListenPort,
            dhtEnabled: settings.torrentDHTEnabled,
            maxUploadBytesPerSec: settings.torrentMaxUploadBytesPerSec,
            maxDownloadBytesPerSec: settings.globalSpeedLimitBytesPerSec,
            maxPeers: settings.torrentMaxPeers,
            requireEncryption: settings.torrentRequireEncryption,
            addPublicTrackers: settings.torrentAddPublicTrackers,
            verifyOnResume: settings.torrentVerifyOnResume,
            autoPortMapping: settings.torrentAutoPortMapping
        )
    }
}

private extension RustTorrentOptions {
    /// Everything but the speed limits, which can change at any time.
    func sharesLaunchOptions(with other: Self) -> Bool {
        var a = self, b = other
        a.uploadLimit = nil; a.downloadLimit = nil
        b.uploadLimit = nil; b.downloadLimit = nil
        return a == b
    }
}
