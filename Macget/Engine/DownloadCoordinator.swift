import Foundation
import OSLog

/// Lightweight progress sample emitted to the UI every ~250ms during downloads.
struct DownloadSnapshot: Sendable, Equatable {
    let id: UUID
    let status: DownloadStatus
    let bytesDownloaded: Int64
    let totalBytes: Int64?
    let speedBytesPerSec: Double
    let etaSeconds: TimeInterval?
    /// Media (yt-dlp) lifecycle phase; `nil` for normal HTTP downloads.
    var phase: MediaPhase? = nil
    /// Torrent-only live stats; `nil` for every other kind.
    var uploadSpeedBytesPerSec: Double? = nil
    var uploadedBytes: Int64? = nil
    var seeders: Int? = nil
    var peers: Int? = nil
    /// True once a torrent has finished downloading and is only seeding.
    var isSeeding: Bool = false
    /// Torrent-only: whether the listen port is reachable from outside the
    /// router. `.closedNoMapping` means fewer peers can connect in.
    var torrentPortStatus: TorrentPortStatus? = nil
    /// Per-link breakdown when more than one network link is carrying this
    /// download; empty otherwise. Live only, never persisted.
    var links: [LinkStat] = []

    /// Share ratio, or nil when nothing has been downloaded yet.
    var ratio: Double? {
        guard let uploadedBytes, bytesDownloaded > 0 else { return nil }
        return Double(uploadedBytes) / Double(bytesDownloaded)
    }
}

enum CoordinatorError: Error, LocalizedError {
    case unknownContentLength
    case insufficientDiskSpace(required: Int64, available: Int64)
    case finalizeFailed(String)
    case stalled
    /// A single-stream (no-Range) download ended before `Content-Length` bytes
    /// arrived. Can't be resumed — the server refuses Range — so the partial is
    /// kept but the download is failed rather than finalized truncated.
    case truncatedStream(expected: Int64, received: Int64)

    var errorDescription: String? {
        switch self {
        case .unknownContentLength:
            return "Server did not report file size."
        case .insufficientDiskSpace(let r, let a):
            return "Not enough disk space. Need \(r) bytes, have \(a)."
        case .finalizeFailed(let s):
            return "Could not move file to destination: \(s)"
        case .stalled:
            return "Waiting to retry — no data received."
        case .truncatedStream(let e, let r):
            return "Connection closed after \(r) of \(e) bytes. This server does not support resuming, so the download must restart."
        }
    }
}

/// Owns the lifecycle of a single download: probe, plan, allocate, run workers,
/// finalize. Pause/resume/cancel are exposed as async methods.
actor DownloadCoordinator: HTTPDownloadJob {
    private(set) var download: Download
    private let session: URLSession
    private let hostCapStore: HostCapStore
    /// Shared bandwidth limiter (nil = unlimited). Passed down to each worker.
    private let rateLimiter: RateLimiter?
    /// Guards the one-shot clean restart when the server file changed under us
    /// (validator mismatch) — see `handleRunError`.
    private var didRestartForValidatorChange = false
    private var writer: FileWriter?
    private var workerTask: Task<Void, Error>?
    private var publishTask: Task<Void, Never>?
    private let speedMeter = SpeedMeter()
    private let log = Logger(subsystem: "com.macget", category: "Coordinator")

    /// Active chunk workers, keyed by chunk UUID. New entries can be added
    /// mid-download via `adjustThreadCount` to scale parallelism live.
    private var inFlight: [UUID: Task<Void, Error>] = [:]
    private var joinContinuation: CheckedContinuation<Void, Error>?
    private var pendingFatalError: Error?

    /// Cap learned during this session from rapid connection-loss failures.
    /// Decreases monotonically — once we know a host is hostile, we don't
    /// re-test parallelism mid-download.
    private var demotedThreadCount: Int?
    /// Cap loaded from prior runs against this hostname (HostCapStore).
    private var perHostCap: Int?
    /// Sliding window of attempt failures with no progress; feeds the demotion
    /// detector.
    private var rapidFailures: [Date] = []
    /// Counts publish-loop ticks so the disk-space re-check runs every few
    /// seconds rather than on every 250ms snapshot.
    private var diskCheckCounter = 0
    /// Publish-loop ticks between mid-download disk-space re-checks (≈5s).
    private static let diskCheckEveryNTicks = 20

    /// Stall watchdog state. Detects a live-but-silent connection (zero bytes for
    /// `stallTimeoutSeconds`) and restarts the in-flight workers — distinct from the
    /// rapid-fail detector, which reacts to *failed attempts*, not silent progress.
    private var stallLastBytes: Int64 = -1
    private var stallLastProgressAt = Date()
    private var stallRestarts = 0
    /// Seconds of zero byte movement (while downloading) before a restart.
    /// Injectable so tests don't wait 30 s per restart.
    private let stallTimeoutSeconds: TimeInterval
    /// Consecutive stall-restarts before giving up on this run. The download
    /// then waits (paused, "Waiting to retry…") and the engine retries it on a
    /// backoff timer — a silent link is a network problem, not a failure.
    private static let maxStallRestarts = 3
    /// Shown on a row parked by the stall watchdog until the engine retries it.
    static let waitingToRetryMessage = HTTPDownloadJobMessages.waitingToRetry

    /// Endgame splits performed so far. Surfaced on `DownloadInspection` — it's
    /// the only way to tell that `fillIdleSlots` ever took the split branch, and
    /// a high count on a download that wasn't tail-bound is the signal that
    /// `ChunkSplitter`'s largest-bytes heuristic picked healthy workers.
    private var splitCount = 0

    // MARK: Bonding state

    /// How a worker reaches the server.
    private enum WorkerRoute: Equatable {
        case urlSession
        case pinned(String)
    }

    private let linkProvider: LinkProvider?
    private let pinnedTransport: (any PinnedTransport)?
    private var bonding: BondingSettings
    private let appProxyConfigured: Bool
    /// Injectable so tests don't depend on the machine's real proxy settings.
    private let systemProxyCheck: @Sendable (URL) -> Bool
    /// Decided after the probe: range support + no proxy + http(s). Re-decided
    /// if bonding is switched on mid-run; never reverts to false within a run.
    private var bondingEligible = false
    private var currentLinks: [NetworkLink] = []
    /// Route each in-flight piece is using, keyed like `inFlight`.
    private var inFlightRoute: [UUID: WorkerRoute] = [:]
    /// Links the server refused or that failed repeatedly — out for the rest of this run.
    private var excludedLinks: Set<String> = []
    private var linkStatuses: [String: LinkStat.Status] = [:]
    private var linkStrikes = LinkStrikes()
    private var linkBytes: [String: Int64] = [:]
    private var linkMeters: [String: SpeedMeter] = [:]
    private var knownLinkNames: [String: (String, NetworkLink.Kind)] = [:]
    /// The interface URLSession is actually using; starts as the default route
    /// and is corrected from task metrics.
    private var urlSessionLinkID: String?

    /// Delay between consecutive worker spawns. Anti-abuse middleboxes pattern-
    /// match a burst of N TCP SYNs from one IP; staggering defeats that. With
    /// the default 8 workers this is 700 ms to fully spawn.
    private static let spawnStaggerNanos: UInt64 = 100_000_000  // 100 ms
    /// Internal retry attempts per worker spawn (configurable via settings).
    private let maxAttemptsPerChunk: Int
    /// Hard ceiling on total attempts per chunk before failing the download.
    /// ≈ internal retries × ~5 respawns from the orchestration loop.
    private let maxChunkAttempts: Int

    /// Retry backoff tuning. Base grows exponentially per attempt, capped so a
    /// flapping host doesn't stall for minutes. An explicit `Retry-After` is
    /// honored up to a higher ceiling (the server knows best).
    static let retryBaseDelay: TimeInterval = 1.0
    static let retryMaxDelay: TimeInterval = 30.0
    static let retryAfterMaxDelay: TimeInterval = 120.0

    /// Called whenever the persisted Download state should be saved.
    let onStateChange: @Sendable (Download) async -> Void
    /// Called every ~250ms while downloading.
    let onSnapshot: @Sendable (DownloadSnapshot) async -> Void
    /// Called when the download fails because the server demands credentials we
    /// don't have (or stored ones were rejected), so the engine can prompt.
    let onAuthRequired: (@Sendable () async -> Void)?
    /// Called when the stall watchdog parks the download, just before the
    /// `.paused` state is reported, so the engine can schedule the retry.
    let onStalled: (@Sendable () async -> Void)?

    init(
        download: Download,
        session: URLSession = URLSessionFactory.shared,
        hostCapStore: HostCapStore = HostCapStore.shared,
        rateLimiter: RateLimiter? = nil,
        maxAttemptsPerChunk: Int = 5,
        stallTimeout: TimeInterval = 30,
        autoSortByType: Bool = false,
        linkProvider: LinkProvider? = nil,
        pinnedTransport: (any PinnedTransport)? = nil,
        bonding: BondingSettings = BondingSettings(),
        appProxyConfigured: Bool = false,
        systemProxyCheck: @escaping @Sendable (URL) -> Bool = { BondingEligibility.systemProxyActive(for: $0) },
        onStateChange: @escaping @Sendable (Download) async -> Void,
        onSnapshot: @escaping @Sendable (DownloadSnapshot) async -> Void,
        onAuthRequired: (@Sendable () async -> Void)? = nil,
        onStalled: (@Sendable () async -> Void)? = nil
    ) {
        self.download = download
        self.session = session
        self.hostCapStore = hostCapStore
        self.rateLimiter = rateLimiter
        self.maxAttemptsPerChunk = max(1, min(10, maxAttemptsPerChunk))
        self.maxChunkAttempts = max(1, min(10, maxAttemptsPerChunk)) * 5
        self.stallTimeoutSeconds = stallTimeout
        self.autoSortByType = autoSortByType
        self.linkProvider = linkProvider
        self.pinnedTransport = pinnedTransport
        self.bonding = bonding
        self.appProxyConfigured = appProxyConfigured
        self.systemProxyCheck = systemProxyCheck
        self.onStateChange = onStateChange
        self.onSnapshot = onSnapshot
        self.onAuthRequired = onAuthRequired
        self.onStalled = onStalled
    }

    /// Set by `runDownload` when the finished file is already at its destination
    /// (a completed download whose final state write was lost).
    private var adoptedFinishedFile = false

    /// Bytes still needed when they don't fit in 95% of free space, else nil.
    static func preflightDiskShortfall(total: Int64, alreadyWritten: Int64, available: Int64) -> Int64? {
        let needed = max(0, total - max(0, alreadyWritten))
        return needed > Int64(Double(available) * 0.95) ? needed : nil
    }

    static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    /// When on, `complete()` files the result into a type-based subfolder.
    private let autoSortByType: Bool
    /// Credential for this host (Basic/Digest/NTLM), resolved at run start.
    private var resolvedCredential: URLCredential?

    var currentDownload: Download { download }

    /// Live diagnostics snapshot including the current concurrency state, which
    /// only the coordinator knows (effective workers, demotion, adaptive ceiling).
    func diagnosticsReport() -> String {
        DownloadDiagnostics.report(
            for: download,
            activeWorkers: inFlight.count,
            effectiveThreads: effectiveThreadCount(),
            demotedTo: demotedThreadCount,
            perHostCap: perHostCap,
            limitedBy: bindingConstraint(),
            splitCount: splitCount
        )
    }

    /// Live per-piece state for the inspector panel. Cheap enough to poll a few
    /// times a second: it maps the existing chunk array and reads two counters,
    /// with no I/O and no allocation beyond the projection itself.
    func inspectionSnapshot() -> DownloadInspection {
        DownloadInspection(
            id: download.id,
            totalBytes: download.totalBytes,
            bytesDownloaded: download.bytesDownloaded,
            supportsRange: download.supportsRange,
            segments: download.chunks.map {
                SegmentInfo(chunk: $0, isActive: inFlight[$0.id] != nil)
            },
            activeWorkers: inFlight.count,
            effectiveThreads: effectiveThreadCount(),
            requestedThreads: download.threadCount,
            perHostCap: perHostCap,
            demotedTo: demotedThreadCount,
            limitedBy: bindingConstraint(),
            splitCount: splitCount,
            isLive: download.status == .downloading
        )
    }

    // MARK: - Public lifecycle

    func start() {
        guard workerTask == nil else { return }
        guard !download.status.isTerminal else { return }
        workerTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.runDownload()
                // A no-size (unbounded) stream can't distinguish a user stop from a
                // real EOF, so a pause/cancel may surface as a normal return. Bail
                // here if we were cancelled rather than falsely marking it complete.
                try Task.checkCancellation()
                await self.complete()
            } catch is CancellationError {
                // Pause or cancel from outside; status already updated by caller.
            } catch {
                await self.handleRunError(error)
            }
        }
    }

    func pause() async {
        guard download.status == .downloading || download.status == .queued else { return }
        download.status = .paused
        await stopRunning()
        await onStateChange(download)
    }

    func cancelAndDiscard() async {
        download.status = .cancelled
        await stopRunning()
        try? FileManager.default.removeItem(at: download.partialFileURL)
        await onStateChange(download)
    }

    /// Stop workers but leave persisted state and partial file alone (used at app shutdown).
    func suspend() async {
        if download.status == .downloading {
            download.status = .paused
        }
        await stopRunning()
        await onStateChange(download)
    }

    private func stopRunning() async {
        publishTask?.cancel()
        publishTask = nil
        workerTask?.cancel()
        for task in inFlight.values { task.cancel() }
        if let workerTask {
            _ = await workerTask.result
        }
        workerTask = nil
        inFlight.removeAll()
        inFlightRoute.removeAll()
        await writer?.close()
        writer = nil
    }

    // MARK: - Core orchestration

    private func runDownload() async throws {
        // Resolve any stored credential for this host (re-resolved each run, so a
        // credential entered after an auth-required prompt is picked up on resume).
        if let host = download.url.host {
            resolvedCredential = CredentialStore.shared.credential(forHost: host)
        }
        // 1. Probe (only if we don't already have totalBytes from a prior session).
        if download.totalBytes == nil || download.chunks.isEmpty {
            let probe = try await RangeProbe.probe(url: download.url, headers: download.requestHeaders, credential: resolvedCredential, session: session)
            download.totalBytes = probe.totalBytes
            download.supportsRange = probe.acceptsRanges
            download.etag = probe.etag
            download.lastModified = probe.lastModified

            // Prefer the server's filename over the URL guess (signed/CDN links
            // have junk paths), unless the user explicitly named the file. Then
            // backfill a missing extension from the MIME type. Must happen before
            // the writer opens — `partialFileURL` derives from `filename`.
            if !download.userSpecifiedFilename, let cd = probe.contentDispositionFilename {
                download.filename = FilenameResolver.sanitize(cd)
            }
            download.filename = FilenameResolver.ensuringExtension(download.filename, mimeType: probe.mimeType)
        }

        guard let total = download.totalBytes else {
            // Server never reported a size (no Content-Length / chunked transfer /
            // HEAD-blocked). Don't refuse — pull the whole body in one connection.
            try await runSingleStream(knownTotal: nil)
            return
        }

        // 2. Disk space pre-check.
        //    A resume needs room only for what's left — but recorded progress
        //    counts only if its partial is really there (see step 4b).
        let alreadyWritten = Self.fileSize(at: download.partialFileURL) == total ? download.bytesDownloaded : 0
        if let available = DiskSpaceChecker.availableBytes(at: download.destinationFolder),
           let required = Self.preflightDiskShortfall(total: total, alreadyWritten: alreadyWritten, available: available) {
            throw CoordinatorError.insufficientDiskSpace(required: required, available: available)
        }

        // 2b. Size known, but the server refuses Range. Chunking is impossible:
        //     *every* worker — including a lone whole-file one — gets a 200 with
        //     the entire body, which `StreamingDelegate` rightly reports as
        //     `rangeRefused`, a non-retryable error. Planning one chunk isn't
        //     enough; the request must also go out without a `Range` header.
        //     Stream it in a single connection, the way a browser does.
        if !download.supportsRange {
            try await runSingleStream(knownTotal: total)
            return
        }

        // 3. Load any cap previously learned for this host.
        if let host = download.url.host {
            perHostCap = await hostCapStore.cap(for: host)
            if let cap = perHostCap, cap < download.threadCount {
                Log.engine.info("Using learned host cap of \(cap) for \(host) (user requested \(self.download.threadCount)).")
            }
        }


        // A new run (first start or a Resume) gets a fresh attempt budget; the
        // persisted counts are history from connections that no longer exist.
        for i in download.chunks.indices { download.chunks[i].attempts = 0 }

        // 4. Plan chunks (only if not already planned by a previous run).
        //    Slice range-capable downloads into smaller pieces than workers so
        //    finished workers steal the next outstanding piece (work-stealing);
        //    a no-range server gets a single stream.
        if download.chunks.isEmpty {
            let plannedThreads = download.supportsRange ? effectiveThreadCount() : 1
            let pieceCap = download.supportsRange ? ChunkPlanner.defaultTargetPieceBytes : nil
            download.chunks = ChunkPlanner.plan(totalBytes: total, requestedThreads: plannedThreads, maxPieceBytes: pieceCap)
        }

        // 4b. Recorded progress is only real if the partial holding it is still
        //     there. A missing (or wrong-sized) partial would be recreated as a
        //     sparse file of zeros that the chunk records claim is downloaded.
        if download.bytesDownloaded > 0, Self.fileSize(at: download.partialFileURL) != total {
            if Self.fileSize(at: download.partialFileURL) == nil,
               download.chunks.allSatisfy(\.isComplete),
               Self.fileSize(at: download.destinationURL) == total {
                // Finished and moved into place, but the state write was lost
                // (crash/force-quit between the move and the save). Adopt it
                // rather than "completing" a zero-filled "(2)" copy.
                Log.engine.info("\(self.download.filename) is already at its destination — marking completed.")
                adoptedFinishedFile = true
                return
            }
            Log.engine.warning("Partial for \(self.download.filename) is missing or the wrong size — re-downloading its recorded progress.")
            try? FileManager.default.removeItem(at: download.partialFileURL)
            for i in download.chunks.indices { download.chunks[i].bytesWritten = 0 }
        }

        // 5. Open writer over preallocated sparse file.
        try FileManager.default.createDirectory(
            at: download.destinationFolder, withIntermediateDirectories: true
        )
        writer = try FileWriter(url: download.partialFileURL, totalBytes: total)

        // 5b. Decide whether this run may use extra network links.
        await decideBondingEligibility()

        // 6. Mark downloading and start the publish loop.
        download.status = .downloading
        download.error = nil
        await onStateChange(download)
        startPublishLoop()

        // 7. Orchestration loop. Spawns workers up to the effective cap, awaits
        //    them, repeats. Demotion mid-loop lowers the cap; cancelled workers
        //    drain, the next iteration spawns at the lower cap. Per-chunk byte
        //    progress is preserved across respawns via Chunk.bytesWritten.
        var idleRounds = 0
        while !download.chunks.allSatisfy(\.isComplete) {
            try Task.checkCancellation()
            if let err = pendingFatalError {
                pendingFatalError = nil
                throw err
            }
            await fillWorkersUpToTarget()
            // Workers keep finishing (and stealing or splitting work) during
            // the spawn stagger's sleeps, so the whole file can complete before
            // `fillWorkersUpToTarget` returns. That is success, not a stall.
            if inFlight.isEmpty, download.chunks.allSatisfy(\.isComplete) { break }
            if inFlight.isEmpty {
                // Every worker can finish or die during the spawn stagger's sleeps
                // (a pinned link that fails instantly does exactly this), leaving
                // incomplete pieces with nothing running. That is not a failure:
                // spawn again. Repeated real failures still end the run through
                // the attempt cap, link strikes or `pendingFatalError`; this guard
                // only stops a loop that can't spawn anything at all.
                idleRounds += 1
                if idleRounds > Self.maxIdleSpawnRounds { throw ChunkError.noWorkersRunnable }
                try await Task.sleep(nanoseconds: 50_000_000)
                continue
            }
            idleRounds = 0
            try await waitForAllChunks()
        }
    }

    /// Download in one connection with no `Range` header, appending straight to
    /// EOF. Used for the two cases where ranged chunking is impossible: the
    /// server never reported a size (`knownTotal == nil`), or it reported one but
    /// ignores `Range` and answers 200 with the whole body.
    ///
    /// Not resumable either way — a re-run restarts from byte 0 — so the partial
    /// is discarded up front. `start()` calls `complete()` after this returns.
    private func runSingleStream(knownTotal: Int64?) async throws {
        try FileManager.default.createDirectory(
            at: download.destinationFolder, withIntermediateDirectories: true
        )
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            do {
                try await runSingleStreamOnce(knownTotal: knownTotal, announce: attempt == 1)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // No Range means no resume — each retry restarts from byte 0 —
                // but one dropped connection still shouldn't fail the download.
                guard Self.isRetryableSingleStreamError(error), attempt < Self.maxSingleStreamAttempts else { throw error }
                Log.engine.warning("\(self.download.filename): single-stream attempt \(attempt) failed (\(error.localizedDescription)); restarting from 0.")
                await writer?.close()
                writer = nil
                let delay = Self.retryDelaySeconds(attempt: attempt, retryAfter: nil, random01: Double.random(in: 0..<1))
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    /// Attempts (first try included) for a download that can't use Range.
    static let maxSingleStreamAttempts = 5

    static func isRetryableSingleStreamError(_ error: Error) -> Bool {
        if case CoordinatorError.truncatedStream = error { return true }
        if error is ChunkError { return !isPermanentChunkError(error) }
        return isRetryable(error)
    }

    private func runSingleStreamOnce(knownTotal: Int64?, announce: Bool) async throws {
        // Start clean: a leftover partial can't be range-resumed here.
        try? FileManager.default.removeItem(at: download.partialFileURL)

        // One synthetic chunk carries `bytesWritten` so progress/snapshots work.
        // With a known size it spans the whole file so the UI shows a real
        // percentage and ETA; without one, `endByte = -1` leaves it at 0.
        let chunk = Chunk(startByte: 0, endByte: knownTotal.map { $0 - 1 } ?? -1)
        download.chunks = [chunk]
        download.supportsRange = false

        let writer = try FileWriter(url: download.partialFileURL, totalBytes: knownTotal ?? 0)
        self.writer = writer

        if announce {
            download.status = .downloading
            download.error = nil
            await onStateChange(download)
            startPublishLoop()
        }

        let worker = ChunkWorker(
            chunk: chunk,
            url: download.url,
            etag: nil,
            lastModified: nil,
            writer: writer,
            session: session,
            headers: download.requestHeaders,
            unbounded: true,
            rateLimiter: rateLimiter,
            credential: resolvedCredential,
            report: { [weak self] id, bytes in
                await self?.reportBytes(chunkID: id, bytes: bytes)
            }
        )
        try await worker.run()

        guard let knownTotal else {
            // Clean EOF — what we wrote is the whole file. Record the now-known
            // size so finalize/snapshot show it and `fractionComplete` reads 100%.
            download.totalBytes = download.bytesDownloaded
            return
        }

        // Size was known up front, so a short read is detectable: the connection
        // dropped mid-body. Don't finalize a truncated file — the caller retries
        // from scratch, and fails only once its attempts run out.
        guard download.bytesDownloaded >= knownTotal else {
            throw CoordinatorError.truncatedStream(
                expected: knownTotal, received: download.bytesDownloaded
            )
        }
    }

    /// User's `threadCount`, clamped by anything tighter we've learned (this
    /// session via `demotedThreadCount`, prior sessions via `perHostCap`) and by
    /// the adaptive probe's current ceiling.
    /// The ceiling on parallelism: what the user asked for, tightened by the cap
    /// learned for this host in a previous session and by any in-session
    /// demotion.
    ///
    /// There is no upward probe. A download opens at this count immediately —
    /// the probe it replaced added one connection per 3 s and stopped climbing
    /// the first time throughput didn't improve by 15%, which is the *expected*
    /// reading once the link is saturated. It therefore settled low precisely
    /// when extra connections were free. Backing off is now driven by evidence
    /// of host hostility instead (see `noteRapidFailure` / `DemotionPolicy`),
    /// which reacts in ~1 s rather than 3 s per step.
    private func effectiveThreadCount() -> Int {
        var cap = download.threadCount
        if let perHostCap { cap = min(cap, perHostCap) }
        if let demotedThreadCount { cap = min(cap, demotedThreadCount) }
        return max(1, cap)
    }

    /// Which limit is currently binding, for the inspector's "why am I only
    /// getting N connections?" line.
    private func bindingConstraint() -> ThreadLimitReason {
        let effective = effectiveThreadCount()
        if let demotedThreadCount, demotedThreadCount == effective { return .demoted }
        if let perHostCap, perHostCap == effective, perHostCap < download.threadCount {
            return .learnedHostCap
        }
        return .userSetting
    }

    /// Spawns workers (up to the effective target) for incomplete chunks that
    /// don't already have one. Staggers spawns by `spawnStaggerNanos` so anti-
    /// abuse middleboxes see a steady stream rather than a burst of N TCP SYNs
    /// from one IP.
    private func fillWorkersUpToTarget() async {
        let target = effectiveThreadCount()
        var spawnedThisCall = 0
        for chunk in download.chunks {
            if Task.isCancelled { return }
            if inFlight.count >= target { return }
            if chunk.isComplete { continue }
            if inFlight[chunk.id] != nil { continue }
            if spawnedThisCall > 0 {
                try? await Task.sleep(nanoseconds: Self.spawnStaggerNanos)
                if Task.isCancelled { return }
                // Re-check after the await. A worker can finish during the
                // stagger, and `chunkFinished` → `fillIdleSlots` fills the freed
                // slot synchronously — spawning here on the strength of a
                // pre-sleep reading would put us one over the cap.
                if inFlight.count >= target { return }
                // `chunk` is from the array as it was before the sleep. An
                // endgame split during it may have replaced this piece with two
                // fresh-ID halves; spawning on the stale ID would fail the whole
                // download with `chunkNotFound`. Re-read the live piece.
                guard let live = download.chunks.first(where: { $0.id == chunk.id }),
                      !live.isComplete, inFlight[live.id] == nil else { continue }
            }
            spawnWorker(chunkID: chunk.id)
            spawnedThisCall += 1
        }
    }

    private func processChunkWithRetries(chunkID: UUID, route: WorkerRoute) async throws {
        let maxAttempts = maxAttemptsPerChunk
        var attempt = 0
        // Set when the latest attempt got 429/503; rethrown if that was the
        // last attempt, so the piece's error says what actually happened.
        var lastBusy: ChunkError?
        while true {
            try Task.checkCancellation()
            attempt += 1
            lastBusy = nil
            // Server-supplied backoff (Retry-After) for this attempt, if any.
            var retryAfter: TimeInterval?
            let bytesBefore = chunkBytesWritten(chunkID)
            do {
                try await runChunkOnce(chunkID: chunkID, route: route)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch where Task.isCancelled {
                // We stopped this worker (split, demotion, stall restart), and
                // URLSession's "cancelled" beat the stream's own ending. It says
                // nothing about the piece or the host; read as a real error it
                // ended the whole run.
                throw CancellationError()
            } catch let err as ChunkError {
                // Some errors are non-retryable: server lied about Range support,
                // returned a wrong byte range, etc.
                switch err {
                case .linkRejected, .linkTransport:
                    // Pinned-link problems are the coordinator's to handle at the
                    // link level; don't count attempts against the piece.
                    throw err
                case .rangeRefused, .wrongContentRange, .chunkNotFound, .writerUnavailable, .authRequired:
                    recordChunkError(chunkID: chunkID, error: err)
                    throw err
                case .unexpectedStatus(let code) where Self.isTerminalHTTPStatus(code):
                    recordChunkError(chunkID: chunkID, error: err)
                    throw err
                case .serverBusy(_, let ra):
                    // 429/503 — retryable; honor the server's Retry-After.
                    recordChunkError(chunkID: chunkID, error: err)
                    retryAfter = ra
                    lastBusy = err
                default:
                    recordChunkError(chunkID: chunkID, error: err)
                }
            } catch {
                if !Self.isRetryable(error) {
                    recordChunkError(chunkID: chunkID, error: error)
                    throw error
                }
                recordChunkError(chunkID: chunkID, error: error)
            }

            // No real progress this attempt? Likely server-side anti-leech —
            // feed the demotion detector.
            // Pinned workers never feed it: a flaky phone link says nothing about
            // the host.
            let bytesAfter = chunkBytesWritten(chunkID)
            if route == .urlSession, bytesAfter - bytesBefore < DemotionPolicy.progressCutoff {
                await noteRapidFailure()
            }

            if attempt >= maxAttempts {
                if case .pinned(let id) = route {
                    throw ChunkError.linkRejected(linkID: id, serverRefused: false)
                }
                if let lastBusy { throw lastBusy }
                throw ChunkError.unexpectedStatus(0)
            }
            let delay = Self.retryDelaySeconds(
                attempt: attempt,
                retryAfter: retryAfter,
                random01: Double.random(in: 0..<1)
            )
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// Pure, testable backoff calculation. When the server gave an explicit
    /// `Retry-After`, honor it (clamped to `retryAfterMaxDelay`). Otherwise use
    /// exponential growth (`base · 2^(attempt-1)`), capped at `retryMaxDelay`,
    /// with "full jitter" in `[0.5, 1.0]·capped` to avoid synchronized retry
    /// storms across parallel chunks. `random01` is the jitter sample in `[0,1)`.
    static func retryDelaySeconds(attempt: Int, retryAfter: TimeInterval?, random01: Double) -> TimeInterval {
        if let ra = retryAfter, ra > 0 {
            return min(ra, retryAfterMaxDelay)
        }
        let exp = retryBaseDelay * pow(2.0, Double(max(0, attempt - 1)))
        let capped = min(exp, retryMaxDelay)
        let factor = 0.5 + 0.5 * min(max(random01, 0), 1)
        return capped * factor
    }

    private func chunkBytesWritten(_ id: UUID) -> Int64 {
        download.chunks.first(where: { $0.id == id })?.bytesWritten ?? 0
    }

    /// Records a no-progress attempt in the sliding window. When enough land
    /// within the window *and bytes are still flowing*, halve the effective
    /// worker count and persist the new cap for the host so the next download
    /// starts at this level.
    ///
    /// The throughput condition is what separates a hostile host from a dead
    /// link. A host rejecting excess connections keeps serving the survivors, so
    /// aggregate speed stays healthy; a local network fault fails every worker
    /// at once and speed collapses. Without the check, a brief Wi-Fi drop writes
    /// a persistent cap against a blameless server — and since this cap is
    /// remembered across launches, that host stays slow indefinitely.
    private func noteRapidFailure() async {
        let now = Date()
        rapidFailures.removeAll { now.timeIntervalSince($0) > DemotionPolicy.windowSeconds }
        rapidFailures.append(now)

        // With extra links in play, aggregate speed would hide a dead default
        // link behind a healthy phone and teach the host a cap it didn't earn.
        // Only the default link's own meter counts — and a link that has never
        // delivered a byte has no meter yet, which reads as zero, not aggregate.
        let throughput: Double
        if bondingEligible, !currentQuotas().isEmpty || hasPinnedInFlight {
            if let id = urlSessionLinkID, let meter = linkMeters[id] {
                throughput = await meter.currentSpeed()
            } else {
                throughput = 0
            }
        } else {
            throughput = await speedMeter.currentSpeed()
        }
        guard DemotionPolicy.shouldDemote(
            failureCount: rapidFailures.count,
            throughputBytesPerSecond: throughput
        ) else { return }

        let current = effectiveThreadCount()
        guard current > 1 else { return }
        let newTarget = max(1, current / 2)
        demotedThreadCount = newTarget
        rapidFailures.removeAll()
        Log.engine.warning("Anti-leech detected on \(self.download.url.host ?? "host"). Demoting workers \(current) → \(newTarget).")

        if let host = download.url.host {
            await hostCapStore.recordCap(newTarget, for: host)
        }

        cancelExcessWorkers(toRetain: newTarget)
    }

    /// Cancels the in-flight workers with the *least* progress — they're the
    /// most likely to be the ones being TCP-RSTed by the server. Survivors
    /// are the workers actually moving bytes.
    private func cancelExcessWorkers(toRetain: Int) {
        let excess = inFlight.count - toRetain
        guard excess > 0 else { return }
        let workersByProgress: [(UUID, Task<Void, Error>, Int64)] = inFlight.compactMap { id, task in
            guard let bw = download.chunks.first(where: { $0.id == id })?.bytesWritten else { return nil }
            return (id, task, bw)
        }.sorted { $0.2 < $1.2 }
        for (_, task, _) in workersByProgress.prefix(excess) {
            task.cancel()
        }
    }

    private func runChunkOnce(chunkID: UUID, route: WorkerRoute) async throws {
        guard let writer = self.writer else { throw ChunkError.writerUnavailable }
        guard let chunk = download.chunks.first(where: { $0.id == chunkID }) else {
            throw ChunkError.chunkNotFound
        }

        var worker = ChunkWorker(
            chunk: chunk,
            url: download.url,
            etag: download.etag,
            lastModified: download.lastModified,
            writer: writer,
            session: session,
            headers: download.requestHeaders,
            rateLimiter: rateLimiter,
            credential: resolvedCredential,
            report: { [weak self] id, bytes in
                await self?.reportBytes(chunkID: id, bytes: bytes)
            }
        )
        switch route {
        case .pinned(let linkID):
            if let pinnedTransport { worker.pinned = PinnedRoute(linkID: linkID, transport: pinnedTransport) }
        case .urlSession:
            if bondingEligible {
                worker.onLocalAddress = { [weak self] address in
                    Task { await self?.noteURLSessionLocalAddress(address) }
                }
            }
        }
        try await worker.run()
    }

    private func recordChunkError(chunkID: UUID, error: Error) {
        if let i = download.chunks.firstIndex(where: { $0.id == chunkID }) {
            if Self.countsTowardAttemptCap(error) {
                download.chunks[i].attempts += 1
            }
            download.chunks[i].lastError = error.localizedDescription
        }
    }

    /// Whether a failed attempt moves a piece toward `maxChunkAttempts`, the cap
    /// that fails the whole download. 429/503 don't: the server is alive and
    /// asking us to wait, which is the opposite of a broken piece. Counting them
    /// failed downloads from hosts that limit connections (a piece refused 25
    /// times at `Retry-After: 1` failed the download in about 25 s). A host that
    /// refuses every connection forever is caught by the stall watchdog, which
    /// parks the download as waiting to retry rather than failing it.
    static func countsTowardAttemptCap(_ error: Error) -> Bool {
        if case ChunkError.serverBusy = error { return false }
        return true
    }

    private func reportBytes(chunkID: UUID, bytes: Int) async {
        guard let i = download.chunks.firstIndex(where: { $0.id == chunkID }) else { return }
        download.chunks[i].bytesWritten += Int64(bytes)
        // A piece that's moving bytes is healthy, whatever its history. The
        // attempt cap is for pieces that fail *without* progressing; counting
        // every mid-body drop of a multi-GB piece made it fire near the end.
        if bytes > 0 { download.chunks[i].attempts = 0 }
        // Read the route before suspending: the worker may finish (and drop its
        // route) while the speed meter is awaited.
        let route = inFlightRoute[chunkID]
        await speedMeter.record(totalBytes: download.bytesDownloaded)
        if bondingEligible, let route, let linkID = routeLinkID(route) {
            linkBytes[linkID, default: 0] += Int64(bytes)
            let meter: SpeedMeter
            if let existing = linkMeters[linkID] {
                meter = existing
            } else {
                meter = SpeedMeter()
                linkMeters[linkID] = meter
            }
            await meter.record(totalBytes: linkBytes[linkID] ?? 0)
        }
    }

    private func noteURLSessionLocalAddress(_ address: String) {
        let clean = LinkAddresses.normalize(address) ?? address
        if let link = currentLinks.first(where: { $0.addresses.contains(clean) }) {
            urlSessionLinkID = link.id
        }
    }

    private func startPublishLoop() {
        publishTask?.cancel()
        diskCheckCounter = 0
        publishTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { break }
                await self?.publishSnapshot()
                await self?.checkDiskSpaceIfDue()
                await self?.checkStall()
                await self?.refreshLinks()
            }
        }
    }

    /// Keeps every worker slot busy, by stealing when there's outstanding work
    /// and splitting when there isn't.
    ///
    /// Stealing is preferred because it's free. Splitting cancels a live worker
    /// and reconnects, so it's the endgame fallback: once every remaining piece
    /// is assigned, a finishing worker would otherwise idle while one slow
    /// connection drains the tail. `SlotFiller` owns the choice; this is the
    /// plumbing that applies it.
    private func fillIdleSlots() {
        guard download.status == .downloading else { return }
        while true {
            let action = SlotFiller.nextAction(
                chunks: download.chunks,
                assigned: Set(inFlight.keys),
                cap: effectiveThreadCount()
            )
            switch action {
            case .none:
                return
            case .spawn(let chunkID):
                spawnWorker(chunkID: chunkID)
            case .split(let decision):
                applySplit(decision)
            }
        }
    }

    /// Replaces an in-flight chunk with two halves and runs both.
    ///
    /// The original's worker is cancelled and its dictionary entry removed
    /// first. Both halves carry fresh UUIDs, so when the cancelled task's
    /// `chunkFinished` runs it removes only its own dead entry rather than the
    /// newly-spawned one.
    private func applySplit(_ decision: ChunkSplitDecision) {
        if let oldTask = inFlight.removeValue(forKey: decision.originalID) {
            oldTask.cancel()
        }
        inFlightRoute.removeValue(forKey: decision.originalID)
        download.chunks[decision.originalIndex] = decision.shrunken
        download.chunks.append(decision.newChunk)
        splitCount += 1
        log.debug("Endgame split: piece \(decision.originalID) halved (\(self.splitCount) total)")
        spawnWorker(chunkID: decision.shrunken.id)
        spawnWorker(chunkID: decision.newChunk.id)
    }

    /// Periodically re-checks free space while downloading. The pre-flight check
    /// can't catch a volume filling up from another process during a long
    /// download; if the bytes still to fetch no longer fit, pause cleanly with a
    /// clear error (keeping the partial) instead of crashing on a write failure.
    private func checkDiskSpaceIfDue() async {
        guard download.status == .downloading else { return }
        diskCheckCounter += 1
        guard diskCheckCounter >= Self.diskCheckEveryNTicks else { return }
        diskCheckCounter = 0

        guard let total = download.totalBytes else { return }  // unknown size: nothing to compare
        let remaining = max(0, total - download.bytesDownloaded)
        guard remaining > 0 else { return }
        guard let available = DiskSpaceChecker.availableBytes(at: download.destinationFolder) else { return }

        if remaining > Int64(Double(available) * 0.98) {
            Log.engine.warning("Low disk for \(self.download.filename): need \(remaining) more bytes, \(available) free. Pausing.")
            download.error = CoordinatorError.insufficientDiskSpace(required: remaining, available: available).errorDescription
            await pause()
        }
    }

    /// Watchdog for a connection that's alive but delivering nothing. When bytes
    /// haven't moved for `stallTimeoutSeconds`, cancel the in-flight workers so the
    /// orchestration loop respawns them from their recorded offsets (the same drain-
    /// and-respawn path demotion uses). After `maxStallRestarts` with no recovery,
    /// fail cleanly via the orchestration loop (set `pendingFatalError`, cancel all).
    private func checkStall() async {
        guard download.status == .downloading, !download.chunks.isEmpty else { return }
        let now = Date()
        let bytes = download.bytesDownloaded
        if bytes > stallLastBytes {
            stallLastBytes = bytes
            stallLastProgressAt = now
            stallRestarts = 0
            return
        }
        guard now.timeIntervalSince(stallLastProgressAt) >= self.stallTimeoutSeconds else { return }
        // Nothing in flight → orchestration is between waves; let it respawn. Just
        // re-arm the timer so we don't immediately fire again.
        guard !inFlight.isEmpty else { stallLastProgressAt = now; return }

        if stallRestarts >= Self.maxStallRestarts {
            Log.engine.warning("\(self.download.filename) stalled — giving up after \(Self.maxStallRestarts) restart(s).")
            if pendingFatalError == nil {
                pendingFatalError = CoordinatorError.stalled
                for task in inFlight.values { task.cancel() }
            }
            return
        }
        stallRestarts += 1
        stallLastProgressAt = now
        Log.engine.warning("\(self.download.filename) stalled \(Int(self.stallTimeoutSeconds))s — restarting \(self.inFlight.count) worker(s) [\(self.stallRestarts)/\(Self.maxStallRestarts)].")
        for task in inFlight.values { task.cancel() }
    }

    private func publishSnapshot() async {
        let speed = await speedMeter.currentSpeed()
        let eta: TimeInterval?
        if let total = download.totalBytes {
            eta = await speedMeter.eta(totalBytes: total)
        } else {
            eta = nil
        }
        var links: [LinkStat] = []
        // Only while extra links are (or just were) in play: with bonding switched
        // off, or too few threads to split, a breakdown would show the phone
        // idling at 0 B/s for no reason. A link's failure status still shows
        // while bonding is on — it explains why only one link is carrying bytes.
        if bondingEligible,
           !currentQuotas().isEmpty || hasPinnedInFlight || (bonding.enabled && !linkStatuses.isEmpty) {
            var speeds: [String: Double] = [:]
            for (id, meter) in linkMeters { speeds[id] = await meter.currentSpeed() }
            var connections: [String: Int] = [:]
            for route in inFlightRoute.values {
                if let id = routeLinkID(route) { connections[id, default: 0] += 1 }
            }
            let shown = currentLinks.filter { bonding.isLinkEnabled($0.id) }
            links = LinkStatBuilder.build(links: shown, speeds: speeds, bytes: linkBytes,
                                          connections: connections, statuses: linkStatuses,
                                          knownNames: knownLinkNames)
        }
        let snap = DownloadSnapshot(
            id: download.id,
            status: download.status,
            bytesDownloaded: download.bytesDownloaded,
            totalBytes: download.totalBytes,
            speedBytesPerSec: speed,
            etaSeconds: eta,
            links: links
        )
        await onSnapshot(snap)
    }

    private func complete() async {
        publishTask?.cancel()
        publishTask = nil
        await writer?.close()
        writer = nil

        if adoptedFinishedFile {
            if let expected = download.expectedChecksum, let alg = download.checksumAlgorithm {
                do {
                    try ChecksumVerifier.verify(fileAt: download.destinationURL, expectedHex: expected, algorithm: alg)
                } catch {
                    await fail(with: error)
                    return
                }
            }
            download.status = .completed
            download.completedAt = download.completedAt ?? Date()
            download.error = nil
            collapseChunksForCompletion()
            await publishSnapshot()
            await onStateChange(download)
            return
        }

        // Integrity gate: verify the finished partial against an expected digest
        // before it's promoted to the final name. A mismatch fails the download
        // and leaves the (corrupt) partial in place for inspection rather than
        // handing the user a silently-wrong file.
        if let expected = download.expectedChecksum, let alg = download.checksumAlgorithm {
            do {
                try ChecksumVerifier.verify(
                    fileAt: download.partialFileURL,
                    expectedHex: expected,
                    algorithm: alg
                )
            } catch {
                await fail(with: error)
                return
            }
        }

        // Pick the destination folder: optionally a type-based subfolder. If the
        // subfolder can't be created, fall back to the root rather than failing.
        let targetFolder = categorizedDestinationFolder()
        // Resolve filename collision at the (possibly categorized) destination.
        let finalURL = FilenameResolver.uniqueURL(
            in: targetFolder,
            preferredName: download.filename
        )
        do {
            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: download.partialFileURL, to: finalURL)
            // Keep destinationFolder/filename consistent so destinationURL (Open /
            // Reveal) points at the real location after categorization.
            download.destinationFolder = targetFolder
            download.filename = finalURL.lastPathComponent
        } catch {
            await fail(with: CoordinatorError.finalizeFailed(error.localizedDescription))
            return
        }
        download.status = .completed
        download.completedAt = Date()
        download.error = nil
        collapseChunksForCompletion()
        await publishSnapshot()
        await onStateChange(download)
    }

    /// Replace the per-piece array with a single complete chunk once the file has
    /// been finalized.
    ///
    /// The pieces only exist to drive resume, and a finished download can't
    /// resume. Keeping up to `ChunkPlanner.maxPieces` of them forever costs ~33 KB
    /// of JSON *per completed download* in a queue file the store rewrites whole.
    /// The replacement preserves `bytesDownloaded` exactly — it's derived by
    /// summing `bytesWritten`, so the collapsed chunk has to carry the same total.
    private func collapseChunksForCompletion() {
        guard download.chunks.count > 1 else { return }
        let total = download.bytesDownloaded
        guard total > 0 else { return }
        download.chunks = [Chunk(startByte: 0, endByte: total - 1, bytesWritten: total)]
    }

    /// The folder the completed file should land in: a type-based subfolder when
    /// auto-sort is on and the file has a known category, else the destination root.
    private func categorizedDestinationFolder() -> URL {
        guard autoSortByType, let sub = CategoryFolder.subfolder(for: download.filename) else {
            return download.destinationFolder
        }
        let folder = download.destinationFolder.appendingPathComponent(sub, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        } catch {
            log.warning("Auto-sort: couldn't create \(sub, privacy: .public), using root: \(error.localizedDescription)")
            return download.destinationFolder
        }
    }

    /// Distinguish a user-initiated stop (which surfaces as `URLError.cancelled`
    /// once the URLSession task is cancelled) from a genuine failure. On a stop,
    /// the caller has already set `.paused`/`.cancelled`, so we leave it alone.
    ///
    /// Only `Task.isCancelled` proves a stop. A "cancelled" error without it is a
    /// failure like any other: returning on it left the row "Downloading" with
    /// nothing running.
    private func handleRunError(_ error: Error) async {
        if Task.isCancelled { return }
        // The server's copy changed under us (If-Range validator no longer
        // matches → it answered 200 to our ranged request). The partial is now
        // stale; restart once from byte 0 with a fresh probe rather than failing.
        if !didRestartForValidatorChange, Self.isValidatorChange(error, download: download) {
            didRestartForValidatorChange = true
            Log.engine.warning("Source file changed for \(self.download.filename) (validator mismatch). Restarting from scratch.")
            await restartFromScratch()
            return
        }
        // Server needs credentials we don't have — fail, but ask the engine to
        // prompt so the user can supply them and resume.
        if Self.isAuthRequired(error) {
            await onAuthRequired?()
        }
        if case CoordinatorError.stalled = error {
            await parkAfterStall()
            return
        }
        await fail(with: error)
    }

    /// The link stayed silent through every stall restart. Keep the partial and
    /// park the download as paused with "Waiting to retry…" — the engine (via
    /// `onStalled`) brings it back on a backoff timer.
    private func parkAfterStall() async {
        log.warning("Download \(self.download.id) stalled; waiting to retry.")
        publishTask?.cancel()
        publishTask = nil
        await writer?.close()
        writer = nil
        download.status = .paused
        download.error = Self.waitingToRetryMessage
        await publishSnapshot()
        await onStalled?()
        await onStateChange(download)
    }

    /// True for a 401/407 surfaced from the probe or a chunk worker.
    static func isAuthRequired(_ error: Error) -> Bool {
        if let ce = error as? ChunkError, case .authRequired = ce { return true }
        if let pe = error as? RangeProbeError, case .authRequired = pe { return true }
        return false
    }

    /// A `rangeRefused` after we'd recorded a validator means the file changed
    /// server-side (not that the server lacks Range support — we only send
    /// `If-Range` when a validator exists).
    static func isValidatorChange(_ error: Error, download: Download) -> Bool {
        guard download.supportsRange, download.etag != nil || download.lastModified != nil else { return false }
        if let ce = error as? ChunkError, case .rangeRefused = ce { return true }
        return false
    }

    /// Discards the partial and all planning so a fresh run re-probes and
    /// re-downloads cleanly. Runs *inline* inside the existing worker task — it
    /// must NOT call `stopRunning()` (which awaits that same task and would
    /// deadlock), so it tears down workers/writer directly.
    private func restartFromScratch() async {
        publishTask?.cancel(); publishTask = nil
        for t in inFlight.values { t.cancel() }
        inFlight.removeAll()
        inFlightRoute.removeAll()
        await writer?.close(); writer = nil
        pendingFatalError = nil
        stallLastBytes = -1
        stallLastProgressAt = Date()
        stallRestarts = 0

        try? FileManager.default.removeItem(at: download.partialFileURL)
        download.chunks = []
        download.totalBytes = nil
        download.etag = nil
        download.lastModified = nil
        await speedMeter.reset()

        do {
            try await runDownload()
            try Task.checkCancellation()
            await complete()
        } catch is CancellationError {
            // Paused/cancelled during the restart — caller already set status.
        } catch {
            // Same triage as a first run: a pause surfacing as
            // `URLError.cancelled` is not a failure, and a stall waits to retry.
            // `didRestartForValidatorChange` is already set, so this can't loop.
            await handleRunError(error)
        }
    }

    private func fail(with error: Error) async {
        log.error("Download \(self.download.id) failed: \(error.localizedDescription)")
        publishTask?.cancel()
        publishTask = nil
        await writer?.close()
        writer = nil
        download.status = .failed
        download.error = error.localizedDescription
        await publishSnapshot()
        await onStateChange(download)
    }

    /// A deny-list, not an allow-list: only errors that a retry can never fix are
    /// permanent. Everything else — DNS hiccups (`cannotFindHost`), a TLS
    /// handshake cut short (`secureConnectionFailed`), a cellular `dataNotAllowed`
    /// blip, a mangled body — retries. The old allow-list turned every unlisted
    /// transient code into a whole-download failure that Resume then completed.
    static func isRetryable(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            switch nsErr.code {
            case NSURLErrorBadURL,
                 NSURLErrorUnsupportedURL,
                 NSURLErrorUserAuthenticationRequired,
                 NSURLErrorUserCancelledAuthentication,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired,
                 NSURLErrorFileDoesNotExist,
                 NSURLErrorNoPermissionsToReadFile,
                 NSURLErrorCancelled:
                return false
            default:
                return true
            }
        }
        return true
    }

    /// HTTP status codes that won't change on retry. 408 (timeout) and 429
    /// (rate limit) are intentionally excluded — those are transient.
    /// Consecutive orchestration rounds that may end with nothing in flight before
    /// the run gives up (~1 s at 50 ms apart). See the orchestration loop.
    static let maxIdleSpawnRounds = 20

    static func isTerminalHTTPStatus(_ code: Int) -> Bool {
        switch code {
        case 401, 403, 404, 410, 451:
            return true
        default:
            return false
        }
    }

    /// True when the error is permanent (server said no, definitively). Drives
    /// the chunkFinished decision: permanent → fail the download; transient →
    /// let the orchestration loop respawn the worker, possibly at lower cap.
    static func isPermanentChunkError(_ error: Error) -> Bool {
        if let ce = error as? ChunkError {
            switch ce {
            case .rangeRefused, .wrongContentRange, .chunkNotFound, .writerUnavailable, .authRequired:
                return true
            case .unexpectedStatus(let code):
                return isTerminalHTTPStatus(code)
            case .noHttpResponse, .serverBusy, .linkRejected, .linkTransport, .noWorkersRunnable:
                return false
            }
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            return !isRetryable(error)
        }
        return false
    }

    // MARK: - Dynamic worker management

    private func currentQuotas() -> [LinkQuota] {
        guard bondingEligible else { return [] }
        let active = BondingPolicy.activeLinks(currentLinks, settings: bonding, excluded: excludedLinks)
        return BondingPolicy.quotas(links: active, threadCount: effectiveThreadCount())
    }

    /// Whether this run may use extra links, and if so the links to start from.
    private func decideBondingEligibility() async {
        bondingEligible = bonding.enabled
            && linkProvider != nil
            && pinnedTransport != nil
            && BondingEligibility.isEligible(
                url: download.url,
                supportsRange: download.supportsRange,
                appProxyConfigured: appProxyConfigured,
                systemProxyActive: systemProxyCheck(download.url)
            )
        if bondingEligible, let linkProvider {
            currentLinks = await linkProvider.usableLinks()
            urlSessionLinkID = currentLinks.first(where: \.isDefaultRoute)?.id
            for link in currentLinks { knownLinkNames[link.id] = (link.displayName, link.kind) }
        }
    }

    private var hasPinnedInFlight: Bool {
        inFlightRoute.values.contains { if case .pinned = $0 { return true } else { return false } }
    }

    /// Picks the link with the most free slots. URLSession counts against the
    /// default-route link's quota.
    private func pickRoute() -> WorkerRoute {
        let quotas = currentQuotas()
        guard !quotas.isEmpty else { return .urlSession }
        var occupied: [String: Int] = [:]
        let defaultID = quotas.first(where: \.isDefault)?.linkID
        for route in inFlightRoute.values {
            switch route {
            case .urlSession: if let defaultID { occupied[defaultID, default: 0] += 1 }
            case .pinned(let id): occupied[id, default: 0] += 1
            }
        }
        guard let quota = BondingPolicy.nextLink(quotas: quotas, occupied: occupied) else { return .urlSession }
        return quota.isDefault ? .urlSession : .pinned(quota.linkID)
    }

    private func routeLinkID(_ route: WorkerRoute) -> String? {
        switch route {
        case .urlSession: return urlSessionLinkID
        case .pinned(let id): return id
        }
    }

    private func spawnWorker(chunkID: UUID) {
        let route = pickRoute()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.processChunkWithRetries(chunkID: chunkID, route: route)
                await self.chunkFinished(chunkID: chunkID, error: nil)
            } catch {
                await self.chunkFinished(chunkID: chunkID, error: error)
                throw error
            }
        }
        inFlight[chunkID] = task
        inFlightRoute[chunkID] = route
    }

    private func chunkFinished(chunkID: UUID, error: Error?) {
        inFlight.removeValue(forKey: chunkID)
        inFlightRoute.removeValue(forKey: chunkID)
        if let ce = error as? ChunkError {
            switch ce {
            case .linkRejected(let linkID, let refused):
                excludeLink(linkID, status: refused ? .rejectedByServer : .down)
                if pendingFatalError == nil { fillIdleSlots() }
                checkJoinCondition()
                return
            case .linkTransport(let linkID, _):
                if linkStrikes.record(linkID) { excludeLink(linkID, status: .down) }
                if pendingFatalError == nil { fillIdleSlots() }
                checkJoinCondition()
                return
            default:
                break
            }
        }
        if let error, !(error is CancellationError) {
            let attempts = download.chunks.first(where: { $0.id == chunkID })?.attempts ?? 0
            // Permanent → fail the whole download. Hard attempt cap → also fail
            // (otherwise a hopelessly broken chunk would respawn forever).
            if Self.isPermanentChunkError(error) || attempts >= maxChunkAttempts {
                if pendingFatalError == nil {
                    pendingFatalError = error
                    for task in inFlight.values { task.cancel() }
                }
            }
            // Otherwise: transient. The orchestration loop respawns this chunk
            // on the next iteration, subject to the (possibly demoted) cap.
        }
        // A cleanly-finished worker immediately takes more work — stealing the
        // next outstanding piece, or splitting the tail once none are left —
        // instead of idling until the whole wave drains. Skip when tearing down
        // (fatal); `checkJoinCondition` handles that path.
        if error == nil, pendingFatalError == nil {
            fillIdleSlots()
        }
        checkJoinCondition()
    }

    private func excludeLink(_ linkID: String, status: LinkStat.Status) {
        guard !excludedLinks.contains(linkID) else { return }
        excludedLinks.insert(linkID)
        linkStatuses[linkID] = status
        Log.engine.warning("Dropping link \(linkID, privacy: .public) for \(self.download.filename, privacy: .public): \(status.rawValue, privacy: .public)")
        // Workers already on that link would only fail too.
        for (id, route) in inFlightRoute where route == .pinned(linkID) {
            inFlight[id]?.cancel()
        }
    }

    /// Picks up links appearing or disappearing mid-download. A vanished link's
    /// workers are cancelled now rather than left for the 30 s stall watchdog;
    /// their pieces keep their recorded progress and are re-spawned elsewhere.
    private func refreshLinks() async {
        guard bondingEligible, download.status == .downloading, let linkProvider else { return }
        let links = await linkProvider.usableLinks()
        guard links != currentLinks else { return }
        let usable = Set(links.map(\.id))
        let previous = Set(currentLinks.map(\.id))
        for link in links {
            knownLinkNames[link.id] = (link.displayName, link.kind)
            // A link that comes back gets another chance. Spawning onto it in the
            // moment before a refresh noticed it was gone excludes it as `.down`,
            // which would otherwise keep a replugged phone out for the whole run.
            // A server rejection is about the link's IP, so that one stays.
            if !previous.contains(link.id), excludedLinks.contains(link.id), linkStatuses[link.id] == .down {
                excludedLinks.remove(link.id)
            }
            if linkStatuses[link.id] == .down, !excludedLinks.contains(link.id) { linkStatuses[link.id] = nil }
        }
        for (id, route) in inFlightRoute {
            if case .pinned(let linkID) = route, !usable.contains(linkID) {
                linkStatuses[linkID] = .down
                inFlight[id]?.cancel()
            }
        }
        currentLinks = links
        // Keep the metrics-corrected interface unless it's gone.
        if urlSessionLinkID == nil || !usable.contains(urlSessionLinkID!) {
            urlSessionLinkID = links.first(where: \.isDefaultRoute)?.id
        }
        fillIdleSlots()
    }

    /// Resumes the orchestration loop's `waitForAllChunks` whenever inFlight
    /// drains. The loop then decides whether to spawn replacements (chunks
    /// still incomplete) or exit (all complete).
    private func checkJoinCondition() {
        guard let cont = joinContinuation else { return }
        guard inFlight.isEmpty else { return }
        joinContinuation = nil
        if let err = pendingFatalError {
            pendingFatalError = nil
            cont.resume(throwing: err)
        } else {
            cont.resume()
        }
    }

    private func waitForAllChunks() async throws {
        if inFlight.isEmpty {
            if let err = pendingFatalError {
                pendingFatalError = nil
                throw err
            }
            return
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.joinContinuation = cont
        }
    }

    // MARK: - Dynamic threading (live adjust)

    /// Settings changed mid-download. Workers on a link the user just switched
    /// off (or on any extra link, when bonding itself was switched off) stop now;
    /// their pieces keep their progress and respawn under the new quotas, which
    /// fall back to URLSession-only once fewer than two links remain active.
    func updateBonding(_ settings: BondingSettings) async {
        bonding = settings
        // Switched on mid-run: eligibility was decided (false) at step 5b, so
        // decide again. No restart — new spawns fill the extra links' quota as
        // the current pieces finish.
        if !bondingEligible, settings.enabled, download.status == .downloading,
           writer != nil, download.supportsRange {
            await decideBondingEligibility()
        }
        for (id, route) in inFlightRoute {
            if case .pinned(let linkID) = route, !settings.enabled || !settings.isLinkEnabled(linkID) {
                inFlight[id]?.cancel()
            }
        }
        await refreshLinks()
        fillIdleSlots()
    }

    /// Re-target the number of parallel chunks. When increasing, repeatedly halves
    /// the largest in-flight chunk (IDM's "in-half division rule"). When decreasing,
    /// drains naturally — extra workers finish their assigned ranges, no cancellation.
    func adjustThreadCount(_ target: Int) async {
        let clamped = max(1, min(Download.maxThreadCount, target))
        download.threadCount = clamped
        await onStateChange(download)

        guard download.supportsRange else { return }

        // Same rule as a worker freeing up: steal outstanding pieces first, split
        // the tail only when there are none. Lowering the count needs no action —
        // extra workers drain naturally as they finish their assigned ranges.
        fillIdleSlots()
        await onStateChange(download)
    }
}
