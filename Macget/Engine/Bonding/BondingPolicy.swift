import Foundation

/// Which links a download or torrent may use. How a download's connections are
/// split over them is the Rust engine's call.
enum BondingPolicy {
    /// Links the user allowed. Empty when bonding is off.
    static func activeLinks(_ links: [NetworkLink], settings: BondingSettings) -> [NetworkLink] {
        guard settings.enabled else { return [] }
        return links.filter { settings.isLinkEnabled($0.id) }
    }

    /// IPv4 addresses for aria2's `--multiple-interface`, or empty when torrents
    /// shouldn't bond.
    static func torrentAddresses(links: [NetworkLink], settings: BondingSettings) -> [String] {
        let active = activeLinks(links, settings: settings)
        let withAddress = active.filter { !$0.ipv4Addresses.isEmpty }
        guard withAddress.count >= 2 else { return [] }
        return withAddress.compactMap { $0.ipv4Addresses.first }
    }
}
