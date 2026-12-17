import SwiftUI
import AppKit

/// Everything a card, row or menu can do to a download, as closures built once
/// by the window. Keeps the page views free of the view model.
struct DownloadActions {
    var pause: (UUID) -> Void = { _ in }
    var resume: (UUID) -> Void = { _ in }
    var cancel: (UUID) -> Void = { _ in }
    var remove: (UUID, _ deleteFile: Bool) -> Void = { _, _ in }
    var setThreads: (UUID, Int) -> Void = { _, _ in }
    var setPriority: (UUID, DownloadPriority) -> Void = { _, _ in }
    var move: (Set<UUID>, DownloadListViewModel.QueueMove) -> Void = { _, _ in }
    var copyDiagnostics: (UUID) -> Void = { _ in }
    var chooseFiles: (DownloadRowItem) -> Void = { _ in }
    /// Select a running download and open its Details.
    var showDetails: (DownloadRowItem) -> Void = { _ in }
    /// Make a running download the expanded card.
    var select: (UUID) -> Void = { _ in }
    /// Start a queued download now (or next, when every slot is busy).
    var startNow: (DownloadRowItem) -> Void = { _ in }

    static let preview = DownloadActions()

    func open(_ row: DownloadRowItem) { NSWorkspace.shared.open(row.primaryFileURL) }
    func reveal(_ row: DownloadRowItem) { NSWorkspace.shared.activateFileViewerSelecting([row.destinationURL]) }
    func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

/// The full menu for one or more downloads: every item the old list's context
/// menu had, plus "Details…" and the connection count. Used by the hero's
/// "More" button, compact cards, the Up next deck and Library rows.
struct DownloadMenuItems: View {
    let rows: [DownloadRowItem]
    let actions: DownloadActions
    var includesDetails = true

    var body: some View {
        let ids = Set(rows.map(\.id))
        if rows.count == 1, let row = rows.first {
            if includesDetails {
                Button("Details…") { actions.showDetails(row) }
            }
            if row.isTorrent, (row.torrentFiles?.count ?? 0) > 1 {
                Button("Choose Files…") { actions.chooseFiles(row) }
            }
            if !row.status.isTerminal && row.kind == .httpFile {
                Picker("Connections", selection: Binding(get: { row.threadCount },
                                                         set: { actions.setThreads(row.id, $0) })) {
                    ForEach(1...Download.maxThreadCount, id: \.self) { Text("\($0)").tag($0) }
                }
                .disabled(!row.supportsRange)
            }
            Divider()
        }
        if rows.contains(where: { $0.status == .downloading || $0.status == .queued }) {
            Button("Pause") { rows.forEach { actions.pause($0.id) } }
        }
        let resumable = rows.filter { $0.status == .paused || $0.status == .failed }
        if !resumable.isEmpty {
            Button(resumable.allSatisfy { $0.status == .failed } ? "Retry" : "Resume") {
                resumable.forEach { actions.resume($0.id) }
            }
        }
        if rows.contains(where: { !$0.status.isTerminal }) {
            Button("Cancel") { rows.forEach { actions.cancel($0.id) } }
        }
        let adjustable = rows.filter { $0.status == .queued || $0.status == .paused }
        if !adjustable.isEmpty {
            Menu("Priority") {
                ForEach(DownloadPriority.allCases, id: \.self) { p in
                    Button {
                        adjustable.forEach { actions.setPriority($0.id, p) }
                    } label: {
                        if adjustable.count == 1, adjustable[0].priority == p {
                            Label(p.displayName, systemImage: "checkmark")
                        } else {
                            Text(p.displayName)
                        }
                    }
                }
            }
        }
        if rows.contains(where: { !$0.status.isTerminal }) {
            Divider()
            Button("Move to Top") { actions.move(ids, .top) }
            if rows.count == 1 {
                Button("Move Up") { actions.move(ids, .up) }
                Button("Move Down") { actions.move(ids, .down) }
            }
            Button("Move to Bottom") { actions.move(ids, .bottom) }
        }
        Divider()
        if rows.count == 1, let row = rows.first {
            Button("Copy URL") { actions.copy(row.url.absoluteString) }
            Button("Copy Destination Path") { actions.copy(row.destinationURL.path) }
            if row.status == .completed || row.isSeeding {
                Button(row.isTorrent ? "Open Main File" : "Open File") { actions.open(row) }
                Button(row.isTorrent ? "Show Folder in Finder" : "Show in Finder") { actions.reveal(row) }
            }
            Button("Copy Diagnostics") { actions.copyDiagnostics(row.id) }
        }
        Divider()
        Button("Remove from List") { rows.forEach { actions.remove($0.id, false) } }
        Button("Remove and Delete File", role: .destructive) { rows.forEach { actions.remove($0.id, true) } }
    }
}
