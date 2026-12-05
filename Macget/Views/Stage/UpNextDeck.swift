import SwiftUI
import UniformTypeIdentifiers

/// Queued downloads as a stacked deck. The top card says when it starts; click
/// to fan the deck out into a list you can drag to reorder.
struct UpNextDeck: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let rows: [DownloadRowItem]
    /// Every download in queue order, so a drag can be turned into moves.
    let order: [DownloadRowItem]
    let actions: DownloadActions
    @Binding var isExpanded: Bool
    @State private var hovering = false
    @State private var dropTarget: UUID?

    var body: some View {
        Group {
            if isExpanded {
                list
            } else {
                deck
            }
        }
        .animation(motion.animation(.deckLift), value: isExpanded)
    }

    // MARK: Collapsed

    private var deck: some View {
        let fan: CGFloat = hovering && !motion.reduceMotion ? 4 : 0
        return ZStack(alignment: .top) {
            if rows.count > 2 {
                layer.padding(.horizontal, 16).offset(y: 12 + fan * 2).opacity(0.55)
            }
            if rows.count > 1 {
                layer.padding(.horizontal, 8).offset(y: 6 + fan).opacity(0.8)
            }
            if let first = rows.first {
                topCard(first)
            }
        }
        .frame(height: 64, alignment: .top)
        .padding(.top, 2)
        .onHover { h in withAnimation(motion.animation(.deckFan)) { hovering = h } }
        .onTapGesture { withAnimation(motion.animation(.deckLift)) { isExpanded = true } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Up next: \(rows.map(\.filename).joined(separator: ", "))")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows the queue")
    }

    private var layer: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.deck, style: .continuous)
            .fill(theme.surface)
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.deck, style: .continuous).strokeBorder(theme.stroke))
            .frame(height: 52)
    }

    private func topCard(_ row: DownloadRowItem) -> some View {
        HStack(spacing: 12) {
            Text("⋮⋮").font(.system(size: 12)).tracking(-2).foregroundStyle(theme.muted)
            FileGlyph(row: row, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.filename).font(Theme.Typeface.compactName).foregroundStyle(theme.text)
                    .lineLimit(1).truncationMode(.middle)
                Text("\(ByteFormatter.string(row.totalBytes)) · starts when a slot frees")
                    .font(Theme.Typeface.meta).foregroundStyle(theme.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            if rows.count > 1 {
                Text("+\(rows.count - 1) more").font(Theme.Typeface.meta).foregroundStyle(theme.muted)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.deck, style: .continuous)
                .fill(theme.raised)
                .shadow(color: theme.shadow.opacity(0.6), radius: 8, y: 6)
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.deck, style: .continuous).strokeBorder(theme.stroke))
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions) }
    }

    // MARK: Expanded

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Rectangle().fill(theme.stroke.opacity(0.7)).frame(height: 1).padding(.leading, 56) }
                listRow(row, position: index + 1)
            }
        }
        .padding(.vertical, 4)
        .moonCard(radius: Theme.Radius.deck)
    }

    private func listRow(_ row: DownloadRowItem, position: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.muted)
                .frame(width: 14)
            FileGlyph(row: row, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.filename).font(Theme.Typeface.compactName).foregroundStyle(theme.text)
                    .lineLimit(1).truncationMode(.middle)
                Text(position == 1 ? "\(ByteFormatter.string(row.totalBytes)) · starts when a slot frees"
                                   : "\(ByteFormatter.string(row.totalBytes)) · \(ordinal(position)) in line")
                    .font(Theme.Typeface.meta).foregroundStyle(theme.muted)
            }
            Spacer(minLength: 8)
            if row.priority != .normal {
                Text(row.priority.displayName).font(Theme.Typeface.small).foregroundStyle(theme.muted)
            }
            Menu {
                DownloadMenuItems(rows: [row], actions: actions)
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.moon(.ghost, compact: true)).fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(dropTarget == row.id ? theme.raised : .clear)
        .overlay(alignment: .top) {
            if dropTarget == row.id { Rectangle().fill(theme.ink).frame(height: 2) }
        }
        .contentShape(Rectangle())
        .draggable(row.id.uuidString) {
            Text(row.filename).font(Theme.Typeface.compactName).padding(8)
        }
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let dragged = UUID(uuidString: raw) else { return false }
            reorder(dragged, before: row.id)
            return true
        } isTargeted: { targeted in
            dropTarget = targeted ? row.id : (dropTarget == row.id ? nil : dropTarget)
        }
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions) }
        .detailPopover(for: row, chooseFiles: actions.chooseFiles)
        .accessibilityElement(children: .combine)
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

    private func ordinal(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .ordinal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}
