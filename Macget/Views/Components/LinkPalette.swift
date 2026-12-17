import SwiftUI

/// Stable colours and symbols per link kind. The split bar, the legends and
/// the lists agree because they all key on the link's kind: Wi-Fi is the one
/// blue, the tethered phone and Ethernet the muted grey.
enum LinkPalette {
    static func symbol(for kind: NetworkLink.Kind) -> String {
        switch kind {
        case .wifi:          return "wifi"
        case .tethered:      return "iphone"
        case .wiredEthernet: return "cable.connector"
        case .other:         return "network"
        }
    }

    static func color(for kind: NetworkLink.Kind, theme: ResolvedTheme) -> Color {
        switch kind {
        case .wifi:          return theme.blueInk
        case .tethered:      return theme.grey
        case .wiredEthernet: return theme.grey
        case .other:         return theme.fg3
        }
    }
}

enum LinkBreakdownText {
    /// "Wi-Fi 1.2 MB/s · iPhone USB 3.4 MB/s", prefixed "≈ " when apportioned.
    static func caption(_ links: [LinkStat]) -> String {
        let moving = links.filter { $0.speedBytesPerSec > 0 }
        let body = moving.map { "\($0.displayName) \(ByteFormatter.speedString($0.speedBytesPerSec))" }
            .joined(separator: " · ")
        return links.contains(where: \.isEstimate) ? "≈ " + body : body
    }

    static func accessibility(_ links: [LinkStat]) -> String {
        let total = links.reduce(0) { $0 + $1.speedBytesPerSec }
        return links.filter { $0.speedBytesPerSec > 0 }.map { link in
            let percent = total > 0 ? Int((link.speedBytesPerSec / total * 100).rounded()) : 0
            return "\(link.displayName), \(ByteFormatter.speedString(link.speedBytesPerSec)), \(percent) percent of current speed"
        }.joined(separator: "; ")
    }

    static func statusText(_ status: LinkStat.Status) -> String {
        switch status {
        case .active: return "Active"
        case .rejectedByServer: return "Not accepted by server"
        case .down: return "Link down"
        }
    }
}
