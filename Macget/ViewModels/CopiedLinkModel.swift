import Foundation
import Observation
import AppKit

/// The "You copied a link" card on the empty Downloads page.
///
/// Reads the pasteboard only while that card can be seen, and only offers a
/// link — it never adds one by itself. (Settings ▸ General's clipboard
/// watching, which does add automatically, is separate and off by default.)
@MainActor
@Observable
final class CopiedLinkModel {
    private(set) var url: URL?
    @ObservationIgnored private var lastChangeCount = -1
    @ObservationIgnored private var dismissed: URL?

    /// The file name a person would recognise: the URL's last path component,
    /// or the host for a bare page or magnet.
    var displayName: String? {
        guard let url else { return nil }
        if url.scheme?.lowercased() == "magnet" { return "Torrent (magnet link)" }
        let last = url.lastPathComponent
        return last.isEmpty || last == "/" ? (url.host ?? url.absoluteString) : last
    }

    /// Re-read the pasteboard if it changed. Links already in the list don't count.
    func refresh(known: Set<URL>) {
        let pasteboard = NSPasteboard.general
        if pasteboard.changeCount != lastChangeCount {
            lastChangeCount = pasteboard.changeCount
            let text = pasteboard.string(forType: .string) ?? ""
            url = URLValidation.parseAcceptableDownloadURL(text)
        }
        if let current = url, known.contains(current) || current == dismissed { url = nil }
    }

    func dismiss() {
        dismissed = url
        url = nil
    }

    #if DEBUG
    func loadDemo(_ url: URL) {
        self.url = url
        lastChangeCount = NSPasteboard.general.changeCount
    }
    #endif
}
