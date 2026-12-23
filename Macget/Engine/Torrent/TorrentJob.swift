import Foundation
import OSLog

/// Runs one torrent, for `DownloadEngine`: the counterpart of
/// `RustDownloadJob`. The Rust engine finds peers, moves and checks the bytes
/// and seeds; this actor keeps the `Download` record and reports to the UI.
///
/// The engine has no pause. A pause ends the torrent there, and a resume starts
/// it again from what is on disk.
actor TorrentJob {
    private(set) var download: Download
    private let options: TorrentEngineOptions
    private let engine: any TorrentEngine
    private let onStateChange: @Sendable (Download) async -> Void
    private let onSnapshot: @Sendable (DownloadSnapshot) async -> Void
    /// Seeding is over (or was stopped). The record stays completed.
    private let onSeedingEnded: @Sendable () async -> Void

    private var runTask: Task<Void, Never>?
    private var session: (any RustTorrentHandle)?
    /// Pause, cancel or shutdown asked for the stop and reports the state itself.
    private var stopRequested = false
    /// Why this job is stopping the torrent on its own.
    private var failure: (any Error)?

    init(
        download: Download,
        options: TorrentEngineOptions,
        engine: any TorrentEngine,
        onStateChange: @escaping @Sendable (Download) async -> Void,
        onSnapshot: @escaping @Sendable (DownloadSnapshot) async -> Void,
        onSeedingEnded: @escaping @Sendable () async -> Void = {}
    ) {
        self.download = download
        self.options = options
        self.engine = engine
        self.onStateChange = onStateChange
        self.onSnapshot = onSnapshot
        self.onSeedingEnded = onSeedingEnded
    }

    // MARK: - Commands

    func start() {
        guard runTask == nil, !stopRequested, !download.status.isTerminal else { return }
        runTask = Task { await self.run() }
    }

    /// Keeps what was downloaded, status `paused`. Stops a seeding torrent for good.
    func pause() async {
        await stop()
        guard download.status == .downloading || download.status == .queued else { return }
        download.status = .paused
        await onStateChange(download)
    }

    /// Stops, status `cancelled` unless it had finished. The data stays.
    func cancel() async {
        await stop()
        guard !download.status.isTerminal else { return }
        download.status = .cancelled
        await onStateChange(download)
    }

    /// Stops for app shutdown. The status stays, so launch starts it again (or
    /// shows it paused, per `resumeOnLaunch`).
    func suspend() async {
        await stop()
        await onStateChange(download)
    }

    /// Download these files, numbered from 1, and leave out the others.
    func selectFiles(_ indices: Set<Int>) async {
        guard let files = download.torrentFiles else { return }
        download.torrentFiles = files.map { var f = $0; f.selected = indices.contains(f.index); return f }
        session?.send(.setFiles(indices.sorted()))
        await onStateChange(download)
    }

    /// Ends the torrent and waits until the engine has let go of the files.
    private func stop() async {
        stopRequested = true
        session?.send(.cancel)
        await runTask?.value
    }

    // MARK: - Running

    private func run() async {
        guard !stopRequested else { return }
        // Progress counts only for files we know. Without them nothing in the
        // folder is ours (see `Self.ownsFiles`).
        if download.torrentFiles == nil { download.chunks = [] }
        download.status = .downloading
        download.error = nil
        await onStateChange(download)

        let session: any RustTorrentHandle
        do {
            session = try await engine.start(makeSpec(), options: options)
        } catch {
            await fail(with: error)
            return
        }
        self.session = session
        // Asked while the engine was starting.
        if stopRequested { session.send(.cancel) }
        var ended = false
        for await event in session.events {
            if event.isTerminal { ended = true }
            await handle(event)
        }
        self.session = nil
        if !ended { await fail(with: TorrentError.failed(.internal, "no terminal event")) }
    }

    /// What is in the folder is this torrent's: the engine has written there.
    /// Until then a file with the same name is somebody else's, and must be
    /// neither written over nor deleted.
    static func ownsFiles(_ download: Download) -> Bool {
        download.torrentFiles != nil && !download.chunks.isEmpty
    }

    func makeSpec() -> RustTorrentSpec {
        var spec = RustTorrentSpec(folder: download.destinationFolder.path)
        if let data = download.torrentFileData { spec.torrent = data } else { spec.magnet = download.url.absoluteString }
        // Choosing nothing means everything.
        if let files = download.torrentFiles {
            let selected = files.filter(\.selected).map(\.index)
            if !selected.isEmpty, selected.count != files.count { spec.files = selected }
        }
        if Self.ownsFiles(download) { spec.resume = true }
        if options.verifyOnResume { spec.verify = true }
        if options.addPublicTrackers { spec.publicTrackers = TorrentTrackers.bundled }
        spec.maxPeers = options.maxPeers
        if options.seedRatio > 0 { spec.seedRatio = options.seedRatio }
        // Both 0: don't seed at all.
        if options.seedMinutes > 0 || options.seedRatio <= 0 { spec.seedMinutes = options.seedMinutes }
        spec.uploaded = download.uploadedBytes
        return spec
    }

    private func handle(_ event: RustTorrentEvent) async {
        switch event {
        case .resolving:
            await publish(nil, preparing: true)
        case .metadata(let m):
            await adopt(m)
        case .progress(let p):
            await progress(p)
        case .done(let uploaded), .stopped(let uploaded):
            download.uploadedBytes = uploaded
            if let failure {
                await fail(with: failure)
            } else if download.status == .completed {
                // Settle the row: its last snapshot said "seeding".
                await onStateChange(download)
                await publish(nil)
                await onSeedingEnded()
            } else if !stopRequested {
                await fail(with: TorrentError.failed(.internal, "stopped by itself"))
            }
        case .failed(let kind, let message):
            Log.engine.error("Torrent failed (\(kind.rawValue, privacy: .public)): \(message, privacy: .private)")
            await fail(with: TorrentError.failed(kind, message))
        }
    }

    /// The real name, the files, and a `.torrent` so that a magnet isn't looked
    /// up again. Saved with the queue, so this goes out as a state.
    private func adopt(_ m: RustTorrentEvent.Metadata) async {
        download.torrentInfoHash = m.infoHash
        // As it is on disk, so not sanitized: the engine has checked it.
        download.filename = m.name
        download.torrentFiles = m.files.map {
            TorrentFileEntry(index: $0.index, path: $0.path, length: $0.length, selected: $0.selected)
        }
        download.torrentFileData = m.torrent
        let total = m.files.filter(\.selected).reduce(0) { $0 + $1.length }
        download.totalBytes = total
        if let available = DiskSpaceChecker.availableBytes(at: download.destinationFolder),
           let required = DownloadFiles.preflightDiskShortfall(total: total, alreadyWritten: download.bytesDownloaded, available: available) {
            failure = DownloadFileError.insufficientDiskSpace(required: required, available: available)
            session?.send(.cancel)
        }
        await onStateChange(download)
    }

    private func progress(_ p: RustTorrentEvent.Progress) async {
        var changed = false
        if download.chunks.isEmpty {
            // One stands for all: a torrent has no pieces of its own here.
            download.chunks = [Chunk(startByte: 0, endByte: -1)]
            changed = true
        }
        // While checking, `bytes` says how far that got, not what we have.
        if p.state != .checking {
            download.chunks[0].bytesWritten = p.bytes
            download.uploadedBytes = p.uploaded
            if p.total > 0, download.totalBytes != p.total {
                download.totalBytes = p.total
                changed = true
            }
        }
        if p.state == .seeding, download.status != .completed {
            download.status = .completed
            download.completedAt = Date()
            changed = true
            // MacGet up to 1.7 used aria2, which keeps its notes next to the data.
            try? FileManager.default.removeItem(atPath: download.destinationURL.path + ".aria2")
        }
        if changed { await onStateChange(download) }
        await publish(p, preparing: p.state == .checking)
    }

    private func publish(_ p: RustTorrentEvent.Progress?, preparing: Bool = false) async {
        let p = preparing ? nil : p
        await onSnapshot(DownloadSnapshot(
            id: download.id,
            status: download.status,
            bytesDownloaded: download.bytesDownloaded,
            totalBytes: download.totalBytes,
            speedBytesPerSec: p?.downloadSpeed ?? 0,
            etaSeconds: p.flatMap { Self.eta(total: $0.total, done: $0.bytes, speed: $0.downloadSpeed) },
            phase: preparing ? .preparing : nil,
            uploadSpeedBytesPerSec: p?.uploadSpeed ?? 0,
            uploadedBytes: download.uploadedBytes,
            seeders: p?.seeders,
            peers: p?.peers,
            isSeeding: p?.state == .seeding,
            torrentPortStatus: await engine.portStatus
        ))
    }

    static func eta(total: Int64, done: Int64, speed: Double) -> TimeInterval? {
        // Below 1 KB/s the estimate is noise — same threshold as `SpeedMeter`.
        guard total > 0, speed > 1024, done < total else { return nil }
        return TimeInterval(total - done) / speed
    }

    private func fail(with error: any Error) async {
        guard !download.status.isTerminal else {
            // It had finished: only the seeding broke off.
            if download.status == .completed {
                await publish(nil)
                await onSeedingEnded()
            }
            return
        }
        download.status = .failed
        download.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        await onStateChange(download)
    }
}
