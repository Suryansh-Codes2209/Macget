import SwiftUI

/// The download that matters most, lit from above by a soft haze: light 40 pt
/// numerals, a rail with a head ring, 64 piece ticks and the meta row. Click
/// the body to expand it in place into the full detail.
struct HeroCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let row: DownloadRowItem
    let ticks: [TickState]
    let actions: DownloadActions
    @Binding var isExpanded: Bool
    var detail: AnyView? = nil
    var namespace: Namespace.ID? = nil

    var body: some View {
        let p = RowPresentation.make(row)
        let moving = row.status == .downloading && row.speedBytesPerSec > 0
        VStack(alignment: .leading, spacing: 0) {
            top(p)
            // When the card is taller than its content (beside a taller stack
            // of compact cards), the extra height is shared evenly above and
            // below the rail and ticks, so the meta row sits on the bottom
            // edge instead of leaving a dead band. At its natural height the
            // spacers collapse to the mockup's 9 pt and 12 pt.
            Spacer(minLength: 9)
            VStack(spacing: 1) {
                ProgressRail(state: p.rail, height: Theme.Size.heroRail, showsHead: true, isMoving: moving)
                PieceTicksView(ticks: ticks, isMoving: moving)
            }
            Spacer(minLength: 12)
            meta(p)
            ForEach(p.notes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.circle")
                    .font(Theme.Typeface.meta)
                    .foregroundStyle(theme.muted)
                    .padding(.top, 8)
            }
            if isExpanded, let detail {
                Rectangle().fill(theme.stroke).frame(height: 1).padding(.vertical, 16)
                detail
                    .transition(.opacity.animation(motion.animation(.heroExpand)?.delay(0.1)))
            }
        }
        .padding(.top, 18)
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            GeometryReader { geo in
                // CSS: radial-gradient(120% 90% at 85% -20%, haze 38%, transparent 60%).
                // The gradient's frame is the ellipse's bounding box, so the
                // edge (fraction 0.5) is the 120% × 90% radius; 60% of it is 0.3.
                // Sized from the collapsed card, so expanding doesn't move the light.
                let w = geo.size.width, h = min(geo.size.height, 230)
                EllipticalGradient(colors: [theme.haze.opacity(0.38), theme.haze.opacity(0)],
                                   center: .center, startRadiusFraction: 0, endRadiusFraction: 0.3)
                    .frame(width: w * 2.4, height: h * 1.8)
                    .position(x: w * 0.85, y: -h * 0.2)
            }
            .allowsHitTesting(false)
        }
        .overlay(GrainOverlay().clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .moonCard(stroke: row.status == .failed ? theme.err : nil)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .onTapGesture {
            withAnimation(motion.animation(.heroExpand)) { isExpanded.toggle() }
        }
        .contextMenu { DownloadMenuItems(rows: [row], actions: actions, includesDetails: false) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityText.label(row))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(isExpanded ? "Hides details" : "Shows details")
        .accessibilityActions { AccessibilityText.actions(row, actions) }
    }

    private func top(_ p: RowPresentation) -> some View {
        HStack(alignment: .center, spacing: 12) {
            FileGlyph(row: row, size: 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.filename)
                    .font(Theme.Typeface.heroName)
                    .tracking(-0.15)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(Theme.Typeface.meta)
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            if let pct = p.percentText, p.pill == .downloading || p.pill == .merging || p.pill == .paused || p.pill == .failed {
                HStack(alignment: .lastTextBaseline, spacing: 2) {
                    Text(pct)
                        .font(Theme.Typeface.heroPercent)
                        .tracking(-1.2)
                        .foregroundStyle(theme.text)
                        .contentTransition(motion.reduceMotion ? .identity : .numericText(value: row.fractionComplete))
                        .animation(motion.animation(.numeric), value: pct)
                    Text("%").font(Theme.Typeface.heroPercentSign).foregroundStyle(theme.muted)
                }
                .fixedSize()
            }
            if p.pill != .downloading {
                StatusPill(state: p.pill)
            }
        }
    }

    private var subtitle: String {
        let host = row.url.host ?? row.url.absoluteString
        return row.kind == .torrent ? "Torrent · \(host)" : host
    }

    private func meta(_ p: RowPresentation) -> some View {
        HStack(spacing: 18) {
            Text(p.primaryMeta)
                .font(Theme.Typeface.metaStrong)
                .foregroundStyle(theme.text)
                .contentTransition(motion.reduceMotion ? .identity : .numericText(value: row.speedBytesPerSec))
            if !p.secondaryMeta.isEmpty {
                secondary(p)
            }
            if row.kind == .httpFile {
                Text("\(Text("\(row.threadCount)").font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)) \(row.threadCount == 1 ? "connection" : "connections")")
            } else if row.isTorrent, let peers = row.peers {
                Text("\(Text("\(peers)").font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)) peers")
            }
            if row.links.count >= 2 {
                LinkSplitBar(links: row.links)
            }
            Spacer(minLength: 8)
            if row.status == .downloading {
                Button { actions.pause(row.id) } label: { Text("Pause") }
                    .buttonStyle(.moon(.secondary))
            } else if TrackDBridge.waitingText(for: row) != nil {
                Button { actions.resume(row.id) } label: { Text("Retry now") }
                    .buttonStyle(.moon(.primary))
            } else if row.status == .paused || row.status == .failed {
                Button { actions.resume(row.id) } label: { Text(row.status == .failed ? "Retry" : "Resume") }
                    .buttonStyle(.moon(.primary))
            }
            Menu {
                Button(isExpanded ? "Hide Details" : "Details") {
                    withAnimation(motion.animation(.heroExpand)) { isExpanded.toggle() }
                }
                DownloadMenuItems(rows: [row], actions: actions, includesDetails: false)
            } label: {
                Text("More")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.moon(.ghost))
            .fixedSize()
        }
        .font(Theme.Typeface.meta)
        .foregroundStyle(theme.muted)
        .lineLimit(1)
    }

    @ViewBuilder
    private func secondary(_ p: RowPresentation) -> some View {
        let text = p.secondaryMeta
        if text.hasSuffix(" left") {
            Text("\(Text(String(text.dropLast(5))).font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)) left")
        } else {
            Text(text).font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)
        }
    }
}
