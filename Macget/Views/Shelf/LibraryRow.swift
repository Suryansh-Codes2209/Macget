import SwiftUI

/// One finished, failed, paused or seeding download. Columns: glyph 30, name,
/// size 84, time 110, pill 118, actions 130. Actions fade in on hover.
struct LibraryRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let row: DownloadRowItem
    let isSelected: Bool
    let actions: DownloadActions
    @State private var hovering = false

    var body: some View {
        let p = RowPresentation.make(row)
        let lit = hovering || isSelected
        HStack(spacing: 14) {
            FileGlyph(row: row, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.filename)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle(p))
                    .font(Theme.Typeface.small)
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.totalBytes == nil ? "—" : p.primaryMeta)
                .frame(width: 84, alignment: .leading)
            Text(timeText(p))
                .frame(width: 110, alignment: .leading)
            StatusPill(state: p.pill)
                .frame(width: 118, alignment: .leading)
            rowActions(p)
                .frame(width: 130, alignment: .trailing)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .animation(motion.reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
        }
        .font(.system(size: 12.5).monospacedDigit())
        .foregroundStyle(theme.muted)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background {
            if lit {
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .fill(theme.raised.opacity(0.85))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .strokeBorder(isSelected ? theme.ink.opacity(0.45) : theme.stroke))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.row))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityText.label(row))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityActions { AccessibilityText.actions(row, actions) }
    }

    private func subtitle(_ p: RowPresentation) -> String {
        switch p.pill {
        case .failed, .seeding: return p.secondaryMeta
        default: return row.url.host ?? row.url.absoluteString
        }
    }

    private func timeText(_ p: RowPresentation) -> String {
        if p.pill == .paused { return p.secondaryMeta }
        // Same date the row is grouped by, so a row under "Today" shows today's time.
        return StageShelfLayout.libraryDate(row).formatted(date: .omitted, time: .shortened)
    }

    @ViewBuilder
    private func rowActions(_ p: RowPresentation) -> some View {
        HStack(spacing: 4) {
            switch p.pill {
            case .failed:
                Button("Retry") { actions.resume(row.id) }.buttonStyle(.moon(.primary))
            case .paused, .waiting:
                Button("Resume") { actions.resume(row.id) }.buttonStyle(.moon(.primary))
            case .done:
                Button("Open") { actions.open(row) }.buttonStyle(.moon(.secondary))
                Button("Show") { actions.reveal(row) }.buttonStyle(.moon(.ghost))
            case .seeding:
                Button("Stop seeding") { actions.pause(row.id) }.buttonStyle(.moon(.secondary))
            default:
                Button("Remove") { actions.remove(row.id, false) }.buttonStyle(.moon(.ghost))
            }
        }
    }
}
