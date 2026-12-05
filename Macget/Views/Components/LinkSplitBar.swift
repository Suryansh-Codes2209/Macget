import SwiftUI

/// How a download splits across two links: "Wi-Fi ▬▬▬▬── iPhone". A 64×4 pt
/// bar, the first link in `ink`, the second in `haze`.
struct LinkSplitBar: View {
    @Environment(\.theme) private var theme
    let links: [LinkStat]

    private var first: LinkStat? { links.first }
    private var second: LinkStat? { links.dropFirst().first }

    var body: some View {
        let total = links.reduce(0) { $0 + $1.speedBytesPerSec }
        let share = total > 0 ? (first?.speedBytesPerSec ?? 0) / total : 0.5
        HStack(spacing: 6) {
            Text(short(first?.displayName ?? ""))
            HStack(spacing: 0) {
                Rectangle().fill(theme.ink).frame(width: 64 * share)
                Rectangle().fill(theme.haze)
            }
            .frame(width: 64, height: 4)
            .background(theme.stroke)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            Text(short(second?.displayName ?? ""))
        }
        .font(Theme.Typeface.meta)
        .foregroundStyle(theme.muted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LinkBreakdownText.caption(links))
    }

    /// "iPhone USB" reads as "iPhone" here; the detail lists full names.
    private func short(_ name: String) -> String {
        name.replacingOccurrences(of: " USB", with: "")
    }
}
