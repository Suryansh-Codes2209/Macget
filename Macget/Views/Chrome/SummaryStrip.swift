import SwiftUI

/// "40.9 MB/s down · 3 active · 3 queued · Wi-Fi + iPhone combined". The link
/// chip opens the connections popover.
struct SummaryStrip: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    let totalSpeed: Double
    let active: Int
    let queued: Int
    let connections: ConnectionsModel
    let listVM: DownloadListViewModel
    let settingsVM: SettingsViewModel
    @State private var showingPopover = false

    private var chips: [ConnectionChip] {
        ConnectionsSummary.chips(links: connections.links, totals: listVM.linkTotals,
                                 totalSpeed: listVM.totalSpeed, bonding: settingsVM.settings.bonding)
    }

    var body: some View {
        HStack(spacing: 14) {
            Text("\(Text(ByteFormatter.speedString(totalSpeed)).font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)) down")
                .contentTransition(motion.reduceMotion ? .identity : .numericText(value: totalSpeed))
            Text("\(Text("\(active)").font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)) active · \(Text("\(queued)").font(Theme.Typeface.metaStrong).foregroundStyle(theme.text)) queued")
            if !connections.links.isEmpty {
                linkChip
            }
            Spacer(minLength: 0)
        }
        .font(Theme.Typeface.meta)
        .foregroundStyle(theme.muted)
        .lineLimit(1)
        .frame(height: Theme.Size.summaryHeight)
    }

    private var linkChip: some View {
        let chips = chips
        let combining = settingsVM.settings.bonding.enabled
        let enabled = chips.filter { !combining || $0.isEnabled }
        let names = enabled.map { $0.displayName.replacingOccurrences(of: " USB", with: "") }
        let text = combining && enabled.count >= 2 ? names.prefix(2).joined(separator: " + ") + " combined"
                                                   : (names.first ?? "Online")
        return Button { showingPopover.toggle() } label: {
            HStack(spacing: 6) {
                Circle().fill(theme.ok).frame(width: 6, height: 6)
                Text(text)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(combining ? "Combining connections — click to choose which networks to use"
                        : "Connected networks — click to combine them for faster downloads")
        .accessibilityLabel(ConnectionsSummary.accessibilityLabel(chips: chips, totalSpeed: listVM.totalSpeed, combining: combining))
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            ConnectionsPopover(chips: chips, settingsVM: settingsVM).themedRoot()
        }
    }
}
