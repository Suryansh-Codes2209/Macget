import SwiftUI

/// One connected network as the toolbar shows it.
struct ConnectionChip: Equatable, Identifiable {
    let id: String
    let displayName: String
    let kind: NetworkLink.Kind
    let isDefaultRoute: Bool
    /// The user hasn't switched this link off for combining.
    let isEnabled: Bool
    /// 0 when the link is idle or its share of the traffic isn't known.
    let speedBytesPerSec: Double
    /// The speed is apportioned (torrents sharing the daemon), shown with "≈".
    var isEstimate = false
}

/// Pure decisions behind the toolbar's Connections item, kept out of the view
/// so they're testable.
enum ConnectionsSummary {
    /// Beyond this the item would crowd out the toolbar's buttons; the rest
    /// collapse into "+N" and are listed in the popover.
    static let maxVisibleChips = 3

    /// One chip per usable link, in the monitor's preference order.
    ///
    /// Speeds come from `totals` (the per-link aggregate, which is only populated
    /// while two or more links carry bytes). With no breakdown, all traffic is
    /// attributed to the default route — but only when fewer than two links are
    /// eligible for combining, because only then is every byte known to ride it.
    static func chips(links: [NetworkLink],
                      totals: [LinkStat],
                      totalSpeed: Double,
                      bonding: BondingSettings) -> [ConnectionChip] {
        let measured = Dictionary(totals.map { ($0.linkID, $0.speedBytesPerSec) }, uniquingKeysWith: +)
        let estimated = Set(totals.filter(\.isEstimate).map(\.linkID))
        let allOnDefault = totals.isEmpty && totalSpeed > 0
            && BondingPolicy.activeLinks(links, settings: bonding, excluded: []).count < 2
        return links.map { link in
            ConnectionChip(
                id: link.id,
                displayName: link.displayName,
                kind: link.kind,
                isDefaultRoute: link.isDefaultRoute,
                isEnabled: bonding.isLinkEnabled(link.id),
                speedBytesPerSec: measured[link.id] ?? (allOnDefault && link.isDefaultRoute ? totalSpeed : 0),
                isEstimate: estimated.contains(link.id)
            )
        }
    }

    /// The total adds information when several chips move — or when bytes are
    /// moving but no chip can say which link carries them (bonding on, but this
    /// download didn't split), so the toolbar never reads idle mid-download.
    static func showsTotal(_ chips: [ConnectionChip], totalSpeed: Double) -> Bool {
        let moving = chips.filter { $0.speedBytesPerSec > 0 }.count
        return moving >= 2 || (moving == 0 && totalSpeed > 0)
    }

    /// "1.2 MB/s", or "≈ 1.2 MB/s" when apportioned — as `LinkBreakdownText.caption`.
    static func speedText(_ chip: ConnectionChip) -> String {
        (chip.isEstimate ? "≈ " : "") + ByteFormatter.speedString(chip.speedBytesPerSec)
    }

    /// The toolbar button's words: "Wi-Fi + iPhone" while combining two or more
    /// links, otherwise the link in use ("Wi-Fi").
    static func toolbarLabel(_ chips: [ConnectionChip], combining: Bool) -> String {
        let used = combining ? chips.filter(\.isEnabled) : []
        if used.count >= 2 { return PlainLinks.joined(used.prefix(2).map(\.displayName)) }
        let main = chips.first(where: \.isDefaultRoute) ?? chips.first
        return main.map { PlainLinks.shortName($0.displayName) } ?? "Offline"
    }

    /// "Use Wi-Fi and iPhone together".
    static func combineTitle(_ chips: [ConnectionChip]) -> String {
        let names = chips.prefix(2).map { PlainLinks.shortName($0.displayName) }
        guard names.count == 2, chips.count == 2 else { return "Use these connections together" }
        return "Use \(names[0]) and \(names[1]) together"
    }

    /// "Connections: Wi-Fi 1.0 MB/s, iPhone USB (not used). Combining on."
    static func accessibilityLabel(chips: [ConnectionChip], totalSpeed: Double, combining: Bool) -> String {
        let items = chips.map { chip -> String in
            var text = chip.displayName
            if chip.speedBytesPerSec > 0 { text += " " + speedText(chip) }
            if combining && !chip.isEnabled { text += " (not used)" }
            return text
        }
        var label = "Connections: \(items.joined(separator: ", ")). Combining \(combining ? "on" : "off")."
        if showsTotal(chips, totalSpeed: totalSpeed) {
            label += " Total \(ByteFormatter.speedString(totalSpeed))."
        }
        return label
    }
}

/// A speed in a fixed-width, digit-aligned slot, so neighbours don't shuffle
/// as the number changes.
struct SpeedText: View {
    let bytesPerSec: Double
    var isEstimate = false

    private var prefix: String { isEstimate ? "≈ " : "" }

    var body: some View {
        ZStack(alignment: .trailing) {
            // Widest realistic reading; reserves the slot without being shown.
            Text(prefix + "888.8 MB/s").hidden()
            Text(prefix + ByteFormatter.speedString(bytesPerSec))
                .contentTransition(.numericText())
        }
        .monospacedDigit()
    }
}
