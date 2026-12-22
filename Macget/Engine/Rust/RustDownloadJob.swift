import Foundation
import os

/// Why a Rust session failed, in the words the app already uses. `StatusCopy`
/// picks its message from this text, so the engine's own wording only goes to
/// the log.
struct RustEngineError: Error, LocalizedError {
    let failure: RustEvent.Failure

    var errorDescription: String? {
        switch failure.kind {
        case .authRequired:
            return RangeProbeError.authRequired(failure.httpStatus ?? 401).errorDescription
        case .httpStatus where failure.httpStatus == 200:
            return ChunkError.rangeRefused(200).errorDescription
        case .httpStatus:
            guard let code = failure.httpStatus else { return "The server sent the download somewhere it can’t be followed." }
            return RangeProbeError.httpStatus(code).errorDescription
        case .wrongContentRange: return "Server returned the wrong part of the file."
        case .tlsCertificate: return "The server’s certificate isn’t trusted."
        case .truncated: return "The connection kept closing early. This server does not support resuming, so the download must restart."
        case .validatorChanged: return "The file changed on the server since this download started."
        case .partialMismatch: return "The partly downloaded file doesn’t match its records."
        case .badURL: return "This link isn’t a valid address."
        case .network: return "Could not connect to the server."
        case .disk: return "Could not write the file."
        case .attemptsExhausted: return "The connection failed too many times."
        case .unsupported: return "This server needs something the new engine can’t do yet."
        case .internal: return "The download engine had an internal error."
        }
    }
}

/// Runs one HTTP download on the Rust engine: the counterpart of
/// `DownloadCoordinator`.
///
/// The Rust session owns the transfer (probe, connections, retries, writing the
/// partial). This actor owns everything around it: naming, disk checks, the
/// `Download` record, snapshots, and moving the finished file into place.
///
/// Every end goes through the session's terminal event, so by the time a state
/// is reported the engine has let go of the partial file.
actor RustDownloadJob: HTTPDownloadJob {
    typealias StartSession = @Sendable (RustSpec) throws -> any RustSessionHandle

    private(set) var download: Download
    var currentDownload: Download { download }

    private let maxAttempts: Int
    private let idleTimeout: TimeInterval
    private let autoSortByType: Bool
    private let hostCapStore: HostCapStore
    private let startSession: StartSession
    private let onStateChange: @Sendable (Download) async -> Void
    private let onSnapshot: @Sendable (DownloadSnapshot) async -> Void
    private let onAuthRequired: (@Sendable () async -> Void)?
    private let onStalled: (@Sendable () async -> Void)?

    private var runTask: Task<Void, Never>?
    private var session: (any RustSessionHandle)?
    /// Pause, cancel or shutdown asked for the stop and reports the state itself.
    private var stopRequested = false
    /// What to do at the terminal event of a session this job ended itself.
    private var ending: Ending?
    private enum Ending {
        case fail(any Error)
        /// Keep the partial and stop, showing this message.
        case pause(String?)
        case stalled
        case adoptFinishedFile
    }

    private var latest: RustEvent.Progress?
    private var perHostCap: Int?
    /// Engine piece numbers to the stable ids `Chunk` needs.
    private var chunkIDs: [UInt64: UUID] = [:]
    private let speedMeter = SpeedMeter()
    private var progressCount = 0
    /// Progress arrives every 250 ms; check free space about every 5 s.
    private static let diskCheckEveryNProgress = 20

    init(
        download: Download,
        maxAttemptsPerChunk: Int = 5,
        idleTimeout: TimeInterval = 30,
        autoSortByType: Bool = false,
        hostCapStore: HostCapStore = .shared,
        startSession: @escaping StartSession = { try RustSession($0) },
        onStateChange: @escaping @Sendable (Download) async -> Void,
        onSnapshot: @escaping @Sendable (DownloadSnapshot) async -> Void,
        onAuthRequired: (@Sendable () async -> Void)? = nil,
        onStalled: (@Sendable () async -> Void)? = nil
    ) {
        self.download = download
        self.maxAttempts = maxAttemptsPerChunk
        self.idleTimeout = idleTimeout
        self.autoSortByType = autoSortByType
        self.hostCapStore = hostCapStore
        self.startSession = startSession
        self.onStateChange = onStateChange
        self.onSnapshot = onSnapshot
        self.onAuthRequired = onAuthRequired
        self.onStalled = onStalled
    }

    // MARK: - HTTPDownloadJob

    func start() {
        guard runTask == nil, !stopRequested, !download.status.isTerminal else { return }
        runTask = Task { await self.run() }
    }

    func pause() async {
        guard download.status == .downloading || download.status == .queued else { return }
        download.status = .paused
        await stop()
        await onStateChange(download)
    }

    func cancelAndDiscard() async {
        // Finished while the user reached for Cancel: the file is in place.
        guard download.status != .completed else { return }
        download.status = .cancelled
        await stop()
        try? FileManager.default.removeItem(at: download.partialFileURL)
        await onStateChange(download)
    }

    func suspend() async {
        if download.status == .downloading { download.status = .paused }
        await stop()
        await onStateChange(download)
    }

    /// Downloads that could bond are routed to the Swift engine, so there is
    /// nothing to change here. Bonding switched on mid-run applies from the next
    /// start.
    func updateBonding(_ settings: BondingSettings) {}

    func adjustThreadCount(_ target: Int) async {
        download.threadCount = max(1, min(Download.maxThreadCount, target))
        session?.send(.setConnections(download.threadCount))
        await onStateChange(download)
    }

    func diagnosticsReport() -> String {
        DownloadDiagnostics.report(
            for: download,
            activeWorkers: latest?.workers ?? 0,
            effectiveThreads: effectiveThreads,
            perHostCap: perHostCap,
            limitedBy: limitedBy
        )
    }

    func inspectionSnapshot() -> DownloadInspection {
        let active = Set((latest?.pieces ?? []).filter { $0.active == true }.compactMap { chunkIDs[$0.id] })
        return DownloadInspection(
            id: download.id,
            totalBytes: download.totalBytes,
            bytesDownloaded: download.bytesDownloaded,
            supportsRange: download.supportsRange,
            segments: download.chunks.map { SegmentInfo(chunk: $0, isActive: active.contains($0.id)) },
            activeWorkers: latest?.workers ?? 0,
            effectiveThreads: effectiveThreads,
            requestedThreads: download.threadCount,
            perHostCap: perHostCap,
            demotedTo: limitedBy == .demoted ? latest?.cap : nil,
            limitedBy: limitedBy,
            splitCount: 0,
            isLive: download.status == .downloading
        )
    }

    private var effectiveThreads: Int {
        latest?.cap ?? min(download.threadCount, perHostCap ?? download.threadCount)
    }

    private var limitedBy: ThreadLimitReason {
        switch latest?.limitedBy {
        case .userSetting, nil: .userSetting
        case .learnedHostCap: .learnedHostCap
        case .demoted, .throttled: .demoted
        }
    }

    // MARK: - Running

    /// Ends the session and waits until the engine has let go of the file.
    private func stop() async {
        stopRequested = true
        session?.send(.cancel)
        await runTask?.value
    }

    private func run() async {
        guard !stopRequested else { return }
        let session: any RustSessionHandle
        do {
            session = try startSession(makeSpec())
        } catch {
            await finish(.fail(error))
            return
        }
        self.session = session
        var ended = false
        for await event in session.events {
            if event.isTerminal { ended = true }
            await handle(event)
        }
        self.session = nil
        // The bridge always delivers a terminal event; without one the row
        // would read "Downloading" forever.
        if !ended {
            await finish(.fail(RustEngineError(failure: .init(kind: .internal, message: "no terminal event", httpStatus: nil, pieces: []))))
        }
    }

    private func makeSpec() -> RustSpec {
        let credential = download.url.host.flatMap { CredentialStore.shared.credential(forHost: $0) }
        return RustSpec(
            url: download.url.absoluteString,
            connections: download.threadCount,
            maxAttempts: maxAttempts,
            userAgent: URLSessionFactory.userAgent,
            headers: download.requestHeaders?.sorted { $0.key < $1.key }.map { [$0.key, $0.value] },
            credential: credential.flatMap { c in c.user.map { .init(user: $0, password: c.password ?? "") } },
            idleTimeoutMs: Int(idleTimeout * 1000)
        )
    }

    private func handle(_ event: RustEvent) async {
        switch event {
        case .probed(let probed):
            await begin(probed)
        case .progress(let progress):
            await apply(progress)
        case .capLearned(let cap, let reason):
            Log.engine.info("Rust engine lowered \(self.download.filename) to \(cap) connection(s): \(reason.rawValue, privacy: .public)")
        case .stalled:
            ending = .stalled
        case .done(let bytes):
            let total = download.totalBytes ?? bytes
            download.chunks = total > 0 ? [Chunk(startByte: 0, endByte: total - 1, bytesWritten: total)] : []
            // Stopped in the same instant: every byte is on disk, so the next
            // run finishes at once.
            guard !stopRequested else { return }
            if let ending {
                await finish(ending)
                return
            }
            do {
                try DownloadFiles.finalize(&download, autoSortByType: autoSortByType)
            } catch {
                await finish(.fail(error))
                return
            }
            await publishSnapshot()
            await onStateChange(download)
        case .stopped(let pieces):
            record(pieces)
            await finish(ending ?? .fail(RustEngineError(failure: .init(kind: .internal, message: "stopped unasked", httpStatus: nil, pieces: []))))
        case .failed(let failure):
            record(failure.pieces)
            Log.engine.error("Rust engine failed \(self.download.id, privacy: .public): \(failure.kind.rawValue, privacy: .public) \(failure.message)")
            await finish(ending ?? .fail(RustEngineError(failure: failure)))
        }
    }

    /// The server answered: name the file, check the disk, and tell the engine
    /// where to write and what is already there.
    private func begin(_ probed: RustEvent.Probed) async {
        guard !stopRequested else { return }
        if download.totalBytes == nil || download.chunks.isEmpty {
            DownloadFiles.applyServerName(
                &download,
                contentDispositionFilename: RangeProbe.parseContentDispositionFilename(probed.contentDisposition),
                mimeType: probed.contentType)
        }
        download.supportsRange = probed.ranges
        guard let serverTotal = probed.total else {
            end(.fail(CoordinatorError.unknownContentLength))
            return
        }
        // With bytes on disk the recorded size stands, and the engine compares
        // it with the server's.
        let total = download.bytesDownloaded > 0 ? download.totalBytes ?? serverTotal : serverTotal
        do {
            try DownloadFiles.checkDiskSpace(download, total: total)
            if DownloadFiles.reconcilePartial(&download, total: total) == .alreadyFinished {
                end(.adoptFinishedFile)
                return
            }
            if download.bytesDownloaded == 0 {
                // Nothing to keep: take the file as the server has it now.
                download.totalBytes = serverTotal
                download.etag = probed.etag
                download.lastModified = probed.lastModified
                download.chunks = []
            }
            try FileManager.default.createDirectory(at: download.destinationFolder, withIntermediateDirectories: true)
        } catch {
            end(.fail(error))
            return
        }
        if let host = download.url.host { perHostCap = await hostCapStore.cap(for: host) }
        guard !stopRequested else { return }

        for i in download.chunks.indices { download.chunks[i].attempts = 0 }
        download.status = .downloading
        download.error = nil
        session?.send(.begin(partialPath: download.partialFileURL.path, initialCap: perHostCap, resume: resumeTable()))
        await onStateChange(download)
    }

    /// The recorded pieces, in file order (`Chunk`s are in split order), or nil
    /// when there is nothing on disk to keep.
    private func resumeTable() -> RustCommand.Resume? {
        guard download.bytesDownloaded > 0 else { return nil }
        let chunks = download.chunks.sorted { $0.startByte < $1.startByte }
        var pieces: [RustPiece] = []
        for (i, chunk) in chunks.enumerated() {
            let id = UInt64(i + 1)
            chunkIDs[id] = chunk.id
            pieces.append(RustPiece(id: id, start: chunk.startByte, end: chunk.endByte,
                                    written: min(chunk.bytesWritten, chunk.totalBytes)))
        }
        return .init(pieces: pieces, etag: download.etag, lastModified: download.lastModified)
    }

    private func apply(_ progress: RustEvent.Progress) async {
        latest = progress
        record(progress.pieces)
        await speedMeter.record(totalBytes: progress.bytes)
        guard !stopRequested, ending == nil else { return }
        await publishSnapshot()
        progressCount += 1
        if progressCount % Self.diskCheckEveryNProgress == 0, !stopRequested,
           let error = DownloadFiles.runningOutOfSpace(download) {
            end(.pause(error.errorDescription))
        }
    }

    /// An empty list means the session ended before it had pieces, not that
    /// nothing is on disk: keep the records of earlier runs.
    private func record(_ pieces: [RustPiece]) {
        guard !pieces.isEmpty else { return }
        download.chunks = pieces.map { piece in
            let id = chunkIDs[piece.id] ?? UUID()
            chunkIDs[piece.id] = id
            return Chunk(id: id, startByte: piece.start, endByte: piece.end, bytesWritten: piece.written)
        }
    }

    // MARK: - Ending

    /// Stops the session; `finish` runs at its terminal event.
    private func end(_ how: Ending) {
        ending = how
        session?.send(.cancel)
    }

    /// Reports the final state, unless pause, cancel or shutdown does.
    private func finish(_ how: Ending) async {
        guard !stopRequested else { return }
        switch how {
        case .adoptFinishedFile:
            do {
                try DownloadFiles.adoptFinishedFile(&download)
            } catch {
                await finish(.fail(error))
                return
            }
        case .pause(let message):
            download.status = .paused
            download.error = message
        case .stalled:
            Log.engine.warning("Download \(self.download.id, privacy: .public) stalled; waiting to retry.")
            download.status = .paused
            download.error = HTTPDownloadJobMessages.waitingToRetry
            await onStalled?()
        case .fail(let error):
            download.status = .failed
            download.error = error.localizedDescription
            if (error as? RustEngineError)?.failure.kind == .authRequired { await onAuthRequired?() }
        }
        await publishSnapshot()
        await onStateChange(download)
    }

    private func publishSnapshot() async {
        let speed = await speedMeter.currentSpeed()
        var eta: TimeInterval?
        if let total = download.totalBytes { eta = await speedMeter.eta(totalBytes: total) }
        await onSnapshot(DownloadSnapshot(
            id: download.id,
            status: download.status,
            bytesDownloaded: download.bytesDownloaded,
            totalBytes: download.totalBytes,
            speedBytesPerSec: speed,
            etaSeconds: eta
        ))
    }
}
