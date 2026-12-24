import Foundation

/// How a download's requests must reach a server, worked out from the app's
/// proxy setting or, without one, the system's.
struct ProxyRoute: Equatable, Sendable {
    enum Hop: Equatable, Sendable {
        case direct
        case http(host: String, port: Int)
        /// SOCKS 5, which only the system's settings can name.
        case socks(host: String, port: Int)
    }

    /// What to try, in order. The next one is only for when this one can't be reached.
    var hops: [Hop]
    /// True with system settings, which may say something else about another
    /// address; the app's own setting covers them all.
    var perAddress: Bool

    static let direct = ProxyRoute(hops: [.direct], perAddress: false)

    /// Nil: the settings ask for something the engine can't do or work out.
    /// Connecting directly instead would go around the user's proxy.
    static func resolve(for url: URL, settings: AppSettings) async -> ProxyRoute? {
        await resolve(for: url, settings: settings,
                      system: CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:])
    }

    /// `system` is what `CFNetworkCopySystemProxySettings` returns.
    static func resolve(for url: URL, settings: AppSettings, system: [String: Any]) async -> ProxyRoute? {
        // The same rule as `URLSessionFactory.proxyDictionary`: half a setting is none.
        if let host = settings.proxyHost, !host.isEmpty, let port = settings.proxyPort, port > 0 {
            return ProxyRoute(hops: [.http(host: host, port: port)], perAddress: false)
        }
        let switches = [kCFNetworkProxiesHTTPEnable, kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesSOCKSEnable,
                        kCFNetworkProxiesProxyAutoConfigEnable, kCFNetworkProxiesProxyAutoDiscoveryEnable]
        guard switches.contains(where: { (system[$0 as String] as? Int ?? 0) != 0 }) else { return .direct }
        let entries = entries(CFNetworkCopyProxiesForURL(url as CFURL, system as CFDictionary).takeRetainedValue())
        var hops: [Hop] = []
        for entry in entries {
            switch entry {
            case .hop(let hop): hops.append(hop)
            case .unknown: return nil
            case .script(let script):
                // What macOS lists after a script is for when it can't be
                // loaded, such as a work network's script at home. One that
                // answered is followed to the letter: `URLSession` would still
                // connect directly when every proxy the script named is down.
                guard let answer = await script.run(for: url) else { continue }
                for entry in answer {
                    guard case .hop(let hop) = entry else { return nil }
                    hops.append(hop)
                }
                return hops.isEmpty ? nil : ProxyRoute(hops: hops, perAddress: true)
            }
        }
        return hops.isEmpty ? nil : ProxyRoute(hops: hops, perAddress: true)
    }

    fileprivate enum Entry: Sendable {
        case hop(Hop)
        case script(ProxyScript)
        case unknown
    }

    /// Reads a list as `CFNetworkCopyProxiesForURL` and proxy scripts give it.
    fileprivate static func entries(_ list: CFArray) -> [Entry] {
        (list as? [[String: Any]] ?? []).map { entry in
            guard let type = entry[kCFProxyTypeKey as String] as? String else { return .unknown }
            switch type as CFString {
            case kCFProxyTypeNone:
                return .hop(.direct)
            case kCFProxyTypeAutoConfigurationURL:
                return (entry[kCFProxyAutoConfigurationURLKey as String] as? URL).map { .script(.url($0)) } ?? .unknown
            case kCFProxyTypeAutoConfigurationJavaScript:
                return (entry[kCFProxyAutoConfigurationJavaScriptKey as String] as? String).map { .script(.code($0)) } ?? .unknown
            default:
                break
            }
            guard let host = entry[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
                  let port = entry[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port)
            else { return .unknown }
            switch type as CFString {
            // "HTTPS" means a proxy for https addresses; it is spoken to the same way.
            case kCFProxyTypeHTTP, kCFProxyTypeHTTPS: return .hop(.http(host: host, port: port))
            case kCFProxyTypeSOCKS: return .hop(.socks(host: host, port: port))
            default: return .unknown
            }
        }
    }
}

/// An automatic proxy configuration (PAC) script. macOS downloads and runs it.
private enum ProxyScript: Sendable {
    case url(URL)
    case code(String)

    /// Less than the engine waits for an answer (`routes::ANSWER_TIMEOUT`).
    private static let timeout: TimeInterval = 10

    /// Where the script's answer lands. Only the thread that runs it touches it.
    private final class Answer {
        var entries: [ProxyRoute.Entry]?
        var isFinished = false
    }

    /// Nil when the script can't be loaded or fails.
    func run(for url: URL) async -> [ProxyRoute.Entry]? {
        await withCheckedContinuation { continuation in
            // macOS answers through a run loop, so this needs a thread of its own.
            Thread.detachNewThread { continuation.resume(returning: runOnThisThread(for: url)) }
        }
    }

    private func runOnThisThread(for url: URL) -> [ProxyRoute.Entry]? {
        let answer = Answer()
        // The callback may only come while the run loop below runs, and `answer` outlives that.
        var context = CFStreamClientContext()
        context.info = Unmanaged.passUnretained(answer).toOpaque()
        let callback: CFProxyAutoConfigurationResultCallback = { info, proxies, error in
            let answer = Unmanaged<Answer>.fromOpaque(info).takeUnretainedValue()
            // With an error there is no list: `proxies` is null, whatever its type says.
            if error == nil { answer.entries = ProxyRoute.entries(proxies) }
            answer.isFinished = true
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        let source = switch self {
        case .url(let script): CFNetworkExecuteProxyAutoConfigurationURL(script as CFURL, url as CFURL, callback, &context)
        case .code(let script): CFNetworkExecuteProxyAutoConfigurationScript(script as CFString, url as CFURL, callback, &context)
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        let deadline = Date(timeIntervalSinceNow: Self.timeout)
        while !answer.isFinished, deadline.timeIntervalSinceNow > 0 {
            CFRunLoopRunInMode(.defaultMode, deadline.timeIntervalSinceNow, false)
        }
        CFRunLoopSourceInvalidate(source)
        return withExtendedLifetime(answer) { answer.entries }
    }
}
