import Foundation

enum URLSessionFactory {
    /// For the app's own large files, such as yt-dlp. Downloads the user adds
    /// run on the Rust engine.
    nonisolated static let shared: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = .infinity
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // Signal latency-sensitive interactive data so macOS doesn't deprioritize
        // network IO when the app is backgrounded.
        config.networkServiceType = .responsiveData
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: config)
    }()

    /// Session for short, interactive metadata requests — OPDS catalog feeds and
    /// the like.
    ///
    /// Deliberately *not* `shared`: that session sets `waitsForConnectivity = true`
    /// and `timeoutIntervalForResource = .infinity`, which is correct for a
    /// multi-gigabyte download and wrong for anything a spinner is waiting on. A
    /// dead catalog URL must surface an error in seconds, not hang the browser.
    nonisolated static let metadata: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: config)
    }()

    /// Per-request transport opt-ins. `assumesHTTP3Capable` lets URLSession try
    /// HTTP/3 on the first request to an origin instead of waiting to discover
    /// Alt-Svc on a prior HTTP/2 response; it falls back cleanly when the server
    /// isn't QUIC-capable. Call on every request the engine issues.
    nonisolated static func applyTransportPreferences(to request: inout URLRequest) {
        request.assumesHTTP3Capable = true
    }

    nonisolated static let userAgent: String = {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        return "Macget/\(appVersion) (macOS \(osVersion.majorVersion).\(osVersion.minorVersion))"
    }()
}
