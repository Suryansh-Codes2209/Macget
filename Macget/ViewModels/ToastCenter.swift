import Foundation
import Observation

/// Shows one completion toast at a time for downloads that finish while the
/// window is open. Rows already finished at the first look (a relaunch with
/// history) never toast.
@MainActor
@Observable
final class ToastCenter {
    struct Toast: Equatable, Identifiable {
        let id: UUID
        let title: String
        let subtitle: String
        let fileURL: URL
    }

    private(set) var current: Toast?

    private let lifetime: Duration
    private let sleep: (Duration) async -> Void
    private var completedIDs: Set<UUID>?
    private var isHovering = false
    private var timer: Task<Void, Never>?

    init(lifetime: Duration = .seconds(6),
         sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.lifetime = lifetime
        self.sleep = sleep
    }

    func rowsChanged(_ rows: [DownloadRowItem]) {
        // An empty list is "not loaded yet", not a baseline: the window asks
        // before the engine has read the queue.
        if completedIDs == nil, rows.isEmpty { return }
        let nowDone = Set(rows.filter { $0.status == .completed }.map(\.id))
        defer { completedIDs = nowDone }
        guard let before = completedIDs else { return }
        guard let row = rows.last(where: { $0.status == .completed && !before.contains($0.id) }) else { return }
        current = Toast(id: row.id,
                        title: "\(row.filename) finished",
                        subtitle: "\(ByteFormatter.string(row.totalBytes ?? row.bytesDownloaded)) · \(row.destinationURL.deletingLastPathComponent().lastPathComponent)",
                        fileURL: row.primaryFileURL)
        startTimer()
    }

    /// Fills the toast directly, for previews and the demo data.
    func show(_ toast: Toast) {
        current = toast
        startTimer()
    }

    func dismiss() {
        timer?.cancel()
        timer = nil
        current = nil
    }

    func setHovering(_ hovering: Bool) {
        isHovering = hovering
        if !hovering, current != nil { startTimer() }
    }

    private func startTimer() {
        timer?.cancel()
        let id = current?.id
        let lifetime = self.lifetime
        let sleep = self.sleep
        timer = Task { [weak self] in
            await sleep(lifetime)
            guard !Task.isCancelled, let self, self.current?.id == id, !self.isHovering else { return }
            self.current = nil
        }
    }
}
