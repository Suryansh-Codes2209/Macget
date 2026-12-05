import Foundation
import OSLog

/// Coordinator-equivalent for a `kind == .torrent` download.
///
/// Structural twin of `MediaExtractionJob`: it drives an external process (here
/// the shared `aria2c` daemon, over JSON-RPC) and reports through the same
/// `onStateChange`/`onSnapshot` callbacks the engine wires for
/// `DownloadCoordinator`, so the list view renders torrent rows unchanged.
actor TorrentJob {
    private(set) var download: Download
    private let options: TorrentEngineOptions
    private let daemon: Aria2Daemon

    /// aria2's handle for this download. Reassigned when a magnet's metadata
    /// resolves — aria2 completes the metadata GID and spawns a new one for the
    /// real transfer, reported via `followedBy`.
    private var gid: String?
    private var client: Aria2RPCClient?
    private var pollTask: Task<Void, Never>?
    private let log = Logger(subsystem: "com.macget", category: "TorrentJob")

    /// Set while the user asked to pause/cancel, so a poll in flight doesn't
    /// clobber the resulting state.
    private var isStopping = false

    /// True between adding a magnet and following aria2's metadata handoff.
    ///
    /// A magnet's first GID downloads only the *metainfo* (a few hundred KB).
    /// That GID reaches `complete` with `completedLength == totalLength`, which
    /// looks exactly like a finished download — mark the row complete there and
    /// the real multi-gigabyte transfer never gets reported at all.
    private var isAwaitingMetadata = false

    /// Polls remaining in which to check a resolved magnet's `private` flag.
    ///
    /// aria2 writes `<infoHash>.torrent` (via `--bt-save-metadata`) a moment
    /// after `followedBy` appears, so checking once at the handoff can lose the
    /// race. Ten polls at 250ms is 2.5s — long enough, and bounded so a torrent
    /// with no metadata file never re-reads forever.
    private var privateCheckPollsRemaining = 0

    let onStateChange: @Sendable (Download) async -> Void
    let onSnapshot: @Sendable (DownloadSnapshot) async -> Void

    /// Matches `DownloadCoordinator`'s publish cadence so the UI updates at one
    /// rate regardless of download kind.
    private static let pollInterval = Duration.milliseconds(250)

    init(
        download: Download,
        options: TorrentEngineOptions,
        daemon: Aria2Daemon = .shared,
        onStateChange: @escaping @Sendable (Download) async -> Void,
        onSnapshot: @escaping @Sendable (DownloadSnapshot) async -> Void
    ) {
        self.download = download
        self.options = options
        self.daemon = daemon
        self.onStateChange = onStateChange
        self.onSnapshot = onSnapshot
    }

    var currentDownload: Download { download }

    // MARK: - Lifecycle

    func start() async {
        guard pollTask == nil, !download.status.isTerminal else { return }
        // Torrents report one aggregate progress number, so a single synthetic
        // chunk carries it — same trick `MediaExtractionJob` uses.
        if download.chunks.isEmpty {
            download.chunks = [Chunk(startByte: 0, endByte: -1)]
        }
        isStopping = false

        do {
            let client = try await daemon.client(options: options)
            // A restart can suspend this job while it awaits the daemon.
            guard !isStopping else { return }
            self.client = client
            let gid = try await add(using: client)
            guard !isStopping else { return }
            self.gid = gid
            download.status = .downloading
            download.error = nil
            await onStateChange(download)
            startPolling()
        } catch {
            await fail(with: error)
        }
    }

    /// Add-time tracker decision, pure so it can be tested without a daemon.
    ///
    /// A magnet passes `nil` here: its `private` flag is unknowable until
    /// metadata arrives, and the metadata fetch itself needs peers. It is
    /// corrected at the handoff by `dropTrackersIfPrivate`.
    static func trackerOption(torrentFileData: Data?, addPublicTrackers: Bool) -> String? {
        let isPrivate = torrentFileData.map(TorrentMetainfo.isPrivate) ?? false
        return TorrentTrackers.option(isPrivate: isPrivate, enabled: addPublicTrackers)
    }

    private func add(using client: Aria2RPCClient) async throws -> String {
        var addOptions: [String: String] = ["dir": download.destinationFolder.path]
        // Honour an existing file selection across a resume.
        if let files = download.torrentFiles, !files.isEmpty {
            let selected = files.filter(\.selected).map { String($0.index) }
            // Selecting nothing would download nothing; treat it as "everything".
            if !selected.isEmpty, selected.count != files.count {
                addOptions["select-file"] = selected.joined(separator: ",")
            }
        }
        if let trackers = Self.trackerOption(
            torrentFileData: download.torrentFileData,
            addPublicTrackers: options.addPublicTrackers
        ) {
            addOptions["bt-tracker"] = trackers
        }

        if let data = download.torrentFileData {
            // A .torrent carries its own metainfo, so there's no metadata phase.
            isAwaitingMetadata = false
            return try await client.addTorrent(data, options: addOptions)
        }
        isAwaitingMetadata = true
        return try await client.addURI(download.url.absoluteString, options: addOptions)
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let keepGoing = await self.poll()
                if !keepGoing { return }
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    // MARK: - Polling

    /// One status poll. Returns false when the job has reached a terminal state
    /// and polling should stop.
    private func poll() async -> Bool {
        guard !isStopping, let client, let gid else { return false }

        let status: Aria2Status
        do {
            status = try await client.tellStatus(gid: gid)
        } catch {
            // A transport blip shouldn't kill a running torrent; a persistent
            // failure will surface when the daemon is gone.
            if case Aria2Error.rpc = error {
                await fail(with: error)
                return false
            }
            return true
        }

        // Magnet metadata resolved: aria2 finishes the metadata GID and hands off
        // to a new one. Follow it, otherwise progress freezes at 0 forever.
        if let next = status.followedBy.first {
            self.gid = next
            isAwaitingMetadata = false
            // The metadata GID's totals describe the metainfo, not the content.
            // Clear them so the child's real size replaces them cleanly.
            download.totalBytes = nil
            if let index = download.chunks.indices.first {
                download.chunks[index].bytesWritten = 0
            }
            log.info("Following metadata handoff \(gid, privacy: .public) → \(next, privacy: .public)")
            privateCheckPollsRemaining = 10
            return true
        }

        // While only metainfo is moving, report an indeterminate "preparing"
        // state rather than the metainfo's own byte counts.
        if isAwaitingMetadata {
            if status.isError {
                await fail(with: Self.friendlyError(status.errorMessage))
                return false
            }
            await onSnapshot(
                DownloadSnapshot(
                    id: download.id,
                    status: .downloading,
                    bytesDownloaded: 0,
                    totalBytes: nil,
                    speedBytesPerSec: 0,
                    etaSeconds: nil,
                    phase: .preparing
                )
            )
            return true
        }

        await adoptMetadata(from: status)

        if privateCheckPollsRemaining > 0 {
            await dropTrackersIfPrivate(status: status)
        }

        if status.isError {
            await fail(with: Self.friendlyError(status.errorMessage))
            return false
        }
        if status.isRemoved {
            return false
        }

        let downloaded = status.completedLength
        if let index = download.chunks.indices.first {
            download.chunks[index].bytesWritten = downloaded
        }
        download.uploadedBytes = status.uploadLength

        // "Complete" for a torrent means the *download* finished. aria2 keeps the
        // GID active while seeding, so MacGet reports completion but leaves the
        // job running until aria2 stops it at the ratio/time limit.
        let seeding = status.isComplete || (status.totalLength > 0 && downloaded >= status.totalLength)

        var links: [LinkStat] = []
        if !options.bondingAddresses.isEmpty, !seeding {
            // Only links aria2 is actually bound to: a link that appeared since
            // launch is usable but carries none of this torrent's traffic.
            let bound = Set(options.bondingAddresses)
            let usable = await NetworkLinkMonitor.shared.usableLinks()
                .filter { $0.addresses.contains(where: bound.contains) }
            links = await TorrentLinkAttributor.shared.linkStats(
                for: download.id, speed: Double(status.downloadSpeed), links: usable)
        }

        let portStatus = await daemon.portStatus
        await onSnapshot(
            DownloadSnapshot(
                id: download.id,
                status: seeding ? .completed : .downloading,
                bytesDownloaded: downloaded,
                totalBytes: status.totalLength > 0 ? status.totalLength : nil,
                speedBytesPerSec: Double(status.downloadSpeed),
                etaSeconds: Self.eta(total: status.totalLength, done: downloaded, speed: status.downloadSpeed),
                uploadSpeedBytesPerSec: Double(status.uploadSpeed),
                uploadedBytes: status.uploadLength,
                seeders: status.numSeeders,
                peers: status.connections,
                isSeeding: seeding,
                torrentPortStatus: portStatus,
                links: links
            )
        )

        if seeding, download.status != .completed {
            download.status = .completed
            download.completedAt = Date()
            if download.totalBytes == nil, status.totalLength > 0 {
                download.totalBytes = status.totalLength
            }
            await onStateChange(download)
            // Keep polling: uploads continue until aria2 hits the seed limit, and
            // the row should keep showing the ratio climb.
        }
        return true
    }

    /// Copy torrent metadata onto the model the first time aria2 reports it, and
    /// **publish** the result.
    ///
    /// Publishing is the whole point: snapshots carry live progress, but the
    /// torrent's real name and file list are persisted model state. Without an
    /// `onStateChange` here the row keeps its provisional name forever and the
    /// file-selection sheet never populates.
    private func adoptMetadata(from status: Aria2Status) async {
        var changed = false

        if let hash = status.infoHash, download.torrentInfoHash != hash {
            download.torrentInfoHash = hash
            changed = true
        }
        if let name = status.name, !name.isEmpty, !download.userSpecifiedFilename {
            let sanitized = FilenameResolver.sanitize(name)
            if download.filename != sanitized {
                download.filename = sanitized
                changed = true
            }
        }
        if download.totalBytes != status.totalLength, status.totalLength > 0 {
            download.totalBytes = status.totalLength
            changed = true
        }
        if download.torrentFiles == nil, !status.files.isEmpty {
            download.torrentFiles = status.files.map {
                TorrentFileEntry(index: $0.index, path: $0.path, length: $0.length, selected: $0.selected)
            }
            changed = true
        }

        if changed {
            await onStateChange(download)
        }
    }

    /// A magnet's trackers were injected before its `private` flag was knowable.
    /// Once metadata lands, strip them if the torrent turns out to be private.
    ///
    /// Best-effort throughout: a failure here leaves a private torrent announcing
    /// to public trackers, which is bad, but tearing the download down over it
    /// would be worse and fixes nothing.
    private func dropTrackersIfPrivate(status: Aria2Status) async {
        privateCheckPollsRemaining -= 1
        guard options.addPublicTrackers,
              let client,
              let gid,
              let infoHash = status.infoHash ?? download.torrentInfoHash
        else { return }

        let url = TorrentTrackers.metainfoURL(infoHash: infoHash, in: download.destinationFolder)
        guard let data = try? Data(contentsOf: url) else { return }   // not written yet; retry next poll

        privateCheckPollsRemaining = 0
        guard TorrentMetainfo.isPrivate(data) else { return }

        do {
            // An empty value clears the injected list without touching the
            // torrent's own trackers.
            try await client.changeOption(gid: gid, options: ["bt-tracker": ""])
            log.info("Dropped injected trackers from private torrent \(infoHash, privacy: .public)")
        } catch {
            log.error("Could not drop trackers from private torrent: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Turn aria2's internal wording into something a user can act on.
    static func friendlyError(_ message: String?) -> Error {
        guard let message, !message.isEmpty else {
            return Aria2Error.rpc(code: -1, message: "torrent failed")
        }
        if message.contains("is already registered") {
            return Aria2Error.rpc(
                code: -1,
                message: "This torrent is already in the queue."
            )
        }
        return Aria2Error.rpc(code: -1, message: message)
    }

    static func eta(total: Int64, done: Int64, speed: Int64) -> TimeInterval? {
        // Below 1 KB/s the estimate is noise — same threshold as `SpeedMeter`.
        guard total > 0, speed > 1024, done < total else { return nil }
        return TimeInterval(total - done) / TimeInterval(speed)
    }

    // MARK: - Control

    func pause() async {
        isStopping = true
        pollTask?.cancel()
        pollTask = nil
        // The engine drops a paused job and Resume re-adds the torrent through
        // the scheduler, so take it out of aria2 entirely: a paused GID left
        // behind makes the re-add fail with "InfoHash … is already registered".
        // Data and the `.aria2` control file stay on disk; `--continue` picks
        // them up. Best-effort — MacGet's own state is the source of truth.
        await releaseFromDaemon()
        guard !download.status.isTerminal else { return }
        download.status = .paused
        await onStateChange(download)
    }

    func resume() async {
        guard download.status == .paused || download.status == .failed else { return }
        // aria2 keeps paused downloads in its queue, so unpause is enough — but
        // after a relaunch the GID is gone and we re-add instead.
        if let client, let gid, (try? await client.unpause(gid: gid)) != nil {
            isStopping = false
            download.status = .downloading
            download.error = nil
            await onStateChange(download)
            startPolling()
            return
        }
        await start()
    }

    func cancel() async {
        isStopping = true
        pollTask?.cancel()
        pollTask = nil
        if let client, let gid {
            _ = try? await client.forceRemove(gid: gid)
            try? await client.removeDownloadResult(gid: gid)
        }
        guard !download.status.isTerminal else { return }
        download.status = .cancelled
        await onStateChange(download)
    }

    /// Stop polling without changing state — used at app shutdown, where the
    /// daemon persists its own session and will resume on next launch.
    func suspendForShutdown() async {
        isStopping = true
        pollTask?.cancel()
        pollTask = nil
    }

    /// Remove this job's GID (and its stopped result) from aria2.
    private func releaseFromDaemon() async {
        guard let client, let gid else { return }
        _ = try? await client.forceRemove(gid: gid)
        try? await client.removeDownloadResult(gid: gid)
        self.gid = nil
    }

    private func fail(with error: Error) async {
        pollTask?.cancel()
        pollTask = nil
        // A retry re-adds the torrent; don't leave the old GID registered.
        await releaseFromDaemon()
        guard !download.status.isTerminal else { return }
        download.status = .failed
        download.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        log.error("Torrent \(self.download.id, privacy: .public) failed: \(self.download.error ?? "", privacy: .public)")
        await onStateChange(download)
    }
}
