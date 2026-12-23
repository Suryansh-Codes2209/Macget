import Foundation
import OSLog
import Network

/// Events emitted to the UI ViewModel.
enum EngineEvent: Sendable {
    case added(Download)
    case stateChanged(Download)
    case snapshot(DownloadSnapshot)
    case removed(UUID)
    case settingsChanged(AppSettings)
}

/// Top-level actor that owns all downloads. Schedules them respecting
/// `AppSettings.maxConcurrentDownloads`. Persists state changes to a `DownloadStore`.
actor DownloadEngine {
    private var downloads: [UUID: Download] = [:]
    private var coordinators: [UUID: any HTTPDownloadJob] = [:]
    /// Media (`kind == .media`) downloads run via yt-dlp instead of the chunked
    /// coordinator. Tracked separately but surfaced through the same events.
    private var extractors: [UUID: MediaExtractionJob] = [:]
    /// Torrents (`kind == .torrent`) run through the shared aria2 daemon. Held
    /// separately from coordinators/extractors but counted in the same
    /// `maxConcurrentDownloads` budget.
    private var torrents: [UUID: TorrentJob] = [:]
    private var insertionOrder: [UUID] = []
    private var settings: AppSettings

    private let store: DownloadStore
    /// Rebuilt when the proxy / request-timeout setting changes (only when the
    /// engine owns it — an injected session, e.g. in tests, is left alone).
    private var session: URLSession
    private let ownsSession: Bool
    /// Shared bandwidth limiter handed to every coordinator/worker.
    private let rateLimiter: RateLimiter
    private let log = Logger(subsystem: "com.macget", category: "Engine")

    /// Watches network reachability so a dropped connection pauses active
    /// downloads into a holding state and auto-resumes them when the network
    /// returns — instead of burning retries through an outage.
    private var linkMonitorTask: Task<Void, Never>?
    /// Most recent link set; Task 11 derives aria2's bonding addresses from it.
    private var lastLinkSnapshot = LinkSnapshot(links: [], isOnline: true)
    /// Addresses the running (or next) aria2 daemon binds to.
    private var torrentBondingAddresses: [String] = []
    private var torrentRestartTask: Task<Void, Never>?
    /// Set once termination begins. A torrent restart still in flight must not
    /// start jobs (and so relaunch aria2) after shutdown has stopped the daemon.
    private var isShuttingDown = false
    private var networkPausedIDs: Set<UUID> = []
    /// Set while `pauseAll` runs, so slots it frees aren't refilled mid-loop.
    private var isPausingAll = false
    private var lastPathSatisfied = true

    /// Quiet-hours scheduling. A periodic timer pauses active downloads when the
    /// window closes and resumes them when it reopens. Held separately from
    /// `networkPausedIDs` so an item paused by both stays paused until both clear.
    private var scheduleTimer: Task<Void, Never>?
    private var scheduledPausedIDs: Set<UUID> = []

    /// Held while at least one download is active. Prevents macOS App Nap from
    /// throttling CPU/network when the user switches focus or minimizes the
    /// window. Released once no coordinators are running.
    private var activityToken: NSObjectProtocol?

    private let linkProvider: LinkProvider
    private let preferredEngine: @Sendable () -> HTTPEngine
    /// Nil in tests, so they never write to the user's own file.
    private let statsLog: EngineStatsLog?
    /// When each running HTTP download started, and the bytes it already had.
    private var runStarts: [UUID: (at: ContinuousClock.Instant, bytes: Int64)] = [:]
    /// The last run of each download, so its diagnostics still name the engine
    /// once the job is gone.
    private var lastRuns: [UUID: EngineRun] = [:]
    /// How often running HTTP downloads write their progress to the queue file:
    /// the most a crash or force-quit can lose.
    private let progressSaveInterval: Duration
    private var progressSaveTask: Task<Void, Never>?
    /// Seconds without bytes before a coordinator restarts its workers.
    private let stallTimeout: TimeInterval
    /// Wait before each automatic retry of a download whose link went silent
    /// through every stall restart. The last value repeats indefinitely.
    static let defaultStallRetryDelays: [TimeInterval] = [30, 60, 120, 300]
    private let stallRetryDelays: [TimeInterval]
    /// Downloads parked by the stall watchdog, each with its pending retry.
    private var stallRetryTasks: [UUID: Task<Void, Never>] = [:]
    /// Consecutive stall parks per download; picks the next backoff step.
    /// Cleared when the download completes or the user resumes it by hand.
    private var stallRetryCount: [UUID: Int] = [:]
    private let pinnedTransport: any PinnedTransport

    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation
    nonisolated let events: AsyncStream<EngineEvent>

    /// Invoked (on the main actor side) when a download needs credentials, so the
    /// app can prompt the user. Set once by `AppEnvironment`.
    private var authHandler: (@Sendable (UUID, SignIn) async -> Void)?

    init(
        store: DownloadStore,
        settings: AppSettings,
        session: URLSession? = nil,
        linkProvider: LinkProvider = NetworkLinkMonitor.shared,
        pinnedTransport: any PinnedTransport = NWPinnedTransport.shared,
        stallTimeout: TimeInterval = 30,
        stallRetryDelays: [TimeInterval] = DownloadEngine.defaultStallRetryDelays,
        preferredEngine: @escaping @Sendable () -> HTTPEngine = { HTTPEngine.preferred },
        statsLog: EngineStatsLog? = nil,
        progressSaveInterval: Duration = .seconds(5)
    ) {
        self.progressSaveInterval = progressSaveInterval
        self.statsLog = statsLog
        self.preferredEngine = preferredEngine
        self.stallTimeout = stallTimeout
        self.stallRetryDelays = stallRetryDelays.isEmpty ? Self.defaultStallRetryDelays : stallRetryDelays
        self.linkProvider = linkProvider
        self.pinnedTransport = pinnedTransport
        self.store = store
        self.settings = settings
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = URLSessionFactory.makeSession(
                requestTimeout: TimeInterval(settings.requestTimeoutSeconds),
                proxyHost: settings.proxyHost,
                proxyPort: settings.proxyPort
            )
            self.ownsSession = true
        }
        self.rateLimiter = RateLimiter(bytesPerSecond: settings.globalSpeedLimitBytesPerSec)
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { c in continuation = c }
        self.eventsContinuation = continuation
    }

    // MARK: - Public API

    /// Load persisted downloads and (per settings) auto-resume the unfinished ones.
    func loadPersistedAndResume() async {
        startNetworkMonitoring()
        startScheduleTimer()
        let persisted = await store.load()
        for var d in persisted {
            // Nothing is running yet, so `.downloading` is stale — a crash,
            // force-quit or lost shutdown write. Left as is, the scheduler
            // (which only starts `.queued`) would never pick it up and the row
            // would read "Downloading" forever with Pause/Resume dead.
            if d.status == .downloading {
                d.status = settings.resumeOnLaunch ? .queued : .paused
                await store.upsert(d)
            }
            downloads[d.id] = d
            insertionOrder.append(d.id)
            eventsContinuation.yield(.added(d))
        }
        if settings.resumeOnLaunch {
            await scheduleNextDownloads()
        }
    }

    /// Register the credential-prompt handler. Called once at startup.
    func setAuthHandler(_ handler: @escaping @Sendable (UUID, SignIn) async -> Void) {
        authHandler = handler
    }

    func updateSettings(_ newSettings: AppSettings) async {
        let oldMax = settings.maxConcurrentDownloads
        let oldBonding = settings.bonding
        let oldBondTorrents = settings.bondTorrents
        let sessionChanged = newSettings.requestTimeoutSeconds != settings.requestTimeoutSeconds
            || newSettings.proxyHost != settings.proxyHost
            || newSettings.proxyPort != settings.proxyPort
        settings = newSettings
        // Everything below reads `settings`, not `newSettings`: each `await` lets
        // a later settings change land first, and re-applying this call's values
        // after it would quietly revert that newer change.
        if ownsSession, sessionChanged {
            session = URLSessionFactory.makeSession(
                requestTimeout: TimeInterval(newSettings.requestTimeoutSeconds),
                proxyHost: newSettings.proxyHost,
                proxyPort: newSettings.proxyPort
            )
            log.info("Rebuilt URLSession for new proxy/timeout settings (applies to new downloads).")
        }
        if newSettings.bonding != oldBonding || newSettings.bondTorrents != oldBondTorrents {
            // Queued on the restart chain, not awaited: an aria2 restart takes
            // seconds, and holding this call open that long is what let a stale
            // settings value land after a newer one. A no-op (no aria2 restart)
            // unless the torrent address set actually changes.
            enqueueTorrentBonding()
        }
        if newSettings.bonding != oldBonding {
            for coordinator in coordinators.values {
                await coordinator.updateBonding(settings.bonding)
            }
        }
        await rateLimiter.setLimit(settings.globalSpeedLimitBytesPerSec)
        RustEngine.setRateLimit(bytesPerSecond: settings.globalSpeedLimitBytesPerSec.map(Int64.init))
        eventsContinuation.yield(.settingsChanged(settings))
        // Push seeding/bandwidth changes to a live aria2 daemon. Port changes are
        // launch-only and take effect the next time it starts.
        await Aria2Daemon.shared.applyOptions(settings.torrentOptions)
        // A schedule change (enabled/window) may open or close the window right now.
        await evaluateSchedule()
        if settings.maxConcurrentDownloads > oldMax {
            await scheduleNextDownloads()
        }
    }

    /// Add a brand-new download. Returns the assigned ID.
    @discardableResult
    func add(
        url: URL,
        destinationFolder: URL,
        filename: String? = nil,
        userSpecifiedFilename: Bool = false,
        threadCount: Int? = nil,
        startImmediately: Bool? = nil,
        requestHeaders: [String: String]? = nil,
        checksum: ChecksumSpec? = nil
    ) async -> UUID {
        let resolvedThreads = threadCount ?? settings.defaultThreadCount
        let dest = destinationFolder
        let resolvedName = filename ?? (url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent)
        // Prefer an explicitly-supplied checksum (Add sheet); otherwise fall back
        // to a `#sha256=…`/`#md5=…` URL fragment. The fragment is client-side only
        // (never sent on the wire), so it's a safe sidecar for the digest.
        let checksum = checksum ?? ChecksumSpec.parse(fragment: url.fragment)
        let download = Download(
            url: url,
            destinationFolder: dest,
            filename: resolvedName,
            threadCount: resolvedThreads,
            userSpecifiedFilename: userSpecifiedFilename,
            requestHeaders: RequestHeaderPolicy.sanitizeInbound(requestHeaders),
            expectedChecksum: checksum?.hex,
            checksumAlgorithm: checksum?.algorithm
        )
        downloads[download.id] = download
        insertionOrder.append(download.id)
        await store.upsert(download)
        eventsContinuation.yield(.added(download))

        let auto = startImmediately ?? settings.startDownloadsAutomatically
        if auto {
            await scheduleNextDownloads()
        }
        return download.id
    }

    /// Add a media download (YouTube / video page) to be resolved by yt-dlp.
    /// `pageURL` is the watch page; `filename`/`totalBytes` are provisional until
    /// the extractor reports the real values.
    @discardableResult
    func addMedia(
        pageURL: URL,
        mediaURL: URL? = nil,
        destinationFolder: URL,
        title: String? = nil,
        formatSelector: String? = nil,
        requestHeaders: [String: String]? = nil,
        startImmediately: Bool? = nil
    ) async -> UUID {
        let provisionalName = title.map(FilenameResolver.sanitize)
            ?? (pageURL.host.map { "\($0) video" } ?? "video")
        let download = Download(
            url: mediaURL ?? pageURL,
            destinationFolder: destinationFolder,
            filename: provisionalName,
            requestHeaders: RequestHeaderPolicy.sanitizeInbound(requestHeaders),
            kind: .media,
            pageURL: pageURL,
            formatSelector: formatSelector
        )
        downloads[download.id] = download
        insertionOrder.append(download.id)
        await store.upsert(download)
        eventsContinuation.yield(.added(download))

        let auto = startImmediately ?? settings.startDownloadsAutomatically
        if auto {
            await scheduleNextDownloads()
        }
        return download.id
    }

    /// Add a torrent from a magnet URI or a `.torrent` file's bytes.
    ///
    /// `filename` is provisional — aria2 reports the real torrent name once BEP-9
    /// metadata arrives, and `TorrentJob` adopts it.
    @discardableResult
    func addTorrent(
        magnet: URL? = nil,
        torrentData: Data? = nil,
        destinationFolder: URL,
        suggestedName: String? = nil,
        startImmediately: Bool? = nil
    ) async -> UUID? {
        guard magnet != nil || torrentData != nil else { return nil }
        let link = magnet.flatMap(MagnetLink.parse)

        // Clicking the same magnet twice is ordinary user behaviour — especially
        // while a torrent is still fetching metadata and the row looks idle.
        // Without this the second add reached aria2, came back "InfoHash … is
        // already registered", and left a phantom *failed* row sitting next to
        // the download that is actually running. Surface the existing row
        // instead. Only magnets are covered: a `.torrent`'s info hash isn't
        // known until aria2 parses the metainfo.
        if let infoHash = link?.infoHash,
           let existing = downloads.values.first(where: {
               $0.torrentInfoHash == infoHash && !$0.status.isTerminal
           }) {
            Log.engine.info("Ignoring duplicate torrent add for info hash \(infoHash, privacy: .public)")
            return existing.id
        }

        let name = suggestedName ?? link?.provisionalName ?? "Torrent"
        let download = Download(
            url: magnet ?? URL(string: "torrent:local")!,
            destinationFolder: destinationFolder,
            filename: FilenameResolver.sanitize(name),
            totalBytes: link?.exactLength,
            kind: .torrent,
            torrentInfoHash: link?.infoHash,
            torrentFileData: torrentData
        )
        downloads[download.id] = download
        insertionOrder.append(download.id)
        await store.upsert(download)
        eventsContinuation.yield(.added(download))

        let auto = startImmediately ?? settings.startDownloadsAutomatically
        if auto {
            await scheduleNextDownloads()
        }
        return download.id
    }

    /// Replace a torrent's file selection and restart it so aria2 picks up the
    /// new `--select-file`. Only meaningful before/while downloading.
    func updateTorrentFileSelection(_ id: UUID, selectedIndices: Set<Int>) async {
        guard var d = downloads[id], d.kind == .torrent, let files = d.torrentFiles else { return }
        d.torrentFiles = files.map { file in
            var copy = file
            copy.selected = selectedIndices.contains(file.index)
            return copy
        }
        downloads[id] = d
        await store.upsert(d)
        eventsContinuation.yield(.stateChanged(d))

        if let job = torrents[id] {
            await job.cancel()
            torrents.removeValue(forKey: id)
            var restarted = d
            restarted.status = .queued
            restarted.error = nil
            downloads[id] = restarted
            await store.upsert(restarted)
            eventsContinuation.yield(.stateChanged(restarted))
            await scheduleNextDownloads()
        }
    }

    func pause(_ id: UUID) async {
        if let task = stallRetryTasks.removeValue(forKey: id) {
            // Waiting to retry after a stall: pausing means "stop retrying".
            task.cancel()
            if var d = downloads[id], d.status == .paused {
                d.error = nil
                downloads[id] = d
                await store.upsert(d)
                eventsContinuation.yield(.stateChanged(d))
            }
        }
        if let coord = coordinators[id] {
            await coord.pause()
            // Coordinator's onStateChange will sync `downloads[id]`.
        } else if let job = extractors[id] {
            await job.pause()
        } else if let job = torrents[id] {
            await job.pause()
        } else if var d = downloads[id],
                  d.status == .queued || (d.kind == .torrent && d.status == .downloading) {
            // A downloading torrent with no job is mid aria2-restart: its job was
            // stopped and hasn't been started again yet. Recording the pause here
            // is what stops the restart from bringing it back.
            d.status = .paused
            downloads[id] = d
            await store.upsert(d)
            eventsContinuation.yield(.stateChanged(d))
        }
        await scheduleNextDownloads()
    }

    func resume(_ id: UUID) async {
        clearStallRetry(id)
        await requeue(id)
    }

    /// Paused/failed → queued, then let the scheduler start it.
    private func requeue(_ id: UUID) async {
        guard let d = downloads[id] else { return }
        guard d.status == .paused || d.status == .failed else {
            // Already running / completed / cancelled
            return
        }
        var updated = d
        updated.status = .queued
        updated.error = nil
        downloads[id] = updated
        await store.upsert(updated)
        eventsContinuation.yield(.stateChanged(updated))
        await scheduleNextDownloads()
    }

    func cancel(_ id: UUID) async {
        clearStallRetry(id)
        if let coord = coordinators[id] {
            await coord.cancelAndDiscard()
        } else if let job = extractors[id] {
            await job.cancelAndDiscard()
        } else if let job = torrents[id] {
            await job.cancel()
        } else if var d = downloads[id] {
            d.status = .cancelled
            downloads[id] = d
            try? FileManager.default.removeItem(at: d.partialFileURL)
            await store.upsert(d)
            eventsContinuation.yield(.stateChanged(d))
        }
        coordinators.removeValue(forKey: id)
        extractors.removeValue(forKey: id)
        torrents.removeValue(forKey: id)
        updateActivityState()
        await scheduleNextDownloads()
    }

    /// Removes a download from the queue. If active, cancels first. Optionally deletes the file on disk.
    func remove(_ id: UUID, deleteFile: Bool = false) async {
        clearStallRetry(id)
        if coordinators[id] != nil || extractors[id] != nil || torrents[id] != nil {
            await cancel(id)
        }
        if let d = downloads[id] {
            if deleteFile {
                try? FileManager.default.removeItem(at: d.destinationURL)
            }
            try? FileManager.default.removeItem(at: d.partialFileURL)
        }
        downloads.removeValue(forKey: id)
        insertionOrder.removeAll { $0 == id }
        lastRuns.removeValue(forKey: id)
        runStarts.removeValue(forKey: id)
        coordinators.removeValue(forKey: id)
        extractors.removeValue(forKey: id)
        torrents.removeValue(forKey: id)
        updateActivityState()
        await store.delete(id)
        eventsContinuation.yield(.removed(id))
        await scheduleNextDownloads()
    }

    func pauseAll() async {
        // Each pause below frees a slot, and the state change it reports
        // re-runs the scheduler while this loop is suspended — which used to
        // start the next queued row mid-pauseAll. Pause the queued rows first
        // and hold the scheduler off until every job has stopped.
        isPausingAll = true
        defer { isPausingAll = false }
        for (id, var d) in downloads where d.status == .queued && !hasLiveJob(id) {
            d.status = .paused
            downloads[id] = d
            await store.upsert(d)
            eventsContinuation.yield(.stateChanged(d))
        }
        for id in Array(coordinators.keys) {
            await coordinators[id]?.pause()
        }
        for id in Array(extractors.keys) {
            await extractors[id]?.pause()
        }
        for id in Array(torrents.keys) {
            await torrents[id]?.pause()
        }
    }

    func resumeAll() async {
        for (id, d) in downloads where d.status == .paused || d.status == .failed {
            clearStallRetry(id)
            var updated = d
            updated.status = .queued
            updated.error = nil
            downloads[id] = updated
            await store.upsert(updated)
            eventsContinuation.yield(.stateChanged(updated))
        }
        await scheduleNextDownloads()
    }

    func clearCompleted() async {
        let toRemove = downloads.values.filter { $0.status == .completed }.map(\.id)
        for id in toRemove {
            await remove(id, deleteFile: false)
        }
    }

    /// Called from AppDelegate on app termination.
    func suspendAllForShutdown() async {
        isShuttingDown = true
        progressSaveTask?.cancel()
        progressSaveTask = nil
        linkMonitorTask?.cancel()
        linkMonitorTask = nil
        scheduleTimer?.cancel()
        scheduleTimer = nil
        for id in coordinators.keys {
            await coordinators[id]?.suspend()
        }
        for id in extractors.keys {
            await extractors[id]?.suspend()
        }
        // A restart in flight sees `isShuttingDown` and starts nothing; wait for
        // it so it can't relaunch aria2 after the shutdown below.
        await torrentRestartTask?.value
        // Torrents stop polling, then aria2 is asked to exit cleanly — killing it
        // instead would lose its session file and in-flight piece state. Gated on
        // the daemon, not on `torrents`: mid-restart the map is empty while
        // aria2 may still be running.
        for id in torrents.keys {
            await torrents[id]?.suspendForShutdown()
        }
        for task in stallRetryTasks.values { task.cancel() }
        stallRetryTasks.removeAll()
        if await Aria2Daemon.shared.isRunning {
            await Aria2Daemon.shared.shutdown()
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    func currentDownloads() -> [Download] {
        insertionOrder.compactMap { downloads[$0] }
    }

    /// Apply a user-chosen manual queue order. Unknown IDs are ignored and any
    /// existing IDs not in `orderedIDs` are appended (kept in their prior order),
    /// so a stale UI order can never drop downloads. Persists immediately and
    /// reschedules — a reorder can change which queued item takes a free slot.
    func reorder(_ orderedIDs: [UUID]) async {
        var seen = Set<UUID>()
        var newOrder: [UUID] = []
        for id in orderedIDs where downloads[id] != nil {
            if seen.insert(id).inserted { newOrder.append(id) }
        }
        for id in insertionOrder where !seen.contains(id) {
            newOrder.append(id)
        }
        insertionOrder = newOrder
        await store.replaceAllImmediately(currentDownloads())
        await scheduleNextDownloads()
    }

    // MARK: - Network reachability

    private func startNetworkMonitoring() {
        guard linkMonitorTask == nil else { return }
        linkMonitorTask = Task { [weak self] in
            await NetworkLinkMonitor.shared.start()
            for await snapshot in await NetworkLinkMonitor.shared.updates() {
                await self?.handleLinkSnapshot(snapshot)
            }
        }
    }

    private func handleLinkSnapshot(_ snapshot: LinkSnapshot) async {
        let departed = Set(lastLinkSnapshot.links.map(\.id)).subtracting(snapshot.links.map(\.id))
        lastLinkSnapshot = snapshot
        // Idle keep-alive connections on a link that's gone can never be reused.
        for linkID in departed { await pinnedTransport.purgeIdle(linkID: linkID) }
        await handleNetworkPath(satisfied: snapshot.isOnline)
        enqueueTorrentBonding()
    }

    private func currentTorrentOptions() -> TorrentEngineOptions {
        var options = settings.torrentOptions
        options.bondingAddresses = torrentBondingAddresses
        return options
    }

    func torrentBondingFallbackActive() async -> Bool {
        await Aria2Daemon.shared.isBondingFallbackActive
    }

    /// `--multiple-interface` is launch-only, so a changed link set means
    /// restarting aria2. Restarts are chained so a later call waits for the
    /// in-flight one and then re-evaluates against the latest addresses.
    /// Fire-and-forget: callers never wait out a multi-second restart.
    private func enqueueTorrentBonding() {
        guard !isShuttingDown else { return }
        let previous = torrentRestartTask
        torrentRestartTask = Task { [weak self] in
            await previous?.value
            await self?.performTorrentBonding()
        }
    }

    /// MacGet owns the torrent queue: stop the jobs, stop the daemon, start the
    /// active ones again — aria2's `--continue` and control files resume them
    /// from their pieces on disk. Paused and seeding jobs are dropped, not
    /// restarted (resume re-adds a paused one through the scheduler).
    private func performTorrentBonding() async {
        guard !isShuttingDown else { return }
        let addresses = Self.torrentBondingAddresses(links: lastLinkSnapshot.links, settings: settings)
        guard !TorrentRestartPlan.sameAddressSet(addresses, torrentBondingAddresses) else { return }
        torrentBondingAddresses = addresses

        let plan = TorrentRestartPlan.plan(torrents.keys.map { ($0, downloads[$0]?.status ?? .cancelled) })
        let seeding = plan.drop.filter { downloads[$0]?.status == .completed }.count
        if !plan.restart.isEmpty {
            Log.engine.info("Network links changed — restarting \(plan.restart.count) torrent(s) on \(addresses.isEmpty ? "the default route" : addresses.joined(separator: ","), privacy: .public)")
        }
        if seeding > 0 {
            Log.engine.info("Network links changed — ending seeding for \(seeding) torrent(s)")
        }
        for id in plan.restart + plan.drop {
            await torrents[id]?.suspendForShutdown()
            torrents[id] = nil
        }
        // A dropped seeder's last snapshot said "Seeding" with a live upload
        // speed; nothing polls it any more, so settle the row on Completed.
        for id in plan.drop {
            guard let d = downloads[id], d.status == .completed else { continue }
            eventsContinuation.yield(.stateChanged(d))
            eventsContinuation.yield(.snapshot(DownloadSnapshot(
                id: id,
                status: .completed,
                bytesDownloaded: d.bytesDownloaded,
                totalBytes: d.totalBytes,
                speedBytesPerSec: 0,
                etaSeconds: nil,
                uploadSpeedBytesPerSec: 0,
                uploadedBytes: d.uploadedBytes,
                isSeeding: false
            )))
        }
        // Even with no job to restart, a running daemon holds the old flag.
        if await Aria2Daemon.shared.isRunning {
            await Aria2Daemon.shared.shutdown()
        }
        updateActivityState()
        // Re-read each status now: the plan predates the awaits above, and a
        // pause, cancel or app quit during them must win over the restart.
        for id in plan.restart {
            guard TorrentRestartPlan.shouldStartNow(currentStatus: downloads[id]?.status,
                                                    shuttingDown: isShuttingDown),
                  let d = downloads[id] else { continue }
            startTorrent(for: d)
        }
    }

    /// The addresses aria2 should spread peers across. Empty unless the user
    /// opted torrents into bonding (`bondTorrents`) — and an unchanged empty
    /// set is what keeps link changes from restarting aria2.
    static func torrentBondingAddresses(links: [NetworkLink], settings: AppSettings) -> [String] {
        guard settings.bondTorrents else { return [] }
        return BondingPolicy.torrentAddresses(links: links, settings: settings.bonding)
    }

    private func handleNetworkPath(satisfied: Bool) async {
        guard satisfied != lastPathSatisfied else { return }
        lastPathSatisfied = satisfied

        if !satisfied {
            // Snapshot ids first — pausing mutates `coordinators` via its callback.
            let activeIDs = coordinators.keys.filter { downloads[$0]?.status == .downloading }
            guard !activeIDs.isEmpty else { return }
            log.warning("Network lost — pausing \(activeIDs.count) active download(s) until it returns.")
            for id in activeIDs {
                guard let coord = coordinators[id] else { continue }
                networkPausedIDs.insert(id)
                await coord.pause()
                // The download may have finished while we awaited the pause; a
                // completed row must not be labelled (or held) as waiting.
                guard var d = downloads[id], d.status == .paused else {
                    networkPausedIDs.remove(id)
                    continue
                }
                d.error = "Waiting for network…"
                downloads[id] = d
                await store.upsert(d)
                eventsContinuation.yield(.stateChanged(d))
            }
        } else {
            let toResume = networkPausedIDs
            networkPausedIDs.removeAll()
            guard !toResume.isEmpty else { return }
            log.info("Network restored — resuming \(toResume.count) download(s).")
            for id in toResume {
                await resumeFromHold(id)
            }
        }
    }

    // MARK: - Quiet-hours scheduling

    /// Whether downloads are currently allowed to run, per the quiet-hours setting.
    private var scheduleWindowOpen: Bool {
        guard settings.scheduleEnabled else { return true }
        return DownloadWindow.isOpen(
            now: DownloadWindow.minutesNow(Date()),
            start: settings.scheduleStartMinutes,
            end: settings.scheduleEndMinutes
        )
    }

    private func startScheduleTimer() {
        guard scheduleTimer == nil else { return }
        scheduleTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)   // 30s tick
                if Task.isCancelled { break }
                await self?.evaluateSchedule()
            }
        }
    }

    /// Pause active downloads when the window closes; resume scheduler-paused ones
    /// when it reopens. Only resumes IDs *we* paused, and only if no other hold
    /// (network) still applies — so a manually-paused item is never auto-resumed.
    private func evaluateSchedule() async {
        if scheduleWindowOpen {
            if !scheduledPausedIDs.isEmpty {
                let toResume = scheduledPausedIDs
                scheduledPausedIDs.removeAll()
                log.info("Quiet hours ended — resuming \(toResume.count) download(s).")
                for id in toResume { await resumeFromHold(id) }
            }
            // Pick up anything queued while the window was closed (e.g. at launch).
            await scheduleNextDownloads()
        } else {
            let activeIDs = coordinators.keys.filter { downloads[$0]?.status == .downloading }
                + extractors.keys.filter { downloads[$0]?.status == .downloading }
            guard !activeIDs.isEmpty else { return }
            log.info("Quiet hours started — pausing \(activeIDs.count) active download(s).")
            for id in activeIDs {
                scheduledPausedIDs.insert(id)
                if let coord = coordinators[id] {
                    await coord.pause()
                } else if let job = extractors[id] {
                    await job.pause()
                } else if let job = torrents[id] {
                    await job.pause()
                }
                // Same race as the network hold: it may have completed meanwhile.
                guard var d = downloads[id], d.status == .paused else {
                    scheduledPausedIDs.remove(id)
                    continue
                }
                d.error = "Outside scheduled hours"
                downloads[id] = d
                await store.upsert(d)
                eventsContinuation.yield(.stateChanged(d))
            }
        }
    }

    /// Resume an on-hold download only if no hold still blocks it and the schedule
    /// window is open. Shared by the network monitor and the quiet-hours scheduler.
    private func resumeFromHold(_ id: UUID) async {
        guard !networkPausedIDs.contains(id), !scheduledPausedIDs.contains(id) else { return }
        guard scheduleWindowOpen else { return }
        await resume(id)
    }

    /// A diagnostics report for one download. Prefers the live coordinator (which
    /// has up-to-the-moment chunk attempts and concurrency state); falls back to
    /// the persisted record for inactive downloads.
    func diagnostics(for id: UUID) async -> String? {
        if let coord = coordinators[id] {
            return await coord.diagnosticsReport()
        }
        guard let d = downloads[id] else { return nil }
        return DownloadDiagnostics.report(for: d, run: lastRuns[id])
    }

    /// Per-piece progress and concurrency state for one download, for the
    /// inspector's segment map. Same live-first, persisted-fallback shape as
    /// `diagnostics(for:)`.
    func inspection(for id: UUID) async -> DownloadInspection? {
        if let coord = coordinators[id] {
            return await coord.inspectionSnapshot()
        }
        guard let d = downloads[id] else { return nil }
        return DownloadInspection(persisted: d)
    }

    /// Change a download's queue priority. Re-runs the scheduler so a newly
    /// high-priority queued item can take a free slot.
    func setPriority(id: UUID, priority: DownloadPriority) async {
        guard var d = downloads[id], d.priority != priority else { return }
        d.priority = priority
        downloads[id] = d
        await store.upsert(d)
        eventsContinuation.yield(.stateChanged(d))
        await scheduleNextDownloads()
    }

    /// Live-adjust the parallel chunk count for one download. Increases re-split
    /// the largest in-flight chunk; decreases drain naturally as workers finish.
    func adjustThreads(id: UUID, newThreads: Int) async {
        let clamped = max(1, min(Download.maxThreadCount, newThreads))
        if var d = downloads[id] {
            d.threadCount = clamped
            downloads[id] = d
            await store.upsert(d)
            eventsContinuation.yield(.stateChanged(d))
        }
        if let coord = coordinators[id] {
            await coord.adjustThreadCount(clamped)
        }
    }

    // MARK: - Scheduling

    private func scheduleNextDownloads() async {
        // Honor quiet hours: don't start new work while the window is closed.
        guard scheduleWindowOpen else { return }
        guard !isPausingAll else { return }
        let activeCount = activeJobCount
        let slots = max(0, settings.maxConcurrentDownloads - activeCount)
        guard slots > 0 else { return }

        // A download stays `.queued` until its coordinator gets past the probe and
        // reports `.downloading` — a network round-trip later. Status alone
        // therefore can't tell "waiting for a slot" from "already starting", and
        // anything that re-runs the scheduler in that window (a pause, a settings
        // change, a network blip, another download finishing) would start a
        // second job for the same id. Both then raced for the same partial file:
        // the winner moved it to the destination, the loser found nothing to move
        // and overwrote the record with a finalize error — a failed download with
        // the finished file sitting on disk. The live-job maps are the real
        // "already started" signal, so they gate the candidate list.
        let queued = insertionOrder.compactMap { id -> Download? in
            guard let d = downloads[id], d.status == .queued else { return nil }
            guard !hasLiveJob(id) else { return nil }
            return d
        }
        for d in DownloadScheduler.order(queued).prefix(slots) {
            switch d.kind {
            case .httpFile: startCoordinator(for: d)
            case .media:    startExtraction(for: d)
            case .torrent:  startTorrent(for: d)
            }
        }
    }

    /// Route a torrent to the shared aria2 daemon. Fails fast with an actionable
    /// message when aria2 isn't installed.
    private func startTorrent(for download: Download) {
        let id = download.id
        guard !hasLiveJob(id) else {
            Log.engine.error("Refusing to start a second job for \(download.filename, privacy: .public) — one is already running.")
            return
        }
        guard TorrentToolLocator.locate() != nil else {
            var d = download
            d.status = .failed
            d.error = Aria2Daemon.DaemonError.toolMissing.localizedDescription
            downloads[id] = d
            Task { await store.upsert(d) }
            eventsContinuation.yield(.stateChanged(d))
            return
        }
        let job = TorrentJob(
            download: download,
            options: currentTorrentOptions(),
            onStateChange: { [weak self] updated in
                await self?.handleStateChange(updated)
            },
            onSnapshot: { [weak self] snap in
                await self?.handleSnapshot(snap)
            }
        )
        torrents[id] = job
        updateActivityState()
        Task {
            await job.start()
        }
    }

    /// Route a media download to the yt-dlp extractor. Fails fast with a helpful
    /// message if the tools aren't installed.
    private func startExtraction(for download: Download) {
        let id = download.id
        guard !hasLiveJob(id) else {
            Log.engine.error("Refusing to start a second job for \(download.filename, privacy: .public) — one is already running.")
            return
        }
        guard let tools = MediaToolLocator.locate() else {
            var d = download
            d.status = .failed
            d.error = MediaError.toolsUnavailable.localizedDescription
            downloads[id] = d
            Task { await store.upsert(d) }
            eventsContinuation.yield(.stateChanged(d))
            return
        }
        let job = MediaExtractionJob(
            download: download,
            tools: tools,
            options: settings.mediaOptions,
            autoSortByType: settings.autoSortByType,
            onStateChange: { [weak self] updated in
                await self?.handleStateChange(updated)
            },
            onSnapshot: { [weak self] snap in
                await self?.handleSnapshot(snap)
            }
        )
        extractors[id] = job
        updateActivityState()
        Task {
            await job.start()
        }
    }

    /// Jobs holding a concurrency slot. Seeding torrents don't: they've
    /// finished downloading and only upload until aria2's seed limit.
    private var activeJobCount: Int {
        coordinators.count + extractors.count
            + torrents.keys.filter { downloads[$0]?.status != .completed }.count
    }

    /// Whether some job already owns this download. One id must never have two,
    /// because they'd share a partial file path and fight over it.
    private func hasLiveJob(_ id: UUID) -> Bool {
        coordinators[id] != nil || extractors[id] != nil || torrents[id] != nil
    }

    private func startCoordinator(for download: Download) {
        let id = download.id
        guard !hasLiveJob(id) else {
            Log.engine.error("Refusing to start a second job for \(download.filename, privacy: .public) — one is already running.")
            return
        }
        let coord = makeJob(for: download)
        coordinators[id] = coord
        runStarts[id] = (.now, download.bytesDownloaded)
        updateActivityState()
        startSavingProgress()
        Task {
            await coord.start()
        }
    }

    // MARK: - Saving progress

    /// Jobs report a state only when it changes, which for a long download can
    /// be hours apart. Without this, a crash or force-quit in between lost
    /// everything since the start. Runs while any HTTP download does.
    private func startSavingProgress() {
        guard progressSaveTask == nil else { return }
        progressSaveTask = Task { [weak self, progressSaveInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: progressSaveInterval)
                guard let self, await self.saveProgressOfRunning() else { return }
            }
        }
    }

    /// False once nothing is running, which ends the loop.
    private func saveProgressOfRunning() async -> Bool {
        guard !coordinators.isEmpty, !isShuttingDown else {
            progressSaveTask = nil
            return false
        }
        for (id, job) in coordinators { await saveProgress(id, of: job) }
        return true
    }

    private func saveProgress(_ id: UUID, of job: any HTTPDownloadJob) async {
        let record = await job.currentRecord()
        // Without Range support a resume starts over, so there's nothing to keep.
        guard record.status == .downloading, record.supportsRange, record.totalBytes != nil,
              record.bytesDownloaded > (downloads[id]?.bytesDownloaded ?? 0),
              await DownloadFiles.flushPartial(record) else { return }
        // Started over while flushing (the file changed on the server): the
        // record describes a partial that is gone. New pieces have new ids.
        let now = await job.currentRecord()
        guard Set(record.chunks.map(\.id)).isSubset(of: now.chunks.map(\.id)) else { return }
        // No suspension from here to the assignment: a pause, cancel or finish
        // that got in first wins.
        guard downloads[id]?.status == .downloading, coordinators[id] === job else { return }
        downloads[id]?.chunks = record.chunks
        guard let updated = downloads[id] else { return }
        await store.saveProgress(updated)
    }

    private func makeJob(for download: Download) -> any HTTPDownloadJob {
        let id = download.id
        let onStateChange: @Sendable (Download) async -> Void = { [weak self] updated in
            await self?.handleStateChange(updated)
        }
        let onSnapshot: @Sendable (DownloadSnapshot) async -> Void = { [weak self] snap in
            await self?.handleSnapshot(snap)
        }
        let onAuthRequired: @Sendable (SignIn) async -> Void = { [weak self] signIn in
            await self?.authHandler?(id, signIn)
        }
        let server = SignIn.server(host: download.url.host ?? "")
        let onStalled: @Sendable () async -> Void = { [weak self] in
            await self?.scheduleStallRetry(id)
        }
        let makeSwiftJob: @Sendable (Download) -> any HTTPDownloadJob = {
            [session, rateLimiter, stallTimeout, linkProvider, pinnedTransport, settings] download in
            DownloadCoordinator(
                download: download,
                session: session,
                rateLimiter: rateLimiter,
                maxAttemptsPerChunk: settings.maxRetriesPerChunk,
                stallTimeout: stallTimeout,
                autoSortByType: settings.autoSortByType,
                linkProvider: linkProvider,
                pinnedTransport: pinnedTransport,
                bonding: settings.bonding,
                appProxyConfigured: settings.proxyHost != nil,
                onStateChange: onStateChange,
                onSnapshot: onSnapshot,
                onAuthRequired: { await onAuthRequired(server) },
                onStalled: onStalled
            )
        }
        // An injected URLSession means the caller controls the network; the
        // Rust engine wouldn't go through it.
        let engine = EngineRouter.choose(
            preferred: ownsSession ? preferredEngine() : .swift,
            download: download
        )
        guard engine == .rust else { return makeSwiftJob(download) }
        log.info("Download \(id, privacy: .public) runs on the Rust engine \(RustEngine.version, privacy: .public)")
        RustEngine.setRateLimit(bytesPerSecond: settings.globalSpeedLimitBytesPerSec.map(Int64.init))
        return RustDownloadJob(
            download: download,
            maxAttemptsPerChunk: settings.maxRetriesPerChunk,
            idleTimeout: TimeInterval(settings.requestTimeoutSeconds),
            autoSortByType: settings.autoSortByType,
            resolveProxy: { [settings] in await ProxyRoute.resolve(for: $0, settings: settings) },
            linkProvider: linkProvider,
            bonding: settings.bonding,
            makeFallback: makeSwiftJob,
            onStateChange: onStateChange,
            onSnapshot: onSnapshot,
            onAuthRequired: onAuthRequired,
            onStalled: onStalled
        )
    }

    // MARK: - Stall retry

    /// The coordinator parked this download after its link went silent through
    /// every stall restart. Retry it after the next backoff step (30 s, 1 min,
    /// 2 min, then every 5 min) rather than leaving it failed.
    private func scheduleStallRetry(_ id: UUID) {
        guard !isShuttingDown else { return }
        let n = stallRetryCount[id, default: 0]
        stallRetryCount[id] = n + 1
        let delay = stallRetryDelays[min(n, stallRetryDelays.count - 1)]
        log.info("Download \(id, privacy: .public) stalled — retrying in \(Int(delay)) s.")
        stallRetryTasks[id]?.cancel()
        stallRetryTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.retryAfterStall(id)
        }
    }

    private func retryAfterStall(_ id: UUID) async {
        stallRetryTasks[id] = nil
        guard !isShuttingDown, let d = downloads[id], d.status == .paused,
              d.error == HTTPDownloadJobMessages.waitingToRetry else { return }
        // Another hold (network down, quiet hours) owns the resume instead.
        guard !networkPausedIDs.contains(id), !scheduledPausedIDs.contains(id), scheduleWindowOpen else { return }
        await requeue(id)
    }

    private func clearStallRetry(_ id: UUID) {
        stallRetryTasks.removeValue(forKey: id)?.cancel()
        stallRetryCount[id] = nil
    }

    private func handleStateChange(_ updated: Download) async {
        Log.engine.info("DIAG handleStateChange: id=\(updated.id, privacy: .public) status=\(String(describing: updated.status), privacy: .public) kind=\(String(describing: updated.kind), privacy: .public) bytes=\(updated.bytesDownloaded) err=\(updated.error ?? "nil", privacy: .public)")
        let wasCompleted = downloads[updated.id]?.status == .completed
        let job = coordinators[updated.id]
        downloads[updated.id] = updated
        await store.upsert(updated)
        eventsContinuation.yield(.stateChanged(updated))
        if updated.status == .completed {
            stallRetryCount[updated.id] = nil
            // A finished download is under no hold; don't resume it later.
            networkPausedIDs.remove(updated.id)
            scheduledPausedIDs.remove(updated.id)
        }
        if updated.status == .completed, !wasCompleted, settings.completionNotificationsEnabled {
            let name = updated.filename
            Task { @MainActor in CompletionNotifier.downloadCompleted(filename: name) }
        }
        if updated.status.isTerminal || updated.status == .paused {
            coordinators.removeValue(forKey: updated.id)
            extractors.removeValue(forKey: updated.id)
            // A completed torrent keeps its job — it is seeding — but no longer
            // counts against the concurrency budget (see `activeJobCount`).
            // Every other stop frees the job so Resume can start a fresh one.
            if updated.status != .completed {
                torrents.removeValue(forKey: updated.id)
            }
            updateActivityState()
            if let job, let start = runStarts.removeValue(forKey: updated.id) {
                await recordRun(of: updated, by: job, since: start)
            }
            await scheduleNextDownloads()
        }
    }

    /// Remembers how a run ended, and logs it when it finished or failed.
    private func recordRun(of download: Download, by job: any HTTPDownloadJob, since start: (at: ContinuousClock.Instant, bytes: Int64)) async {
        let run = await job.engineRun()
        // Removed meanwhile: keep nothing about it.
        if downloads[download.id] != nil { lastRuns[download.id] = run }
        guard let statsLog, download.status == .completed || download.status == .failed else { return }
        let seconds = (ContinuousClock.now - start.at) / .seconds(1)
        await statsLog.append(EngineStat(
            date: Date(),
            app: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            engine: run.engine.rawValue,
            result: download.status == .completed ? "completed" : "failed",
            // A run that started over can end with less than it began with.
            bytes: max(0, download.bytesDownloaded - start.bytes),
            seconds: (seconds * 100).rounded() / 100,
            resumed: start.bytes > 0,
            protocol: run.transport,
            retries: run.retries,
            fallback: run.fallback?.kind,
            failure: download.status == .failed ? run.failureKind : nil
        ))
    }

    /// Begin a `ProcessInfo` activity while any coordinator is running so
    /// macOS doesn't put us into App Nap (which throttles CPU and network
    /// when the app loses focus or is minimized). Release the token when
    /// no downloads are active so the system can save power normally.
    private func updateActivityState() {
        let active = !coordinators.isEmpty || !extractors.isEmpty
        if active && activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .automaticTerminationDisabled],
                reason: "Active download"
            )
        } else if !active, let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    private func handleSnapshot(_ snap: DownloadSnapshot) async {
        eventsContinuation.yield(.snapshot(snap))
    }
}
