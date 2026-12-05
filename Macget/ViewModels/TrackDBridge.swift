import SwiftUI

/// How a torrent's listening port looks from outside, as far as the UI cares.
enum TorrentPortNote: Equatable { case open, closed, unknown }

/// The one place the UI touches Track D's engine-reliability fields: the
/// waiting-to-retry state, a torrent's port status, and `bondTorrents`.
///
/// Track D (`fix/engine-reliability`) may not be merged when this branch is,
/// so the typed reads sit behind `MACGET_TRACK_D` and everything else falls
/// back to what the current engine already reports. Nothing outside this file
/// branches on the flag.
enum TrackDBridge {

    /// Non-nil means the download is waiting to retry, with the engine's text.
    static func waitingText(for row: DownloadRowItem) -> String? {
        #if MACGET_TRACK_D
        // TODO(track-D): enable after fix/engine-reliability merges; check the field names against Models/ and DownloadSnapshot
        // if let text = row.waitingReason, !row.status.isTerminal { return text }
        #endif
        // Today the engine pauses a download when the network drops and writes
        // "Waiting for network…" into `error`.
        guard !row.status.isTerminal, let error = row.error, error.hasPrefix("Waiting") else { return nil }
        return error
    }

    static func portNote(for row: DownloadRowItem) -> TorrentPortNote {
        #if MACGET_TRACK_D
        // TODO(track-D): enable after fix/engine-reliability merges; check the field names against Models/ and DownloadSnapshot
        // switch row.portStatus {
        // case .open: return .open
        // case .closedNoMapping: return .closed
        // default: return .unknown
        // }
        #endif
        return .unknown
    }

    @MainActor
    static func bondTorrentsBinding(_ vm: SettingsViewModel) -> Binding<Bool>? {
        #if MACGET_TRACK_D
        // TODO(track-D): enable after fix/engine-reliability merges; check the field names against Models/ and DownloadSnapshot
        // return Binding(get: { vm.settings.bondTorrents }, set: { v in vm.edit { $0.bondTorrents = v } })
        #endif
        return nil
    }
}
