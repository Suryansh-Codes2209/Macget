import XCTest
@testable import Macget

final class ProxyRouteTests: XCTestCase {
    private let https = URL(string: "https://example.com/f.bin")!
    private let http = URL(string: "http://example.com/f.bin")!

    private func route(_ url: URL, app: (String?, Int?) = (nil, nil), system: [CFString: Any] = [:]) async -> ProxyRoute? {
        var settings = AppSettings()
        settings.proxyHost = app.0
        settings.proxyPort = app.1
        return await ProxyRoute.resolve(for: url, settings: settings,
                                        system: Dictionary(uniqueKeysWithValues: system.map { ($0.key as String, $0.value) }))
    }

    private func check(_ actual: ProxyRoute?, _ hops: [ProxyRoute.Hop], perAddress: Bool = true, line: UInt = #line) {
        XCTAssertEqual(actual, ProxyRoute(hops: hops, perAddress: perAddress), line: line)
    }

    private let webProxies: [CFString: Any] = [
        kCFNetworkProxiesHTTPEnable: 1, kCFNetworkProxiesHTTPProxy: "web.local", kCFNetworkProxiesHTTPPort: 3128,
        kCFNetworkProxiesHTTPSEnable: 1, kCFNetworkProxiesHTTPSProxy: "secure.local", kCFNetworkProxiesHTTPSPort: 3129,
        kCFNetworkProxiesExceptionsList: ["*.internal.test"],
    ]

    func test_noProxyAnywhere() async {
        await check(route(https), [.direct], perAddress: false)
        // Leftover values of a proxy that is switched off.
        await check(route(https, system: [kCFNetworkProxiesHTTPSEnable: 0, kCFNetworkProxiesHTTPSProxy: "old.local",
                                          kCFNetworkProxiesHTTPSPort: 1]), [.direct], perAddress: false)
    }

    func test_appProxyWinsAndCoversEveryAddress() async {
        await check(route(https, app: ("app.local", 8080), system: webProxies), [.http(host: "app.local", port: 8080)], perAddress: false)
        // Without a port URLSession ignores it too.
        await check(route(https, app: ("app.local", nil)), [.direct], perAddress: false)
        await check(route(https, app: ("app.local", nil), system: webProxies), [.http(host: "secure.local", port: 3129)])
    }

    func test_systemProxyDependsOnTheAddress() async {
        await check(route(http, system: webProxies), [.http(host: "web.local", port: 3128)])
        await check(route(https, system: webProxies), [.http(host: "secure.local", port: 3129)])
        await check(route(URL(string: "https://files.internal.test/f")!, system: webProxies), [.direct])
    }

    private let socks: [CFString: Any] = [kCFNetworkProxiesSOCKSEnable: 1, kCFNetworkProxiesSOCKSProxy: "socks.local",
                                          kCFNetworkProxiesSOCKSPort: 1080]

    func test_socks() async {
        for url in [http, https] {
            await check(route(url, system: socks), [.socks(host: "socks.local", port: 1080)])
        }
    }

    func test_severalSystemProxiesAreTriedInOrder() async {
        await check(route(https, system: webProxies.merging(socks) { a, _ in a }),
                    [.http(host: "secure.local", port: 3129), .socks(host: "socks.local", port: 1080)])
    }

    // MARK: - Scripts

    private func script(_ body: String) -> [CFString: Any] {
        [kCFNetworkProxiesProxyAutoConfigEnable: 1,
         kCFNetworkProxiesProxyAutoConfigJavaScript: "function FindProxyForURL(url, host) { \(body) }"]
    }

    func test_scriptPicksPerAddress() async {
        let system = script(#"return host == "example.com" ? "PROXY a.local:1; SOCKS s.local:2; DIRECT" : "PROXY b.local:3";"#)
        await check(route(https, system: system), [.http(host: "a.local", port: 1), .socks(host: "s.local", port: 2), .direct])
        // Nothing the script didn't name, such as a direct connection.
        await check(route(URL(string: "https://other.test:443")!, system: system), [.http(host: "b.local", port: 3)])
    }

    func test_scriptThatNamesNothingUsableIsNotADirectConnection() async {
        let answer = await route(https, system: script(#"return "SPDY x.local:1";"#))
        XCTAssertNil(answer)
    }

    /// A work network's script can't be loaded at home. macOS connects
    /// directly then, or uses the proxy set next to the script.
    func test_scriptThatCannotBeLoaded() async {
        let gone: [CFString: Any] = [kCFNetworkProxiesProxyAutoConfigEnable: 1,
                                     kCFNetworkProxiesProxyAutoConfigURLString: "http://127.0.0.1:1/p.pac"]
        await check(route(https, system: gone), [.direct])
        await check(route(https, system: gone.merging(webProxies) { a, _ in a }), [.http(host: "secure.local", port: 3129)])
        await check(route(https, system: script("return nope.x;")), [.direct])
    }
}
