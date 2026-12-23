import XCTest
@testable import Macget

final class BondingPolicyTests: XCTestCase {
    private let wifi = NetworkLink(id: "en0", displayName: "Wi-Fi", kind: .wifi, addresses: ["192.168.0.5"], isDefaultRoute: true)
    private let tether = NetworkLink(id: "en7", displayName: "iPhone USB", kind: .tethered, addresses: ["172.20.10.2"], isDefaultRoute: false)
    private let eth = NetworkLink(id: "en5", displayName: "Ethernet", kind: .wiredEthernet, addresses: ["10.0.0.2", "2001:db8::2"], isDefaultRoute: false)

    func test_activeLinksHonorsSettings() {
        let settings = BondingSettings(enabled: true, disabledLinkIDs: ["en5"])
        let active = BondingPolicy.activeLinks([wifi, tether, eth], settings: settings)
        XCTAssertEqual(active.map(\.id), ["en0", "en7"])
        XCTAssertEqual(BondingPolicy.activeLinks([wifi, tether], settings: BondingSettings()), [])
    }

    func test_torrentAddressesNeedTwoEnabledLinks() {
        let on = BondingSettings(enabled: true)
        XCTAssertEqual(BondingPolicy.torrentAddresses(links: [wifi, eth], settings: on), ["192.168.0.5", "10.0.0.2"])
        XCTAssertEqual(BondingPolicy.torrentAddresses(links: [wifi], settings: on), [])
        XCTAssertEqual(BondingPolicy.torrentAddresses(links: [wifi, eth], settings: BondingSettings()), [])
    }
}
