import Foundation
import Observation
import OSLog

/// Drives the one-time "turn on torrent support" sheet.
///
/// Torrents wait for a yes, where media extraction is simply switched on,
/// because BitTorrent *uploads* on the user's connection and opens a port.
@MainActor
@Observable
final class TorrentSetupModel {
    private(set) var isPresented = false
    private var continuation: (() -> Void)?
    private let log = Logger(subsystem: "com.macget", category: "TorrentSetup")

    func present(then action: @escaping () -> Void) {
        guard !isPresented else {
            log.info("Torrent setup already on screen — ignoring the new request.")
            return
        }
        continuation = action
        isPresented = true
    }

    func confirm() {
        guard isPresented else { return }
        let action = continuation
        cancel()
        action?()
    }

    func cancel() {
        continuation = nil
        isPresented = false
    }
}
