import Foundation
import os

/// Why a Rust session failed, in the words the app already uses. `StatusCopy`
/// picks its message from this text, so the engine's own wording only goes to
/// the log.
struct RustEngineError: Error, LocalizedError {
    let failure: RustEvent.Failure

    var errorDescription: String? {
        switch failure.kind {
        case .authRequired where failure.proxy != nil:
            return ChunkError.authRequired(code: 407).errorDescription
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
///
/// What the Rust engine can't do, or an error of its own, is handed to a
/// `fallback` job (the Swift engine), which carries on from the same pieces.
/// From then on this job only forwards to it.
actor RustDownloadJob: HTTPDownloadJob {
    typealias StartSession = @Sendable (RustSpec) throws -> any RustSessionHandle
    typealias ResolveProxy = @Sendable (URL) async -> ProxyRoute?
    typealias MakeFallback = @Sendable (Download) -> any HTTPDownloadJob

    private(set) var download: Download
    var currentDownload: Download { download }

    private let maxAttempts: Int
    private let idleTimeout: TimeInterval
    private let autoSortByType: Bool
    private let resolveProxy: ResolveProxy
    /// This run's route to the download's own server has no proxy.
    private var connectsDirectly = false
    private let linkProvider: (any LinkProvider)?
    private var bonding: BondingSettings
    private var bondingChanged = false
    private let hostCapStore: HostCapStore
    private let startSession: StartSession
    private let makeFallback: MakeFallback?
    private let onStateChange: @Sendable (Download) async -> Void
    private let onSnapshot: @Sendable (DownloadSnapshot) async -> Void
    private let onAuthRequired: (@Sendable (SignIn) async -> Void)?
    private let onStalled: (@Sendable () async -> Void)?

    private var runTask: Task<Void, Never>?
    private var session: (any RustSessionHandle)?
    /// Pause, cancel or shutdown asked for the stop and reports the state itself.
    private var stopRequested = false
    /// What to do at the terminal event of a session this job ended itself.
    private var ending: Ending?
    /// The job that took over, once this one gave up. At most one per run.
    private var fallback: (any HTTPDownloadJob)?
    /// The file changed on the server: `runToEnd` starts it over, once.
    private var restartRequested = false
    private var didRestart = false
    private enum Ending {
        case fail(any Error)
        /// Keep the partial and stop, showing this message.
        case pause(String?)
        case stalled
        case adoptFinishedFile
        /// Hand over to the Swift engine; the error is for the log, and for the
        /// user when there is no fallback.
        case fallBack(any Error)
        case startOver
    }

    private var latest: RustEvent.Progress?
    private var run = EngineRun(engine: .rust)
    private var perHostCap: Int?
    /// Engine piece numbers to the stable ids `Chunk` needs.
    private var chunkIDs: [UInt64: UUID] = [:]
    /// The links that are up, and those of them the engine was last told to use.
    private var currentLinks: [NetworkLink] = []
    private var offeredLinks: [RustLink] = []
    private var knownLinkNames: [String: (String, NetworkLink.Kind)] = [:]
    /// The only piece of a file whose size isn't known.
    private let openChunkID = UUID()
    private var linkMeters: [String: SpeedMeter] = [:]
    private let speedMeter = SpeedMeter()
    private var progressCount = 0
    /// Progress arrives every 250 ms; check free space about every 5 s.
    private static let diskCheckEveryNProgress = 20

    init(
        download: Download,
        maxAttemptsPerChunk: Int = 5,
        idleTimeout: TimeInterval = 30,
        autoSortByType: Bool = false,
        resolveProxy: @escaping ResolveProxy = { _ in .direct },
        linkProvider: (any LinkProvider)? = nil,
        bonding: BondingSettings = BondingSettings(),
        hostCapStore: HostCapStore = .shared,
        startSession: @escaping StartSession = { try RustSession($0) },
        makeFallback: MakeFallback? = nil,
        onStateChange: @escaping @Sendable (Download) async -> Void,
        onSnapshot: @escaping @Sendable (DownloadSnapshot) async -> Void,
        onAuthRequired: (@Sendable (SignIn) async -> Void)? = nil,
        onStalled: (@Sendable () async -> Void)? = nil
    ) {
        self.download = download
        self.maxAttempts = maxAttemptsPerChunk
        self.idleTimeout = idleTimeout
        self.autoSortByType = autoSortByType
        self.resolveProxy = resolveProxy
        self.linkProvider = linkProvider
        self.bonding = bonding
        self.hostCapStore = hostCapStore
        self.startSession = startSession
        self.makeFallback = makeFallback
        self.onStateChange = onStateChange
        self.onSnapshot = onSnapshot
        self.onAuthRequired = onAuthRequired
        self.onStalled = onStalled
    }

    // MARK: - HTTPDownloadJob

    func start() {
        guard runTask == nil, !stopRequested, !download.status.isTerminal else { return }
        runTask = Task { await self.runToEnd() }
    }

    func pause() async {
        if let fallback = await runningFallback() { return await fallback.pause() }
        guard download.status == .downloading || download.status == .queued else { return }
        download.status = .paused
        await stop()
        await onStateChange(download)
    }

    func cancelAndDiscard() async {
        if let fallback = await runningFallback() { return await fallback.cancelAndDiscard() }
        // Finished while the user reached for Cancel: the file is in place.
        guard download.status != .completed else { return }
        download.status = .cancelled
        await stop()
        try? FileManager.default.removeItem(at: download.partialFileURL)
        await onStateChange(download)
    }

    func suspend() async {
        if let fallback = await runningFallback() { return await fallback.suspend() }
        if download.status == .downloading { download.status = .paused }
        await stop()
        await onStateChange(download)
    }

    func updateBonding(_ settings: BondingSettings) async {
        if settings != bonding { bondingChanged = true }
        bonding = settings
        if let fallback = await runningFallback() { return await fallback.updateBonding(settings) }
        await refreshLinks()
    }

    func adjustThreadCount(_ target: Int) async {
        if let fallback = await runningFallback() { return await fallback.adjustThreadCount(target) }
        download.threadCount = max(1, min(Download.maxThreadCount, target))
        session?.send(.setConnections(download.threadCount))
        await onStateChange(download)
    }

    func diagnosticsReport() async -> String {
        if let fallback {
            let note = run.fallback.map { "\nRust engine handed over: \($0.kind), \($0.detail)" } ?? ""
            return await fallback.diagnosticsReport() + note
        }
        return DownloadDiagnostics.report(
            for: download,
            activeWorkers: latest?.workers ?? 0,
            effectiveThreads: effectiveThreads,
            perHostCap: perHostCap,
            limitedBy: limitedBy,
            splitCount: run.splits,
            run: run
        )
    }

    func engineRun() async -> EngineRun {
        guard let fallback else { return run }
        var theirs = await fallback.engineRun()
        theirs.fallback = run.fallback
        return theirs
    }

    func currentRecord() async -> Download {
        if let fallback { return await fallback.currentRecord() }
        return download
    }

    func inspectionSnapshot() async -> DownloadInspection {
        if let fallback { return await fallback.inspectionSnapshot() }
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
            demotedTo: limitedBy == .demoted || limitedBy == .throttled ? latest?.cap : nil,
            limitedBy: limitedBy,
            splitCount: run.splits ?? 0,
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
        case .demoted: .demoted
        case .throttled: .throttled
        }
    }

    // MARK: - Running

    /// Ends the session and waits until the engine has let go of the file.
    private func stop() async {
        stopRequested = true
        session?.send(.cancel)
        await runTask?.value
    }

    /// The fallback once it has started, so a pause that arrives during the
    /// handover can't reach it before its `start`.
    private func runningFallback() async -> (any HTTPDownloadJob)? {
        guard let fallback else { return nil }
        await runTask?.value
        return fallback
    }

    private func runToEnd() async {
        repeat {
            restartRequested = false
            await runSession()
        } while restartRequested && !stopRequested
    }

    private func runSession() async {
        guard !stopRequested else { return }
        let session: any RustSessionHandle
        do {
            let spec = try await makeSpec()
            guard !stopRequested else { return }
            session = try startSession(spec)
        } catch {
            await finish(.fallBack(error))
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
        if !ended { await finish(.fallBack(Self.internalError("no terminal event"))) }
    }

    private static func internalError(_ message: String) -> RustEngineError {
        RustEngineError(failure: .init(kind: .internal, message: message, httpStatus: nil, pieces: []))
    }

    private func makeSpec() async throws -> RustSpec {
        var spec = RustSpec(
            url: download.url.absoluteString,
            connections: download.threadCount,
            maxAttempts: maxAttempts,
            userAgent: URLSessionFactory.userAgent,
            headers: download.requestHeaders?.sorted { $0.key < $1.key }.map { [$0.key, $0.value] },
            credential: download.url.host.flatMap { .stored(for: .server(host: $0)) },
            idleTimeoutMs: Int(idleTimeout * 1000)
        )
        // Connecting directly would go around the user's proxy.
        guard let route = await resolveProxy(download.url) else { throw Self.internalError("a proxy the engine can't use") }
        connectsDirectly = route.hops == [.direct]
        if !connectsDirectly { spec.proxies = route.hops.map(RustSpec.Proxy.init) }
        if route.perAddress { spec.proxyPerOrigin = true }
        offeredLinks = await usableLinks()
        if !offeredLinks.isEmpty { spec.links = offeredLinks }
        return spec
    }

    // MARK: - Links

    /// The links the engine may combine: those that are up and that the user
    /// allows. None through a proxy, which an extra link would go around.
    private func usableLinks() async -> [RustLink] {
        guard connectsDirectly, let linkProvider, bonding.enabled else { return [] }
        currentLinks = await linkProvider.usableLinks()
        for link in currentLinks { knownLinkNames[link.id] = (link.displayName, link.kind) }
        return BondingPolicy.activeLinks(currentLinks, settings: bonding, excluded: [])
            .map { RustLink(id: $0.id, default: $0.isDefaultRoute) }
    }

    /// Tells the engine when a link came or went, or the user switched one.
    private func refreshLinks() async {
        let links = await usableLinks()
        guard links != offeredLinks else { return }
        offeredLinks = links
        session?.send(.setLinks(links))
    }

    /// The per-link breakdown, as `DownloadCoordinator` builds it.
    private func linkStats() async -> [LinkStat] {
        // The engine names the default route once it knows its interface.
        let reported = (latest?.links ?? []).filter { knownLinkNames[$0.id] != nil }
        guard !reported.isEmpty, bonding.enabled || reported.contains(where: { $0.status == .active && $0.connections > 0 }) else { return [] }
        var speeds: [String: Double] = [:]
        for (id, meter) in linkMeters { speeds[id] = await meter.currentSpeed() }
        var statuses: [String: LinkStat.Status] = [:]
        for link in reported where bonding.isLinkEnabled(link.id) {
            switch link.status {
            case .active: break
            case .rejected: statuses[link.id] = .rejectedByServer
            case .down: statuses[link.id] = .down
            }
        }
        return LinkStatBuilder.build(
            links: currentLinks.filter { bonding.isLinkEnabled($0.id) },
            speeds: speeds,
            bytes: Dictionary(uniqueKeysWithValues: reported.map { ($0.id, $0.bytes) }),
            connections: Dictionary(uniqueKeysWithValues: reported.map { ($0.id, $0.connections) }),
            statuses: statuses,
            knownNames: knownLinkNames)
    }

    private func handle(_ event: RustEvent) async {
        switch event {
        case .probed(let probed):
            run.transport = probed.protocol
            await begin(probed)
        case .routeNeeded(let origin):
            // Not awaited: a slow proxy script mustn't hold up other events.
            Task { [session, resolveProxy] in
                let route = if let url = URL(string: origin) { await resolveProxy(url) } else { ProxyRoute?.none }
                session?.send(.setRoute(origin: origin, proxies: route?.hops.map(RustSpec.Proxy.init) ?? []))
            }
        case .progress(let progress):
            await apply(progress)
        case .capLearned(let cap, let reason):
            Log.engine.info("Rust engine lowered \(self.download.filename) to \(cap) connection(s): \(reason.rawValue, privacy: .public)")
            // Remember it for the host's next download. Throttled down to one can
            // also mean the server was briefly too busy for anyone (a 503 with
            // nothing flowing), and that must not slow the host for a week.
            if let host = download.url.host, reason == .demoted || cap > 1 {
                await hostCapStore.recordCap(cap, for: host)
            }
        case .stalled:
            ending = .stalled
        case .done(let bytes, let stats):
            run.splits = stats.splits
            run.retries = stats.retries
            let total = download.totalBytes ?? bytes
            download.totalBytes = total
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
            await finish(ending ?? .fallBack(Self.internalError("stopped unasked")))
        case .failed(let failure):
            record(failure.pieces)
            Log.engine.error("Rust engine failed \(self.download.id, privacy: .public): \(failure.kind.rawValue, privacy: .public) \(failure.message)")
            await finish(ending ?? response(to: failure))
        }
    }

    private func response(to failure: RustEvent.Failure) -> Ending {
        let error = RustEngineError(failure: failure)
        // The engine asks the server about the file at every start; the Swift
        // engine skips that on a resume. A server that is busy or out of reach
        // for a moment must not fail a download that was already under way.
        if isTemporary(failure), download.totalBytes != nil, !download.chunks.isEmpty { return .stalled }
        switch failure.kind {
        case .unsupported, .internal:
            return .fallBack(error)
        case .validatorChanged, .partialMismatch:
            // What is on disk is no use for this file: start over, once.
            return didRestart ? .fail(error) : .startOver
        case .disk:
            // Not the server's doing and nothing is lost: wait for the user.
            return .pause(DownloadFiles.runningOutOfSpace(download)?.errorDescription ?? error.errorDescription)
        case .authRequired, .httpStatus, .wrongContentRange, .tlsCertificate, .truncated, .badURL, .network, .attemptsExhausted:
            return .fail(error)
        }
    }

    private func isTemporary(_ failure: RustEvent.Failure) -> Bool {
        switch failure.kind {
        case .network: true
        // A server error, or one of the 4xx that mean "try later". Unlike in
        // the Swift engine's workers, any other 4xx here is the answer to a
        // plain question about the file and won't change by waiting.
        case .httpStatus: failure.httpStatus.map { $0 >= 500 || $0 == 408 || $0 == 429 } ?? false
        default: false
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
        // A server that doesn't say how big the file is can only send all of
        // it, unless an earlier run learned the size.
        let recorded = download.bytesDownloaded > 0 ? download.totalBytes : nil
        download.supportsRange = probed.ranges && (probed.total ?? recorded) != nil
        do {
            // With bytes on disk the recorded size stands, and the engine
            // compares it with the server's.
            let kept = probed.total != nil || probed.ranges ? recorded : nil
            if let total = kept ?? probed.total {
                try DownloadFiles.checkDiskSpace(download, total: total)
                if DownloadFiles.reconcilePartial(&download, total: total) == .alreadyFinished {
                    end(.adoptFinishedFile)
                    return
                }
            }
            if kept == nil || download.bytesDownloaded == 0 {
                // Nothing to keep: take the file as the server has it now.
                download.totalBytes = probed.total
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
        if progress.total == nil {
            // As in the Swift engine: one piece without an end holds the count.
            download.chunks = [Chunk(id: openChunkID, startByte: 0, endByte: -1, bytesWritten: progress.bytes)]
        } else {
            record(progress.pieces)
        }
        await speedMeter.record(totalBytes: progress.bytes)
        for link in progress.links {
            let meter = linkMeters[link.id] ?? SpeedMeter()
            linkMeters[link.id] = meter
            await meter.record(totalBytes: link.bytes)
        }
        guard !stopRequested, ending == nil else { return }
        await publishSnapshot()
        progressCount += 1
        if progressCount % Self.diskCheckEveryNProgress == 0, !stopRequested,
           let error = DownloadFiles.runningOutOfSpace(download) {
            end(.pause(error.errorDescription))
            return
        }
        await refreshLinks()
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
            run.failureKind = EngineRun.failureKind(of: error)
            if let failure = (error as? RustEngineError)?.failure, failure.kind == .authRequired {
                await onAuthRequired?(failure.proxy.map { .proxy(host: $0.host, port: $0.port) } ?? .server(host: download.url.host ?? ""))
            }
        case .startOver:
            Log.engine.warning("\(self.download.filename) changed on the server. Starting over.")
            didRestart = true
            restartRequested = true
            try? FileManager.default.removeItem(at: download.partialFileURL)
            download.chunks = []
            download.totalBytes = nil
            download.etag = nil
            download.lastModified = nil
            ending = nil
            latest = nil
            chunkIDs = [:]
            linkMeters = [:]
            await speedMeter.reset()
            return
        case .fallBack(let error):
            guard let makeFallback else {
                await finish(.fail(error))
                return
            }
            let reason = EngineRun.Fallback(
                kind: EngineRun.failureKind(of: error),
                detail: (error as? RustEngineError)?.failure.message ?? error.localizedDescription)
            run.fallback = reason
            Log.engine.warning("Download \(self.download.id, privacy: .public) falls back to the Swift engine: \(reason.kind, privacy: .public), \(reason.detail)")
            let job = makeFallback(download)
            fallback = job
            await job.start()
            // It was built with the settings this download started with.
            if bondingChanged { await job.updateBonding(bonding) }
            return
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
            etaSeconds: eta,
            links: await linkStats()
        ))
    }
}
