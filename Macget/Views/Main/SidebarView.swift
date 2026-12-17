import SwiftUI

/// The sidebar: the logo and name, the three places your downloads live, the
/// free books, and a one-line status at the foot.
struct SidebarView: View {
    @Environment(\.theme) private var theme
    @Binding var page: SidebarPage
    let layout: DownloadsLayout
    let downloadingCount: Int
    let totalSpeed: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                MacGetLogo(size: 22)
                Text("MacGet")
                    .font(.system(size: 15, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(theme.fg)
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 16)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            VStack(spacing: 2) {
                item(.downloads, symbol: "arrow.down.to.line", count: layout.downloadsCount, shortcut: "1")
                item(.finished, symbol: "checkmark", count: layout.finished.count, shortcut: "2")
                if !layout.needsALook.isEmpty || page == .needsALook {
                    item(.needsALook, symbol: "exclamationmark.triangle", count: layout.needsALook.count,
                         alert: !layout.needsALook.isEmpty, shortcut: "3")
                }
            }
            .padding(.horizontal, 8)

            Text("Discover")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.fg3)
                .padding(.horizontal, 18)
                .padding(.top, 20)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            item(.books, symbol: "book.closed", count: nil, shortcut: "4")
                .padding(.horizontal, 8)

            Spacer(minLength: 0)

            Text(footer)
                .font(Theme.Typeface.small.monospacedDigit())
                .foregroundStyle(theme.fg3)
                .lineLimit(1)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .top) { Rectangle().fill(theme.hair2).frame(height: 1) }
                .contentTransition(.numericText(value: totalSpeed))
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var footer: String {
        guard downloadingCount > 0 else { return "Nothing downloading" }
        return "\(downloadingCount) downloading · \(ByteFormatter.speedString(totalSpeed))"
    }

    private func item(_ target: SidebarPage, symbol: String, count: Int?, alert: Bool = false,
                      shortcut: KeyEquivalent) -> some View {
        let on = page == target
        return Button {
            page = target
        } label: {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(on ? theme.blueInk : theme.fg3)
                    .frame(width: 18)
                Text(target.title)
                    .lineLimit(1)
                    .font(.system(size: 13, weight: on ? .semibold : .regular))
                    .foregroundStyle(on ? theme.fg : theme.fg2)
                Spacer(minLength: 4)
                if let count, count > 0 || !alert {
                    if alert {
                        Label("\(count)", systemImage: "exclamationmark.triangle")
                            .labelStyle(.titleAndIcon)
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(theme.alarm)
                    } else if count > 0 {
                        Text("\(count)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(theme.fg3)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Theme.Size.sidebarItemHeight)
            .background {
                if on { RoundedRectangle(cornerRadius: Theme.Radius.sidebarItem, style: .continuous).fill(theme.sel) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut, modifiers: .command)
        .accessibilityLabel(count.map { "\(target.title), \($0)" } ?? target.title)
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .accessibilityIdentifier("sidebar.\(target.rawValue)")
    }
}
