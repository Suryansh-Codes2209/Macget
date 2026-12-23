import Foundation

/// Which links a download may use. How a download's connections are
/// split over them is the Rust engine's call.
enum BondingPolicy {
    /// Links the user allowed. Empty when bonding is off.
    static func activeLinks(_ links: [NetworkLink], settings: BondingSettings) -> [NetworkLink] {
        guard settings.enabled else { return [] }
        return links.filter { settings.isLinkEnabled($0.id) }
    }
}
