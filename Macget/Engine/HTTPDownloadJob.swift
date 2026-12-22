import Foundation

/// One running HTTP(S) download, as `DownloadEngine` sees it.
///
/// `DownloadCoordinator` (the Swift engine) and `RustDownloadJob` (the Rust
/// engine in `engine/`) run behind the same queue, persistence and UI without
/// `DownloadEngine` knowing which one it is talking to; `EngineRouter` picks.
///
/// A job reports back through the callbacks it was constructed with
/// (`onStateChange`, `onSnapshot`, `onAuthRequired`, `onStalled`); these
/// methods are the engine's way in.
protocol HTTPDownloadJob: Actor {
    /// Begin (or resume from persisted pieces) the download.
    func start() async
    /// Stop transferring and keep the partial file, status `paused`.
    func pause() async
    /// Stop and delete the partial file, status `cancelled`.
    func cancelAndDiscard() async
    /// Stop for app shutdown: keep the partial and persisted pieces. A running
    /// download is recorded as `paused`; launch re-queues it if
    /// `resumeOnLaunch` is on.
    func suspend() async
    /// Connection bonding was switched on or off, or its links changed.
    func updateBonding(_ settings: BondingSettings) async
    /// Live-adjust the worker count (already clamped to `1...Download.maxThreadCount`).
    func adjustThreadCount(_ target: Int) async
    /// Plain-text report for "Copy diagnostics".
    func diagnosticsReport() async -> String
    /// Live per-piece state for the inspector's segment map.
    func inspectionSnapshot() async -> DownloadInspection
    /// The download as it stands now, for saving progress while it runs.
    func currentRecord() async -> Download
    /// Which engine is running this download, and how it has gone so far.
    func engineRun() async -> EngineRun
}

/// Copy shared by every `HTTPDownloadJob`, so the engine can recognise a
/// download a job parked without naming the job's type.
enum HTTPDownloadJobMessages {
    /// Set as `Download.error` when a job parks a download after repeated
    /// stalls; `DownloadEngine` retries such downloads on a backoff.
    static let waitingToRetry = "Waiting to retry — no data received."
}
