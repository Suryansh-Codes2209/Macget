import Foundation
import OSLog

/// Runs one `kind == .media` download, for `DownloadEngine`.
///
/// yt-dlp finds the streams, a `RustDownloadJob` per stream downloads them into
/// a work folder, and yt-dlp joins them there (with subtitles, cover and so on).
/// Streams the Rust engine can't take, such as those in fragments, yt-dlp
/// downloads itself, and so it does if they fail twice.
///
/// The record of each stream is in `Download.mediaParts`. The work folder stays
/// while the video is paused or failed, so that it can carry on. Addresses
/// expire, so every run asks yt-dlp again.
actor MediaExtractionJob {
    private(set) var download: Download
    private var tools: MediaTools
    private let updater: YtDlpUpdater?
    private var runner: YtDlpRunner?
    /// Pause, cancel or shutdown asked for the stop and reports the state itself.
    private var stopRequested = false
    /// Subtitle/metadata/thumbnail extras applied to the yt-dlp run.
    private let options: MediaDownloadOptions
    /// When on, the finished file is filed into a type-based subfolder (Movies/Music).
    private let autoSortByType: Bool
    private var task: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    /// The stream being downloaded, and its place in `mediaParts`.
    private var part: (job: RustDownloadJob, index: Int)?
    /// Expected sizes, for the streams whose server hasn't said yet.
    private var partSizes: [Int64?] = []
    private var lastSpeed: Double = 0
    private var lastEta: Double?
    /// Coarse phase surfaced to the UI. Starts in `.preparing` (covers the Deno
    /// fetch + signature solving), flips to `.downloading` on the first progress
    /// line, and to `.merging` when yt-dlp starts post-processing.
    private var currentPhase: MediaPhase = .preparing
    private let log = Logger(subsystem: "com.macget", category: "MediaExtraction")

    struct PartEvents: Sendable {
        let onStateChange: @Sendable (Download) async -> Void
        let onSnapshot: @Sendable (DownloadSnapshot) async -> Void
    }
    typealias MakePart = @Sendable (Download, PartEvents) async -> RustDownloadJob?
    private let makePart: MakePart
    let onStateChange: @Sendable (Download) async -> Void
    let onSnapshot: @Sendable (DownloadSnapshot) async -> Void
    private let onStalled: (@Sendable () async -> Void)?

    init(
        download: Download,
        tools: MediaTools,
        updater: YtDlpUpdater? = nil,
        options: MediaDownloadOptions = .none,
        autoSortByType: Bool = false,
        makePart: @escaping MakePart,
        onStateChange: @escaping @Sendable (Download) async -> Void,
        onSnapshot: @escaping @Sendable (DownloadSnapshot) async -> Void,
        onStalled: (@Sendable () async -> Void)? = nil
    ) {
        self.download = download
        self.tools = tools
        self.options = options
        self.autoSortByType = autoSortByType
        self.updater = updater
        self.onStateChange = onStateChange
        self.onSnapshot = onSnapshot
        self.makePart = makePart
        self.onStalled = onStalled
    }

    /// Hidden, next to where the video will be.
    static func workFolder(of download: Download) -> URL {
        download.destinationFolder.appendingPathComponent(".macget-media-\(download.id.uuidString)", isDirectory: true)
    }

    var currentDownload: Download { download }

    // MARK: - Lifecycle

    func start() {
        guard task == nil, !download.status.isTerminal else { return }
        task = Task { [weak self] in
            await self?.run()
        }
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
        dropParts()
        await onStateChange(download)
    }

    /// App-shutdown: stop the process, mark paused, leave state for next launch.
    func suspend() async {
        if download.status == .downloading { download.status = .paused }
        await stop()
        await onStateChange(download)
    }

    /// Connection bonding was switched on or off, or its links changed.
    func updateBonding(_ settings: BondingSettings) async {
        await part?.job.updateBonding(settings)
    }

    /// The record to save while running (see `RustDownloadJob.flushedRecord`).
    func flushedRecord() async -> Download? {
        guard let (job, index) = part, let parts = download.mediaParts,
              let record = await job.flushedRecord(newerThan: parts[index].bytesDownloaded),
              part?.job === job, !stopRequested else { return nil }
        download.mediaParts?[index] = record
        return download
    }

    private func stop() async {
        stopRequested = true
        publishTask?.cancel()
        publishTask = nil
        if let (job, index) = part {
            await job.pause()
            download.mediaParts?[index] = await job.download
            countProgress()
        }
        task?.cancel()
        await runner?.cancel()
        task = nil
        if download.mediaParts == nil { removeWorkFolder() }
    }

    // MARK: - Core

    private var pageURL: URL { download.pageURL ?? download.url }
    private var selector: String { download.formatSelector ?? Self.defaultSelector }

    private func run() async {
        download.status = .downloading
        download.error = nil
        download.supportsRange = false
        // One synthetic chunk carries bytesWritten so `bytesDownloaded` works.
        if download.chunks.isEmpty {
            download.chunks = [Chunk(startByte: 0, endByte: -1)]
        }
        await onStateChange(download)
        startPublishLoop()

        tools = await YtDlp.withRuntime(tools, for: pageURL)
        guard !stopRequested else { return }

        do {
            let workFolder = Self.workFolder(of: download)
            let producedURL = try await YtDlp.run(tools, updater: updater) { try await fetch(with: $0, in: workFolder) }
            // It finished in the same instant.
            guard !stopRequested else { return }
            let targetFolder = categorizedDestinationFolder(for: producedURL.lastPathComponent)
            let finalURL = FilenameResolver.uniqueURL(
                in: targetFolder,
                preferredName: producedURL.lastPathComponent
            )
            try FileManager.default.moveItem(at: producedURL, to: finalURL)
            dropParts()
            download.destinationFolder = targetFolder
            await finish(finalURL: finalURL)
        } catch is Parked {
            // Reported already.
        } catch {
            // Pause, cancel and shutdown report the state themselves, and
            // stopping yt-dlp makes it fail; that isn't the download's failure.
            guard !stopRequested else { return }
            if download.mediaParts == nil { removeWorkFolder() }
            await fail(with: error)
        }
    }

    /// Waiting for the network or the user, with its data kept.
    private struct Parked: Error {}

    /// The finished video, still in the work folder.
    private func fetch(with tools: MediaTools, in folder: URL) async throws -> URL {
        let runner = YtDlpRunner(tools: tools)
        self.runner = runner
        currentPhase = .preparing
        // Joining takes ffmpeg.
        for _ in 0..<(tools.ffmpegDir == nil ? 0 : 2) {
            log.info("Looking up video, selector=\(self.selector, privacy: .public)")
            let plan = try await runner.resolve(
                pageURL: pageURL, formatSelector: selector, destinationFolder: folder, headers: download.requestHeaders)
            guard !stopRequested else { throw CancellationError() }
            guard let streams = plan.streams else { break }
            // Refused, most likely because an address expired: ask for new ones.
            guard try await transfer(streams, in: folder) else { continue }
            currentPhase = .merging
            return try await runner.download(
                .downloaded(plan, streams), pageURL: pageURL, formatSelector: selector, destinationFolder: folder,
                headers: download.requestHeaders, options: options, onProgress: { _ in }, onPhase: { _ in })
        }

        // yt-dlp does it all. It would silently skip a file that is there
        // already, emitting no progress, so the folder must be empty.
        log.info("yt-dlp downloads this video itself")
        dropParts()
        return try await runner.download(
            .page(pageURL), pageURL: pageURL, formatSelector: selector, destinationFolder: folder,
            headers: download.requestHeaders, options: options,
            onProgress: { [weak self] update in
                await self?.applyProgress(update)
            },
            onPhase: { [weak self] phase in
                await self?.setPhase(phase)
            }
        )
    }

    // MARK: - Streams

    /// Downloads what is missing, one stream after the other. False if a
    /// server refused or the transfer broke.
    private func transfer(_ streams: [MediaPlan.Stream], in folder: URL) async throws -> Bool {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let known = download.mediaParts ?? []
        let parts = streams.map { stream in
            var part = known.first { $0.filename == stream.filename }
                ?? Download(url: stream.url, destinationFolder: folder, filename: stream.filename,
                            threadCount: download.threadCount, userSpecifiedFilename: true)
            if part.status == .completed, DownloadFiles.fileSize(at: folder.appendingPathComponent(stream.filename)) != part.totalBytes {
                part = Download(url: stream.url, destinationFolder: folder, filename: stream.filename,
                                threadCount: download.threadCount, userSpecifiedFilename: true)
            }
            part.url = stream.url
            part.destinationFolder = folder
            part.requestHeaders = stream.headers
            if part.status != .completed { part.status = .queued }
            part.error = nil
            return part
        }
        for old in known where !parts.contains(where: { $0.id == old.id }) {
            try? FileManager.default.removeItem(at: old.partialFileURL)
        }
        download.mediaParts = parts
        partSizes = streams.map(\.size)
        countProgress()

        for (index, stream) in streams.enumerated() where parts[index].status != .completed {
            // Asked too early, the server refuses.
            if let time = stream.availableAt, time.timeIntervalSinceNow > 0 {
                try await Task.sleep(for: .seconds(min(60, time.timeIntervalSinceNow)))
            }
            let end = try await runPart(index)
            switch end.status {
            case .completed:
                await onStateChange(download)
            case .paused:
                await park(end.error)
                throw Parked()
            default:
                log.warning("Stream \(stream.formatID, privacy: .public) failed: \(end.error ?? "", privacy: .public)")
                // Neither new addresses nor yt-dlp make room.
                if let total = end.totalBytes { try DownloadFiles.checkDiskSpace(end, total: total) }
                return false
            }
        }
        return true
    }

    /// Runs one stream until it stops, and returns its record.
    private func runPart(_ index: Int) async throws -> Download {
        guard let record = download.mediaParts?[index] else { throw CancellationError() }
        // All there but not recorded as finished: the job takes the file as it is.
        if record.chunks.isEmpty || !record.chunks.allSatisfy(\.isComplete) {
            try? FileManager.default.removeItem(at: record.destinationURL)
        }
        let (states, continuation) = AsyncStream.makeStream(of: Download.self)
        let job = await makePart(record, PartEvents(
            onStateChange: { continuation.yield($0) },
            onSnapshot: { [weak self] in await self?.applyPart($0, index: index) }))
        guard let job, !stopRequested else { throw CancellationError() }
        part = (job, index)
        currentPhase = .downloading
        await job.start()
        for await state in states {
            guard !stopRequested else { break }
            download.mediaParts?[index] = state
            countProgress()
            if state.status.isTerminal || state.status == .paused {
                part = nil
                lastSpeed = 0
                return state
            }
        }
        // `stop` takes the record.
        throw CancellationError()
    }

    private func applyPart(_ snapshot: DownloadSnapshot, index: Int) {
        guard part?.index == index, !stopRequested else { return }
        lastSpeed = snapshot.speedBytesPerSec
        countProgress(live: (index, snapshot))
        lastEta = download.totalBytes.flatMap {
            lastSpeed > 1024 ? Double(max(0, $0 - download.bytesDownloaded)) / lastSpeed : nil
        }
    }

    /// The video's own figures: the sum over its streams.
    private func countProgress(live: (index: Int, snapshot: DownloadSnapshot)? = nil) {
        guard let parts = download.mediaParts else { return }
        var bytes: Int64 = 0
        var total: Int64? = 0
        for (index, part) in parts.enumerated() {
            let snapshot = live?.index == index ? live?.snapshot : nil
            bytes += snapshot?.bytesDownloaded ?? part.bytesDownloaded
            let size = snapshot?.totalBytes ?? part.totalBytes ?? (partSizes.indices.contains(index) ? partSizes[index] : nil)
            total = total.flatMap { sum in size.map { sum + $0 } }
        }
        download.totalBytes = total
        download.chunks = [Chunk(id: download.chunks.first?.id ?? UUID(), startByte: 0, endByte: -1, bytesWritten: bytes)]
    }

    private func park(_ message: String?) async {
        publishTask?.cancel()
        publishTask = nil
        download.status = .paused
        download.error = message
        if message == RustDownloadJob.waitingToRetry { await onStalled?() }
        await publishSnapshot()
        await onStateChange(download)
    }

    /// Forgets the streams and everything in the work folder.
    private func dropParts() {
        download.mediaParts = nil
        removeWorkFolder()
    }

    private func removeWorkFolder() {
        try? FileManager.default.removeItem(at: Self.workFolder(of: download))
    }

    /// Type-based subfolder for the finished media file when auto-sort is on, else
    /// the destination root. Falls back to root if the subfolder can't be created.
    private func categorizedDestinationFolder(for filename: String) -> URL {
        guard autoSortByType, let sub = CategoryFolder.subfolder(for: filename) else {
            return download.destinationFolder
        }
        let folder = download.destinationFolder.appendingPathComponent(sub, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        } catch {
            log.warning("Auto-sort: couldn't create \(sub, privacy: .public), using root.")
            return download.destinationFolder
        }
    }

    /// yt-dlp's `bestvideo+bestaudio` muxed, falling back to a progressive stream.
    static let defaultSelector = "bestvideo*+bestaudio/best"

    private func applyProgress(_ update: YtDlpRunner.ProgressUpdate) async {
        currentPhase = .downloading
        download.totalBytes = update.total
        if let i = download.chunks.indices.first {
            download.chunks[i].bytesWritten = update.downloaded
        }
        lastSpeed = update.speed ?? 0
        lastEta = update.eta
    }

    private func setPhase(_ phase: MediaPhase) {
        currentPhase = phase
    }

    private func startPublishLoop() {
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { break }
                await self?.publishSnapshot()
            }
        }
    }

    private func publishSnapshot() async {
        let snap = DownloadSnapshot(
            id: download.id,
            status: download.status,
            bytesDownloaded: download.bytesDownloaded,
            totalBytes: download.totalBytes,
            speedBytesPerSec: lastSpeed,
            etaSeconds: lastEta,
            phase: currentPhase
        )
        await onSnapshot(snap)
    }

    private func finish(finalURL: URL) async {
        log.info("Media download finished: \(finalURL.lastPathComponent, privacy: .public)")
        publishTask?.cancel()
        publishTask = nil
        download.filename = finalURL.lastPathComponent
        if let size = (try? FileManager.default.attributesOfItem(atPath: finalURL.path))?[.size] as? Int64 {
            download.totalBytes = size
            if let i = download.chunks.indices.first { download.chunks[i].bytesWritten = size }
        }
        download.status = .completed
        download.completedAt = Date()
        download.error = nil
        await publishSnapshot()
        await onStateChange(download)
    }

    private func fail(with error: Error) async {
        log.error("Media extraction \(self.download.id) failed: \(error.localizedDescription)")
        publishTask?.cancel()
        publishTask = nil
        download.status = .failed
        download.error = error.localizedDescription
        await publishSnapshot()
        await onStateChange(download)
    }
}
