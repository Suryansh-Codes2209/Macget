import Foundation

/// How a download's requests must reach the server, worked out from the app's
/// proxy setting or, without one, the system's.
enum ProxyRoute: Equatable, Sendable {
    /// `perAddress`: the system has proxy settings that spare this address.
    case direct(perAddress: Bool)
    /// `perAddress`: true for a system proxy, which may not apply to every
    /// address; the app's own setting covers them all.
    case http(host: String, port: Int, perAddress: Bool)
    /// A SOCKS proxy, or a script that picks one: only the Swift engine
    /// (`URLSession`) handles these.
    case other

    static func resolve(for url: URL, settings: AppSettings) -> ProxyRoute {
        resolve(for: url, settings: settings,
                system: CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:])
    }

    /// `system` is what `CFNetworkCopySystemProxySettings` returns.
    static func resolve(for url: URL, settings: AppSettings, system: [String: Any]) -> ProxyRoute {
        // The same rule as `URLSessionFactory.proxyDictionary`: half a setting is none.
        if let host = settings.proxyHost, !host.isEmpty, let port = settings.proxyPort, port > 0 {
            return .http(host: host, port: port, perAddress: false)
        }
        let switches = [kCFNetworkProxiesHTTPEnable, kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesSOCKSEnable,
                        kCFNetworkProxiesProxyAutoConfigEnable, kCFNetworkProxiesProxyAutoDiscoveryEnable]
        guard switches.contains(where: { (system[$0 as String] as? Int ?? 0) != 0 }) else {
            return .direct(perAddress: false)
        }
        // More than one entry is a list to try in order, which only URLSession does.
        guard let proxies = CFNetworkCopyProxiesForURL(url as CFURL, system as CFDictionary).takeRetainedValue() as? [[String: Any]],
              proxies.count == 1, let type = proxies[0][kCFProxyTypeKey as String] as? String else { return .other }
        if type == kCFProxyTypeNone as String { return .direct(perAddress: true) }
        // "HTTPS" means a proxy for https addresses; it is spoken to the same way.
        guard type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String,
              let host = proxies[0][kCFProxyHostNameKey as String] as? String, !host.isEmpty,
              let port = proxies[0][kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port)
        else { return .other }
        return .http(host: host, port: port, perAddress: true)
    }
}
