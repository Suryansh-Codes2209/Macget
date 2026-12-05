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

    static func stage(active: Int, width: CGFloat = 1132) -> some View {
        var rows = PreviewFixtures.active()
        while rows.count < active {
            rows.append(PreviewFixtures.row("extra-\(rows.count).zip", host: "example.com", status: .downloading,
                                            total: 500_000_000, fraction: 0.3, speed: 2_000_000, created: Date()))
        }
        let items = Array(rows.prefix(active)) + PreviewFixtures.queued()
        let layout = StageShelfLayout.make(items: active == 0 ? [] : items, lenses: [], search: "", pinnedHeroID: nil,
                                           showAllActive: false, now: Date(), calendar: .current)
        return StageView(layout: layout, allRows: items, inspector: inspector, actions: .preview, width: width,
                         heroExpanded: .constant(false), deckExpanded: .constant(false), showAllActive: .constant(false))
            .padding(24)
            .frame(width: width + 48)
    }
}

extension PreviewHost {
    static func library(lenses: Set<LibraryLens>) -> some View {
        let items = PreviewFixtures.all()
        let layout = StageShelfLayout.make(items: items, lenses: lenses, search: "", pinnedHeroID: nil,
                                           showAllActive: false, now: Date(), calendar: .current)
        return LibraryView(layout: layout, actions: .preview, lenses: .constant(lenses), search: .constant(""),
                           selection: .constant([]))
            .padding(24)
            .frame(width: 1180)
    }
}

#Preview("Library") { PreviewHost.library(lenses: []).themedRoot() }
#Preview("Library, Video + Archives") { PreviewHost.library(lenses: [.video, .archives]).themedRoot() }
#Preview("Library, nothing matches") { PreviewHost.library(lenses: [.other]).themedRoot() }

#Preview("Stage, one active") { PreviewHost.stage(active: 1).themedRoot() }
#Preview("Stage, three active") { PreviewHost.stage(active: 3).themedRoot() }
#Preview("Stage, seven active") { PreviewHost.stage(active: 7).themedRoot() }
#Preview("Stage, empty") { PreviewHost.stage(active: 0).themedRoot() }
#endif
