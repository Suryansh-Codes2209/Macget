import SwiftUI

/// Which non-hero download's detail popover is open. While one is, the
/// inspector follows it; closing it hands the inspector back to the hero.
@MainActor
@Observable
final class DetailPresenter {
    var rowID: UUID?
    let inspector: InspectorModel
    init(inspector: InspectorModel) { self.inspector = inspector }
}

/// The same sections as the expanded hero, in one column, for a compact card,
/// a queued item or a Library row ("Details…" in its menu).
struct DetailPopover: View {
    @Environment(\.theme) private var theme
    let row: DownloadRowItem
    let inspector: InspectorModel
    var chooseFiles: (DownloadRowItem) -> Void = { _ in }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    FileGlyph(row: row, size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.filename).font(Theme.Typeface.compactName).foregroundStyle(theme.text)
                            .lineLimit(1).truncationMode(.middle)
                        Text(row.url.host ?? "").font(Theme.Typeface.meta).foregroundStyle(theme.muted)
                    }
                    Spacer(minLength: 8)
                    StatusPill(state: RowPresentation.make(row).pill)
                }
                DetailSections(model: inspector, row: row, columns: 1, chooseFiles: chooseFiles)
            }
            .padding(18)
        }
        .frame(width: 380)
        .frame(maxHeight: 540)
        .background(theme.cardGradient)
    }
}

/// Attaches the detail popover to a card or row.
struct DetailPopoverAnchor: ViewModifier {
    @Environment(DetailPresenter.self) private var presenter: DetailPresenter?
    let row: DownloadRowItem
    var chooseFiles: (DownloadRowItem) -> Void = { _ in }

    func body(content: Content) -> some View {
        if let presenter {
            content.popover(isPresented: Binding(
                get: { presenter.rowID == row.id },
                set: { if !$0, presenter.rowID == row.id { presenter.rowID = nil } }
            ), arrowEdge: .trailing) {
                DetailPopover(row: row, inspector: presenter.inspector, chooseFiles: chooseFiles)
                    .themedRoot()
            }
        } else {
            content
        }
    }
}

extension View {
    func detailPopover(for row: DownloadRowItem, chooseFiles: @escaping (DownloadRowItem) -> Void = { _ in }) -> some View {
        modifier(DetailPopoverAnchor(row: row, chooseFiles: chooseFiles))
    }
}
