import SwiftUI

/// The toolbar's "Wi-Fi + iPhone ⌄" button. Opens the connections popover.
///
/// Writes go through the app's single `SettingsViewModel`, the same instance the
/// Settings window edits, so neither copy can go stale and overwrite the other.
struct ConnectionsToolbarButton: View {
    @Environment(\.theme) private var theme
    let connections: ConnectionsModel
    let listVM: DownloadListViewModel
    let settingsVM: SettingsViewModel
    @Binding var isPresented: Bool

    private var combining: Bool { settingsVM.settings.bonding.enabled }

    private var chips: [ConnectionChip] {
        ConnectionsSummary.chips(links: connections.links,
                                 totals: listVM.linkTotals,
                                 totalSpeed: listVM.totalSpeed,
                                 bonding: settingsVM.settings.bonding)
    }

    var body: some View {
        let chips = chips
        let main = chips.first(where: \.isDefaultRoute) ?? chips.first
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: LinkPalette.symbol(for: main?.kind ?? .wifi))
                    .foregroundStyle(theme.blueInk)
                Text(ConnectionsSummary.toolbarLabel(chips, combining: combining))
                    .foregroundStyle(theme.fg)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(theme.fg3)
            }
            .font(Theme.Typeface.button)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: Theme.Size.buttonHeight)
            .background(shape.fill(isPresented ? theme.tint : theme.sheet))
            .overlay(shape.strokeBorder(isPresented ? theme.blueInk : theme.hair, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help("Choose which internet connections MacGet uses")
        .accessibilityLabel(ConnectionsSummary.accessibilityLabel(chips: chips, totalSpeed: listVM.totalSpeed, combining: combining))
        .accessibilityHint("Shows connection options")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ConnectionsPopover(chips: chips, totalSpeed: listVM.totalSpeed, settingsVM: settingsVM)
                .themedRoot()
        }
    }
}

/// "Connections", reading like System Settings: one switch to use the links
/// together, the speed right now and how it splits, then each link with its
/// own switch.
struct ConnectionsPopover: View {
    @Environment(\.theme) private var theme
    @Environment(\.openSettings) private var openSettings
    let chips: [ConnectionChip]
    let totalSpeed: Double
    let settingsVM: SettingsViewModel

    private var combining: Binding<Bool> {
        Binding(get: { settingsVM.settings.bonding.enabled },
                set: { newValue in settingsVM.edit { $0.bonding.enabled = newValue } })
    }

    private func linkEnabled(_ id: String) -> Binding<Bool> {
        Binding(get: { settingsVM.settings.bonding.isLinkEnabled(id) },
                set: { newValue in settingsVM.edit { $0.bonding.setLink(id, enabled: newValue) } })
    }

    private var moving: [ConnectionChip] { chips.filter { $0.speedBytesPerSec > 0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connections")
                .font(Theme.Typeface.heading)
                .foregroundStyle(theme.fg)

            if chips.count >= 2 {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ConnectionsSummary.combineTitle(chips))
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.fg)
                        Text("Downloads go faster by using both at once.")
                            .font(Theme.Typeface.small).foregroundStyle(theme.fg3)
                    }
                    Spacer(minLength: 8)
                    Toggle(ConnectionsSummary.combineTitle(chips), isOn: combining)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .groupCard(radius: Theme.Radius.inner)
            }

            rightNow

            VStack(spacing: 0) {
                ForEach(Array(chips.enumerated()), id: \.element.id) { index, chip in
                    if index > 0 { RowDivider() }
                    linkRow(chip)
                }
            }
            .groupCard(radius: Theme.Radius.inner)

            HStack {
                Text(chips.count >= 2 ? "Turn a connection off to stop using it." : "Connect your iPhone by USB to add a second connection.")
                    .font(Theme.Typeface.small).foregroundStyle(theme.fg3)
                Spacer(minLength: 8)
                LinkButton("Network settings…") {
                    SettingsTab.select(.network)
                    openSettings()
                }
            }
            .padding(.horizontal, 2)
        }
        .padding(18)
        .frame(width: 400)
        .background(theme.paper2)
    }

    private var rightNow: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text("Right now").font(Theme.Typeface.meta).foregroundStyle(theme.fg3)
                Spacer()
                Text(ByteFormatter.speedString(totalSpeed))
                    .font(.system(size: 20, weight: .semibold).monospacedDigit())
                    .foregroundStyle(theme.fg)
                    .contentTransition(.numericText(value: totalSpeed))
            }
            if moving.count >= 2 {
                GeometryReader { geo in
                    let total = max(moving.reduce(0) { $0 + $1.speedBytesPerSec }, 1)
                    HStack(spacing: 2) {
                        ForEach(moving) { chip in
                            Rectangle()
                                .fill(LinkPalette.color(for: chip.kind, theme: theme))
                                .frame(width: max(4, (geo.size.width - 2 * CGFloat(moving.count - 1)) * chip.speedBytesPerSec / total))
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(Capsule())
                .accessibilityHidden(true)
                HStack {
                    ForEach(Array(moving.enumerated()), id: \.element.id) { index, chip in
                        if index > 0 { Spacer(minLength: 8) }
                        legend(chip, swatchFirst: index == 0)
                    }
                }
                .font(Theme.Typeface.small.monospacedDigit())
                .foregroundStyle(theme.fg2)
            }
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .combine)
    }

    private func legend(_ chip: ConnectionChip, swatchFirst: Bool) -> some View {
        let swatch = Image(systemName: "square.fill").font(.system(size: 8))
            .foregroundStyle(LinkPalette.color(for: chip.kind, theme: theme))
        let text = Text("\(PlainLinks.shortName(chip.displayName)) \(ConnectionsSummary.speedText(chip))")
        return HStack(spacing: 5) {
            if swatchFirst { swatch; text } else { text; swatch }
        }
    }

    private func linkRow(_ chip: ConnectionChip) -> some View {
        let off = combining.wrappedValue && !chip.isEnabled
        return HStack(spacing: 12) {
            Image(systemName: LinkPalette.symbol(for: chip.kind))
                .font(.system(size: 17))
                .foregroundStyle(chip.kind == .wifi ? theme.blueInk : theme.fg2)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(PlainLinks.longName(chip.displayName))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(off ? theme.fg3 : theme.fg)
                    .lineLimit(1)
                Text(subtitle(chip, off: off))
                    .font(Theme.Typeface.small).foregroundStyle(theme.fg3)
            }
            Spacer(minLength: 8)
            if chip.speedBytesPerSec > 0 {
                SpeedText(bytesPerSec: chip.speedBytesPerSec, isEstimate: chip.isEstimate)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.fg)
                    .fixedSize()
            }
            if chips.count >= 2 {
                Toggle(PlainLinks.longName(chip.displayName), isOn: linkEnabled(chip.id))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    // Per-link choices only matter while combining; they stay
                    // visible so the user can see what turning it on would use.
                    .disabled(!combining.wrappedValue)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 54)
    }

    private func subtitle(_ chip: ConnectionChip, off: Bool) -> String {
        if off { return "Not used" }
        var text = "Connected"
        if chip.kind == .tethered { text += " · uses mobile data" }
        return text
    }
}

/// Which Settings tab to show when it opens. Shared with `SettingsView`.
enum SettingsTab: String {
    case general, downloads, network, catalogs, torrents, about

    static let storageKey = "settingsTab"

    static func select(_ tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: storageKey)
    }
}
