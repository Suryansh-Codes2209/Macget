import Foundation
import Observation

/// Which running downloads are held below their connection count by the host,
/// for "Needs a look".
///
/// `DownloadRowItem` doesn't carry the limit — it lives in the pull-only
/// `DownloadInspection` — so this asks the engine for each running HTTP
/// download every couple of seconds. Cheap: a handful of actor calls, and only
/// while the window is open.
@MainActor
@Observable
final class HostLimitWatcher {
    /// Only downloads whose limit isn't the user's own setting.
    private(set) var limits: [UUID: ThreadLimitReason] = [:]
    /// Downloads whose learned limit the user asked MacGet to forget.
    var forgotten: Set<UUID> = []

    static let interval: Duration = .seconds(2)

    @ObservationIgnored var inspect: (UUID) async -> DownloadInspection?
    @ObservationIgnored private let rows: () -> [DownloadRowItem]
    @ObservationIgnored private var task: Task<Void, Never>?

    init(inspect: @escaping (UUID) async -> DownloadInspection?, rows: @escaping () -> [DownloadRowItem]) {
        self.inspect = inspect
        self.rows = rows
    }

    convenience init(engine: DownloadEngine, list: DownloadListViewModel) {
        self.init(inspect: { await engine.inspection(for: $0) }, rows: { [weak list] in list?.allRows ?? [] })
    }

    /// Idempotent.
    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func poll() async {
        var next: [UUID: ThreadLimitReason] = [:]
        for row in rows() where row.status == .downloading && row.kind == .httpFile {
            if let i = await inspect(row.id), i.isLive, i.limitedBy != .userSetting {
                next[row.id] = i.limitedBy
            }
        }
        if next != limits { limits = next }
        forgotten.formIntersection(next.keys)
    }
}
