import SwiftUI
import UniformTypeIdentifiers

/// Another running download, kept small: tile, name, bar, "9.3 MB/s · about
/// 2 min left", the percentage and Pause. Click it to make it the open card.
struct ActiveRow: View {
    @Environment(\.theme) private var theme
    let row: DownloadRowItem
    let actions: DownloadActions

    var body: some View {
        let f = DownloadFigures.make(row)
        HStack(spacing: 14) {
            FileGlyph(row: row, size: 40)
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.filename)
                        .font(Theme.Typeface.rowName)
                        .foregroundStyle(theme.fg)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(f.rowMeta)
                        .font(Theme.Typeface.metaDigits)
                        .foregroundStyle(theme.fg2)
                        .lineLimit(1)
                        .fixedSize()
                }
                ProgressBar(fraction: f.fraction, indeterminate: f.isIndeterminate)
            }
            Text(f.percent ?? "")
                .font(Theme.Typeface.percent)
                .foregroundStyle(theme.fg)
                .frame(width: 44, alignment: .trailing)
            Button { actions.pause(row.id) } label: { Label("Pause", systemImage: "pause") }
                .buttonStyle(.app(.secondary))
        }
        .padding(.horizontal, Theme.Spacing.rowInset)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture { actions.select(row.id) }
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AccessibilityText.label(row))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows this download’s details")
        .accessibilityActions { AccessibilityText.actions(row, actions) }
    }
}

/// A download you paused: where it stopped, and Resume.
struct PausedRow: View {
    @Environment(\.theme) private var theme
    let row: DownloadRowItem
    let actions: DownloadActions

    var body: some View {
        let f = DownloadFigures.make(row)
        ListRow(row: row, actions: actions) {
            Text(f.rowMeta).font(Theme.Typeface.metaDigits).foregroundStyle(theme.fg3)
            Button { actions.resume(row.id) } label: { Label("Resume", systemImage: "play") }
                .buttonStyle(.app(.secondary, small: true))
        }
    }
}

/// A queued download: its size and Start now. Drag to reorder.
struct UpNextRow: View {
    @Environment(\.theme) private var theme
    let row: DownloadRowItem
    /// Every download in queue order, so a drag can be turned into moves.
    let order: [DownloadRowItem]
    let actions: DownloadActions
    /// False when every download slot is busy: the button then says "Start next".
    let canStartNow: Bool
    @State private var dropTarget = false

    var body: some View {
        ListRow(row: row, actions: actions) {
            Text(ByteFormatter.string(row.totalBytes))
                .font(Theme.Typeface.metaDigits).foregroundStyle(theme.fg3)
            Button(canStartNow ? "Start now" : "Start next") { actions.startNow(row) }
                .buttonStyle(.app(.secondary, small: true))
                .help(canStartNow ? "Start this download now" : "Every slot is busy. This one starts as soon as one finishes.")
        }
        .background(dropTarget ? theme.sel.opacity(0.5) : .clear)
        .overlay(alignment: .top) {
            if dropTarget { Rectangle().fill(theme.blueInk).frame(height: 2) }
        }
        .draggable(row.id.uuidString) {
            Text(row.filename).font(Theme.Typeface.listName).padding(8)
        }
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let dragged = UUID(uuidString: raw) else { return false }
            reorder(dragged, before: row.id)
            return true
        } isTargeted: { dropTarget = $0 }
    }

    /// The view model moves one step at a time, so a drag becomes a run of
    /// single-step moves through the queue order.
    private func reorder(_ dragged: UUID, before target: UUID) {
        guard dragged != target,
              let from = order.firstIndex(where: { $0.id == dragged }),
              let to = order.firstIndex(where: { $0.id == target }) else { return }
        let steps = to > from ? to - from - 1 : from - to
        let direction: DownloadListViewModel.QueueMove = to > from ? .down : .up
        for _ in 0..<steps { actions.move([dragged], direction) }
    }
}

/// A finished download: "✓ 7.1 GB · 2:02 PM" and Open.
struct FinishedRow: View {
    @Environment(\.theme) private var theme
    let row: DownloadRowItem
    let actions: DownloadActions
    var showsReveal = false

    var body: some View {
        ListRow(row: row, actions: actions) {
            meta
            if showsReveal {
                Button { actions.reveal(row) } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.fg2)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .help(row.isTorrent ? "Show Folder in Finder" : "Show in Finder")
                .accessibilityLabel("Show in Finder")
            }
            if row.status == .completed || row.isSeeding {
                Button("Open") { actions.open(row) }
                    .buttonStyle(.app(.secondary, small: true))
            }
        }
        .onTapGesture(count: 2) { if row.status == .completed || row.isSeeding { actions.open(row) } }
    }

    @ViewBuilder
    private var meta: some View {
        switch row.status {
        case .cancelled:
            Text("Cancelled").font(Theme.Typeface.meta).foregroundStyle(theme.fg3)
        default:
            HStack(spacing: 4) {
                Image(systemName: row.isSeeding ? "arrow.up" : "checkmark")
                    .font(.system(size: 10, weight: .bold))
                Text(metaText)
            }
            .font(Theme.Typeface.metaDigits)
            .foregroundStyle(theme.fg3)
        }
    }

    private var metaText: String {
        var parts = [ByteFormatter.string(row.totalBytes ?? row.bytesDownloaded)]
        if row.isSeeding {
            parts.append("Sharing")
        } else if let done = row.completedAt {
            parts.append(PlainTime.finished(done))
        }
        return parts.joined(separator: " · ")
    }
}

/// The shared 44 pt list row: a small tile, the name, then whatever the row
/// puts on the right.
struct ListRow<Trailing: View>: View {
    @Environment(\.theme) private var theme
    let row: DownloadRowItem
    let actions: DownloadActions
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            FileGlyph(row: row, size: 30)
            Text(row.filename)
                .font(Theme.Typeface.listName)
                .foregroundStyle(theme.fg)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.leading, Theme.Spacing.rowInset)
        .padding(.trailing, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions, includesDetails: false) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AccessibilityText.label(row))
        .accessibilityActions { AccessibilityText.actions(row, actions) }
    }
}

/// Rows in a group, divided by hairlines.
struct RowGroup<Item: Identifiable, RowContent: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> RowContent

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { RowDivider() }
                content(item)
            }
        }
        .groupCard()
    }
}
