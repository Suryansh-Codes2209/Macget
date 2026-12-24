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
    private var coordinators: [UUID: RustDownloadJob] = [:]
    /// Media (`kind == .media`) downloads: yt-dlp finds the streams, the Rust
    /// engine moves them. Surfaced through the same events.
    private var extractors: [UUID: MediaExtractionJob] = [:]
    /// Torrents (`kind == .torrent`), counted in the same
    /// `maxConcurrentDownloads` budget until they only seed.
    private var torrents: [UUID: TorrentJob] = [:]
    private var insertionOrder: [UUID] = []
    private var settings: AppSettings

    private let store: DownloadStore
    /// Starts a transfer in the Rust engine. Tests put a script here.
    private let startSession: RustDownloadJob.StartSession
    private let torrentEngine: any TorrentEngine
    /// Where yt-dlp and ffmpeg are. Tests put a script here.
    private let mediaTools: @Sendable () -> MediaTools?
    private let log = Logger(subsystem: "com.macget", category: "Engine")

    /// Watches network reachability so a dropped connection pauses active
    /// downloads into a holding state and auto-resumes them when the network
    /// returns — instead of burning retries through an outage.
    private var linkMonitorTask: Task<Void, Never>?
    /// Set once termination begins: nothing may start any more.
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
    /// Wait before each automatic retry of a download whose link went silent
    /// through every stall restart. The last value repeats indefinitely.
    static let defaultStallRetryDelays: [TimeInterval] = [30, 60, 120, 300]
    private let stallRetryDelays: [TimeInterval]
    /// Downloads parked by the stall watchdog, each with its pending retry.
    private var stallRetryTasks: [UUID: Task<Void, Never>] = [:]
    /// Consecutive stall parks per download; picks the next backoff step.
    /// Cleared when the download completes or the user resumes it by hand.
    private var stallRetryCount: [UUID: Int] = [:]

    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation
    nonisolated let events: AsyncStream<EngineEvent>

    /// Invoked (on the main actor side) when a download needs credentials, so the
    /// app can prompt the user. Set once by `AppEnvironment`.
    private var authHandler: (@Sendable (UUID, SignIn) async -> Void)?

    init(
        store: DownloadStore,
        settings: AppSettings,
        startSession: @escaping RustDownloadJob.StartSession = { try RustSession($0) },
        torrentEngine: any TorrentEngine = RustTorrents.shared,
        mediaTools: @escaping @Sendable () -> MediaTools? = { MediaToolLocator.locate() },
        linkProvider: LinkProvider = NetworkLinkMonitor.shared,
        stallRetryDelays: [TimeInterval] = DownloadEngine.defaultStallRetryDelays,
        statsLog: EngineStatsLog? = nil,
        progressSaveInterval: Duration = .seconds(5)
    ) {
        self.progressSaveInterval = progressSaveInterval
        self.statsLog = statsLog
        self.startSession = startSession
        self.torrentEngine = torrentEngine
        self.mediaTools = mediaTools
        self.stallRetryDelays = stallRetryDelays.isEmpty ? Self.defaultStallRetryDelays : stallRetryDelays
        self.linkProvider = linkProvider
        self.store = store
        self.settings = settings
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
        settings = newSettings
        // Everything below reads `settings`, not `newSettings`: each `await` lets
        // a later settings change land first, and re-applying this call's values
        // after it would quietly revert that newer change.
        if newSettings.bonding != oldBonding {
            for coordinator in coordinators.values {
                await coordinator.updateBonding(settings.bonding)
            }
            for job in extractors.values {
                await job.updateBonding(settings.bonding)
            }
        }
        RustEngine.setRateLimit(bytesPerSecond: settings.globalSpeedLimitBytesPerSec.map(Int64.init))
        eventsContinuation.yield(.settingsChanged(settings))
        await torrentEngine.apply(settings.torrentOptions)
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
            threadCount: settings.defaultThreadCount,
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
    /// `filename` is provisional: `TorrentJob` adopts the torrent's own name.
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
        // Without this the engine refuses the second one as a duplicate, which
        // leaves a phantom *failed* row next to the download that is running.
        // Surface the existing row instead. Only magnets are covered: a
        // `.torrent`'s info hash isn't known until the engine has read it.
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

    /// Choose which of a torrent's files to download.
    func updateTorrentFileSelection(_ id: UUID, selectedIndices: Set<Int>) async {
        guard var d = downloads[id], d.kind == .torrent, let files = d.torrentFiles else { return }
        if d.status == .downloading, let job = torrents[id] {
            await job.selectFiles(selectedIndices)
            return
        }
        let addsFiles = files.contains { !$0.selected && selectedIndices.contains($0.index) }
        // Finished, and now there is more to get: end the seeding and run it again.
        let runAgain = d.status == .completed && addsFiles
        if runAgain, let job = torrents[id] {
            await job.pause()
            d = downloads[id] ?? d
        }
        d.torrentFiles = files.map { file in
            var copy = file
            copy.selected = selectedIndices.contains(file.index)
            return copy
        }
        if runAgain {
            d.status = .queued
            d.completedAt = nil
        }
        downloads[id] = d
        await store.upsert(d)
        eventsContinuation.yield(.stateChanged(d))
        if runAgain { await scheduleNextDownloads() }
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
                  d.status == .queued {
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
            d.mediaParts = nil
            downloads[id] = d
            removeUnfinishedData(of: d)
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
            // A torrent that failed because a file was in the way must not
            // take that file with it.
            let isOurs = d.kind != .torrent || TorrentJob.ownsFiles(d)
            if deleteFile, isOurs {
                try? FileManager.default.removeItem(at: d.destinationURL)
            }
            if d.kind == .torrent, isOurs, let hash = d.torrentInfoHash { await torrentEngine.forget(infoHash: hash) }
            removeUnfinishedData(of: d)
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

    private func removeUnfinishedData(of d: Download) {
        try? FileManager.default.removeItem(at: d.partialFileURL)
        if d.kind == .media { try? FileManager.default.removeItem(at: MediaExtractionJob.workFolder(of: d)) }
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
        for id in Array(torrents.keys) {
            await torrents[id]?.suspend()
        }
        for task in stallRetryTasks.values { task.cancel() }
        stallRetryTasks.removeAll()
        await torrentEngine.shutdown()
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
        await handleNetworkPath(satisfied: snapshot.isOnline)
    }

    private func handleNetworkPath(satisfied: Bool) async {
        guard satisfied != lastPathSatisfied else { return }
        lastPathSatisfied = satisfied

        if !satisfied {
            // Snapshot ids first — pausing mutates `coordinators` via its callback.
            // A video yt-dlp downloads itself would start over: leave it running.
            let activeIDs = coordinators.keys.filter { downloads[$0]?.status == .downloading }
                + extractors.keys.filter { downloads[$0]?.status == .downloading && downloads[$0]?.mediaParts != nil }
            guard !activeIDs.isEmpty else { return }
            log.warning("Network lost — pausing \(activeIDs.count) active download(s) until it returns.")
            for id in activeIDs {
                networkPausedIDs.insert(id)
                await coordinators[id]?.pause()
                await extractors[id]?.pause()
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
        guard !isPausingAll, !isShuttingDown else { return }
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

    private func startTorrent(for download: Download) {
        let id = download.id
        guard !hasLiveJob(id) else {
            Log.engine.error("Refusing to start a second job for \(download.filename, privacy: .public) — one is already running.")
            return
        }
        let job = TorrentJob(
            download: download,
            options: settings.torrentOptions,
            engine: torrentEngine,
            onStateChange: { [weak self] updated in
                await self?.handleStateChange(updated)
            },
            onSnapshot: { [weak self] snap in
                await self?.handleSnapshot(snap)
            },
            onSeedingEnded: { [weak self] in
                await self?.seedingEnded(id)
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
        guard let tools = mediaTools() else {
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
            updater: settings.mediaUpdateTools ? .shared : nil,
            options: settings.mediaOptions,
            autoSortByType: settings.autoSortByType,
            makePart: { [weak self] in await self?.makePart($0, events: $1) },
            onStateChange: { [weak self] updated in
                await self?.handleStateChange(updated)
            },
            onSnapshot: { [weak self] snap in
                await self?.handleSnapshot(snap)
            },
            onStalled: { [weak self] in
                await self?.scheduleStallRetry(id)
            }
        )
        extractors[id] = job
        updateActivityState()
        startSavingProgress()
        Task {
            await job.start()
        }
    }

    /// Jobs holding a concurrency slot. Seeding torrents don't: they've
    /// finished downloading and only upload until a seeding limit.
    private var activeJobCount: Int {
        coordinators.count + extractors.count
            + torrents.keys.filter { downloads[$0]?.status != .completed }.count
    }

    private func seedingEnded(_ id: UUID) {
        torrents[id] = nil
        updateActivityState()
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
    /// everything since the start. Runs while any HTTP or video download does.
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
        guard !(coordinators.isEmpty && extractors.isEmpty), !isShuttingDown else {
            progressSaveTask = nil
            return false
        }
        for (id, job) in coordinators { await saveProgress(id, of: job) }
        for (id, job) in extractors { await saveProgress(id, of: job) }
        return true
    }

    private func saveProgress(_ id: UUID, of job: RustDownloadJob) async {
        guard let record = await job.flushedRecord(newerThan: downloads[id]?.bytesDownloaded ?? 0) else { return }
        // No suspension from here to the assignment: a pause, cancel or finish
        // that got in first wins.
        guard downloads[id]?.status == .downloading, coordinators[id] === job else { return }
        downloads[id]?.chunks = record.chunks
        guard let updated = downloads[id] else { return }
        await store.saveProgress(updated)
    }

    private func saveProgress(_ id: UUID, of job: MediaExtractionJob) async {
        guard let record = await job.flushedRecord() else { return }
        guard downloads[id]?.status == .downloading, extractors[id] === job else { return }
        downloads[id]?.chunks = record.chunks
        downloads[id]?.totalBytes = record.totalBytes
        downloads[id]?.mediaParts = record.mediaParts
        guard let updated = downloads[id] else { return }
        await store.saveProgress(updated)
    }

    /// One stream of a video. Its states go to the video's job.
    private func makePart(_ part: Download, events: MediaExtractionJob.PartEvents) -> RustDownloadJob {
        RustEngine.setRateLimit(bytesPerSecond: settings.globalSpeedLimitBytesPerSec.map(Int64.init))
        return RustDownloadJob(
            download: part,
            maxAttemptsPerChunk: settings.maxRetriesPerChunk,
            idleTimeout: TimeInterval(settings.requestTimeoutSeconds),
            resolveProxy: { [settings] in await ProxyRoute.resolve(for: $0, settings: settings) },
            linkProvider: linkProvider,
            bonding: settings.bonding,
            startSession: startSession,
            onStateChange: events.onStateChange,
            onSnapshot: events.onSnapshot
        )
    }

    private func makeJob(for download: Download) -> RustDownloadJob {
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
        let onStalled: @Sendable () async -> Void = { [weak self] in
            await self?.scheduleStallRetry(id)
        }
        RustEngine.setRateLimit(bytesPerSecond: settings.globalSpeedLimitBytesPerSec.map(Int64.init))
        return RustDownloadJob(
            download: download,
            maxAttemptsPerChunk: settings.maxRetriesPerChunk,
            idleTimeout: TimeInterval(settings.requestTimeoutSeconds),
            autoSortByType: settings.autoSortByType,
            resolveProxy: { [settings] in await ProxyRoute.resolve(for: $0, settings: settings) },
            linkProvider: linkProvider,
            bonding: settings.bonding,
            startSession: startSession,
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
              d.error == RustDownloadJob.waitingToRetry else { return }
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
    private func recordRun(of download: Download, by job: RustDownloadJob, since start: (at: ContinuousClock.Instant, bytes: Int64)) async {
        let run = await job.engineRun()
        // Removed meanwhile: keep nothing about it.
        if downloads[download.id] != nil { lastRuns[download.id] = run }
        guard let statsLog, download.status == .completed || download.status == .failed else { return }
        let seconds = (ContinuousClock.now - start.at) / .seconds(1)
        await statsLog.append(EngineStat(
            date: Date(),
            app: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            result: download.status == .completed ? "completed" : "failed",
            // A run that started over can end with less than it began with.
            bytes: max(0, download.bytesDownloaded - start.bytes),
            seconds: (seconds * 100).rounded() / 100,
            resumed: start.bytes > 0,
            protocol: run.transport,
            retries: run.retries,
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
