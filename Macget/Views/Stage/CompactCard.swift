import SwiftUI

/// Everything else that is running. Click (or Space) promotes it to the hero.
struct CompactCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let row: DownloadRowItem
    let actions: DownloadActions
    @State private var hovering = false

    var body: some View {
        let p = RowPresentation.make(row)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                FileGlyph(row: row, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.filename)
                        .font(Theme.Typeface.compactName)
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(row.url.host ?? "")
                        .font(Theme.Typeface.meta)
                        .foregroundStyle(theme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if p.pill != .downloading { StatusPill(state: p.pill) }
            }
            ProgressRail(state: p.rail, height: Theme.Size.compactRail)
                .padding(.top, 12)
                .padding(.bottom, 6)
            HStack {
                if let pct = p.percentText {
                    Text("\(Text("\(pct)%").font(.system(size: 11.5, weight: .semibold).monospacedDigit()).foregroundStyle(theme.text)) · \(p.primaryMeta)")
                } else {
                    Text(p.primaryMeta)
                }
                Spacer(minLength: 8)
                if let note = p.notes.first {
                    Label(note, systemImage: "exclamationmark.circle")
                } else {
                    Text(p.secondaryMeta)
                }
            }
            .font(Theme.Typeface.small.monospacedDigit())
            .foregroundStyle(theme.muted)
            .lineLimit(1)
        }
        .padding(.top, 13)
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
        .moonCard(lifted: hovering && !motion.reduceMotion, stroke: row.status == .failed ? theme.err : nil)
        .offset(y: hovering && !motion.reduceMotion ? -1 : 0)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .onHover { h in withAnimation(motion.animation(.hoverLift)) { hovering = h } }
        .onTapGesture { actions.promote(row) }
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions) }
        .detailPopover(for: row, chooseFiles: actions.chooseFiles)
        .focusable()
        .onKeyPress(.space) { actions.promote(row); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityText.label(row))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Makes this the main download")
        .accessibilityActions { AccessibilityText.actions(row, actions) }
    }
}
