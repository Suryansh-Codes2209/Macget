#if DEBUG
import SwiftUI

/// A throwaway engine and models for previews; nothing here touches the real
/// queue (the store lives in a temporary file and is never bootstrapped).
@MainActor
enum PreviewHost {
    static let engine = DownloadEngine(
        store: DownloadStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("macget-preview.json")),
        settings: AppSettings())
    static let list = DownloadListViewModel(engine: engine)
    static let inspector = InspectorModel(engine: engine, list: list)

    static func downloads(_ set: PreviewFixtures.Sample = .main) -> some View {
        let rows = PreviewFixtures.all(set)
        return DownloadsPage(layout: DownloadsLayout.make(items: rows), allRows: rows, inspector: inspector,
                             actions: .preview, selectedID: nil, detailsExpanded: .constant(false),
                             connectionsExpanded: .constant(false), canStartNow: true,
                             copiedLink: CopiedLinkModel(), isDropTargeted: false,
                             showFinished: {}, showNeedsALook: {}, browseBooks: {}, addCopiedLink: { _ in })
            .frame(width: 1072, height: 760)
            .background(Color(hex: ThemePalette.paperInk.day.paper2))
    }

    static func needsALook() -> some View {
        let rows = PreviewFixtures.all(.states)
        let layout = DownloadsLayout.make(items: rows, hostLimits: [PreviewFixtures.limitedID: .learnedHostCap])
        return NeedsLookPage(items: layout.needsALook, forgotten: [], perform: { _, _ in })
            .frame(width: 900, height: 760)
    }

    static func finished() -> some View {
        FinishedPage(finished: DownloadsLayout.make(items: PreviewFixtures.all()).finished, actions: .preview,
                     filters: .constant([]), search: .constant(""), clearList: {})
            .frame(width: 1072, height: 760)
    }
}

#Preview("Downloads") { PreviewHost.downloads().themedRoot() }
#Preview("Downloads, empty") { PreviewHost.downloads(.empty).themedRoot() }
#Preview("Needs a look") { PreviewHost.needsALook().themedRoot() }
#Preview("Finished") { PreviewHost.finished().themedRoot() }
#endif
