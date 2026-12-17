import Foundation
import Observation

/// Drives the inspector panel: samples throughput into rolling windows and pulls
/// per-piece state for whichever download is selected.
///
/// Pull rather than push. `DownloadSnapshot` is broadcast for every active
/// download several times a second, and a segment array can be
/// `ChunkPlanner.maxPieces` entries — putting it on that channel would ship a
/// few hundred structs per tick for downloads nobody is looking at. Here exactly
/// one download is inspected at a time, and only while the panel is open.
@MainActor
@Observable
final class InspectorModel {
    /// Per-piece state for the selected download, or nil when nothing is
    /// selected / the engine no longer knows about it.
    private(set) var inspection: DownloadInspection?

    /// Throughput of the selected download.
    private(set) var selectedSeries = SpeedSeries(capacity: SpeedSeries.minuteCapacity)

    /// Combined throughput of everything active — what the panel shows when
    /// there's no selection.
    private(set) var totalSeries = SpeedSeries()

    /// Connection count for the selected download, sampled on the same tick as
    /// `selectedSeries` so the two can be read against one time base. This is
    /// what makes the ramp visible: whether the download actually opened the
    /// connections it was allowed, and how quickly.
    private(set) var workerSeries = SpeedSeries()

    /// Per-link throughput for the selected download, keyed by link ID, sampled
    /// on the same tick as `selectedSeries`.
    private(set) var linkSeries: [String: SpeedSeries] = [:]

    /// The selected download's current links, in display order.
    var linkOrder: [LinkStat] { targetRow?.links ?? [] }

    /// Every known series gets a sample each tick (zero when the link carried
    /// nothing), so stacked areas stay aligned on one time base.
    nonisolated static func appendLinkSamples(_ links: [LinkStat], to series: [String: SpeedSeries]) -> [String: SpeedSeries] {
        var out = series
        let now = Date()
        let speeds = Dictionary(links.map { ($0.linkID, $0.speedBytesPerSec) }, uniquingKeysWith: +)
        // A link that joins mid-download starts with zeros back to the longest
        // series, so every band shares one x-axis (capacity bounds the padding).
        let longest = out.values.map { $0.samples.count }.max() ?? 0
        for id in Set(out.keys).union(speeds.keys) {
            var s = out[id] ?? {
                var fresh = SpeedSeries()
                for _ in 0..<longest { fresh.append(0, at: now) }
                return fresh
            }()
            s.append(speeds[id] ?? 0, at: now)
            out[id] = s
        }
        return out
    }

    /// Whether the panel is on screen. Polling only runs while it is.
    var isPresented = false {
        didSet {
            guard isPresented != oldValue else { return }
            isPresented ? start() : stop()
        }
    }

    /// Matches the coordinator's publish loop, so the chart advances in step with
    /// the numbers in the list rather than beating against them.
    static let sampleInterval: Duration = .milliseconds(250)

    private let engine: DownloadEngine
    private let list: DownloadListViewModel
    #if DEBUG
    /// Sample pieces for `-MacgetDemoData YES`.
    var demoInspection: ((UUID) -> DownloadInspection?)?
    /// A minute of sample speed, so the demo's chart isn't empty. Kept across
    /// the first `setTarget`.
    func seedDemoHistory(_ values: [Double]) {
        demoHistory = values
        selectedSeries.reset()
        values.forEach { selectedSeries.append($0) }
    }
    private var demoHistory: [Double] = []
    #endif
    private var targetID: UUID?
    private var pollTask: Task<Void, Never>?

    init(engine: DownloadEngine, list: DownloadListViewModel) {
        self.engine = engine
        self.list = list
    }

    /// Point the panel at a download. Switching targets clears the per-download
    /// window — carrying the previous file's curve over would misattribute it.
    func setTarget(_ id: UUID?) {
        guard id != targetID else { return }
        targetID = id
        selectedSeries.reset()
        #if DEBUG
        demoHistory.forEach { selectedSeries.append($0) }
        #endif
        workerSeries.reset()
        linkSeries = [:]
        inspection = nil
        if isPresented { Task { await tick() } }
    }

    var hasTarget: Bool { targetID != nil }

    /// The selected download's row, for the header and stats.
    ///
    /// Reads `allRows`: the legacy search and filters narrow `rows`, and a
    /// search in the Library must never blank the hero's detail.
    var targetRow: DownloadRowItem? {
        guard let targetID else { return nil }
        return list.allRows.first { $0.id == targetID }
    }

    /// The download currently inspected, if any.
    var currentTarget: UUID? { targetID }

    /// Active downloads, newest speed first — the panel's no-selection list.
    var activeRows: [DownloadRowItem] {
        list.allRows
            .filter { $0.status == .downloading }
            .sorted { $0.speedBytesPerSec > $1.speedBytesPerSec }
    }

    private func start() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                // Held only for the duration of a tick, and the loop ends if the
                // model goes away — otherwise a dead panel would sleep forever.
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(for: Self.sampleInterval)
            }
        }
    }

    private func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func tick() async {
        totalSeries.append(list.totalSpeed)

        guard let targetID else {
            inspection = nil
            return
        }
        selectedSeries.append(targetRow?.speedBytesPerSec ?? 0)
        if let links = targetRow?.links, !links.isEmpty {
            linkSeries = Self.appendLinkSamples(links, to: linkSeries)
        }
        #if DEBUG
        let snapshot: DownloadInspection?
        if let demo = demoInspection?(targetID) { snapshot = demo } else { snapshot = await engine.inspection(for: targetID) }
        #else
        let snapshot = await engine.inspection(for: targetID)
        #endif
        workerSeries.append(Double(snapshot?.activeWorkers ?? 0))
        inspection = snapshot
    }
}
