import SwiftUI

/// How a torrent's listening port looks from outside, as far as the UI cares.
enum TorrentPortNote: Equatable { case open, closed, unknown }

/// The one place the Stage & Shelf views read the engine-reliability fields:
/// the waiting-to-retry state, a torrent's port status, and `bondTorrents`.
enum TrackDBridge {

    /// Non-nil means the download is parked and will retry on its own, with the
    /// engine's text: "Waiting for network…" (link down) or "Waiting to retry —
    /// no data received." (stall backoff). Both live in `error` on a paused row.
    static func waitingText(for row: DownloadRowItem) -> String? {
        guard !row.status.isTerminal, let error = row.error, error.hasPrefix("Waiting") else { return nil }
        return error
    }

    static func portNote(for row: DownloadRowItem) -> TorrentPortNote {
        guard row.kind == .torrent else { return .unknown }
        switch row.torrentPortStatus {
        case .open: return .open
        case .closedNoMapping: return .closed
        case .unknown, nil: return .unknown
        }
    }

    @MainActor
    static func bondTorrentsBinding(_ vm: SettingsViewModel) -> Binding<Bool>? {
        Binding(get: { vm.settings.bondTorrents }, set: { v in vm.edit { $0.bondTorrents = v } })
    }
}
