import SwiftUI

/// One spoken label per card or row, and its actions, so the rail and the
/// buttons inside aren't separate stops for VoiceOver.
enum AccessibilityText {
    /// "ubuntu.iso, downloading, 62 percent, 24.1 MB per second, 1 min left"
    static func label(_ row: DownloadRowItem) -> String {
        let p = RowPresentation.make(row)
        var parts = [row.filename, p.pill.label.lowercased()]
        if let pct = p.percentText, !row.status.isTerminal { parts.append("\(pct) percent") }
        if row.status == .downloading, row.speedBytesPerSec > 0 {
            parts.append(p.primaryMeta.replacingOccurrences(of: "/s", with: " per second"))
        }
        if !p.secondaryMeta.isEmpty { parts.append(p.secondaryMeta) }
        parts += p.notes
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    static func actions(_ row: DownloadRowItem, _ actions: DownloadActions) -> some View {
        if row.status == .downloading || row.status == .queued {
            Button("Pause") { actions.pause(row.id) }
        }
        if row.status == .paused || row.status == .failed {
            Button(row.status == .failed ? "Retry" : "Resume") { actions.resume(row.id) }
        }
        if row.status == .completed {
            Button("Open") { actions.open(row) }
            Button("Show in Finder") { actions.reveal(row) }
        }
        Button("Details") { actions.showDetails(row) }
        Button("Remove from List") { actions.remove(row.id, false) }
    }
}
