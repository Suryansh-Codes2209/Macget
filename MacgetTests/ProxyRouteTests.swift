import XCTest
@testable import Macget

final class ProxyRouteTests: XCTestCase {
    private let https = URL(string: "https://example.com/f.bin")!
    private let http = URL(string: "http://example.com/f.bin")!

    private func route(_ url: URL, app: (String?, Int?) = (nil, nil), system: [CFString: Any] = [:]) -> ProxyRoute {
        var settings = AppSettings()
        settings.proxyHost = app.0
        settings.proxyPort = app.1
        return ProxyRoute.resolve(for: url, settings: settings,
                                  system: Dictionary(uniqueKeysWithValues: system.map { ($0.key as String, $0.value) }))
    }

    private let webProxies: [CFString: Any] = [
        kCFNetworkProxiesHTTPEnable: 1, kCFNetworkProxiesHTTPProxy: "web.local", kCFNetworkProxiesHTTPPort: 3128,
        kCFNetworkProxiesHTTPSEnable: 1, kCFNetworkProxiesHTTPSProxy: "secure.local", kCFNetworkProxiesHTTPSPort: 3129,
        kCFNetworkProxiesExceptionsList: ["*.internal.test"],
    ]

    func test_noProxyAnywhere() {
        XCTAssertEqual(route(https), .direct(perAddress: false))
        // Leftover values of a proxy that is switched off.
        XCTAssertEqual(route(https, system: [kCFNetworkProxiesHTTPSEnable: 0, kCFNetworkProxiesHTTPSProxy: "old.local",
                                             kCFNetworkProxiesHTTPSPort: 1]), .direct(perAddress: false))
    }

    func test_appProxyWinsAndCoversEveryAddress() {
        XCTAssertEqual(route(https, app: ("app.local", 8080), system: webProxies),
                       .http(host: "app.local", port: 8080, perAddress: false))
        // Without a port URLSession ignores it too.
        XCTAssertEqual(route(https, app: ("app.local", nil)), .direct(perAddress: false))
        XCTAssertEqual(route(https, app: ("app.local", nil), system: webProxies),
                       .http(host: "secure.local", port: 3129, perAddress: true))
    }

    func test_systemProxyDependsOnTheAddress() {
        XCTAssertEqual(route(http, system: webProxies), .http(host: "web.local", port: 3128, perAddress: true))
        XCTAssertEqual(route(https, system: webProxies), .http(host: "secure.local", port: 3129, perAddress: true))
        XCTAssertEqual(route(URL(string: "https://files.internal.test/f")!, system: webProxies), .direct(perAddress: true))
    }

    func test_socks() {
        let socks: [CFString: Any] = [kCFNetworkProxiesSOCKSEnable: 1, kCFNetworkProxiesSOCKSProxy: "socks.local",
                                      kCFNetworkProxiesSOCKSPort: 1080]
        for url in [http, https] {
            XCTAssertEqual(route(url, system: socks), .socks(host: "socks.local", port: 1080, perAddress: true))
        }
    }

    func test_scriptsAreLeftToURLSession() {
        XCTAssertEqual(route(https, system: [kCFNetworkProxiesProxyAutoConfigEnable: 1,
                                             kCFNetworkProxiesProxyAutoConfigURLString: "http://wpad.local/p.pac"]), .other)
    }
}
