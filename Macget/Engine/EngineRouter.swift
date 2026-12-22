import Foundation

/// Which HTTP engine runs a download.
enum HTTPEngine: String, Sendable {
    case swift, rust

    /// Hidden setting: `defaults write com.suryansh.Macget MacgetHTTPEngine rust`.
    /// Anything else means Swift. Read each time a download starts.
    static let defaultsKey = "MacgetHTTPEngine"

    static var preferred: HTTPEngine {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(HTTPEngine.init) ?? .swift
    }
}

/// Picks the engine for one run of a download. Both engines use the same
/// partial file and pieces, so a download can change engine between runs.
enum EngineRouter {
    /// Rust only where it does everything Swift would: a SOCKS or scripted proxy
    /// and connection bonding stay on Swift. Bonding counts as soon as it is switched on, even
    /// with one link up, because a phone plugged in mid-download must be able to
    /// join and a Rust session can't add a link.
    static func choose(
        preferred: HTTPEngine,
        download: Download,
        settings: AppSettings,
        proxy: ProxyRoute
    ) -> HTTPEngine {
        guard preferred == .rust,
              download.kind == .httpFile,
              ["http", "https"].contains(download.url.scheme?.lowercased()),
              !settings.bonding.enabled,
              proxy != .other
        else { return .swift }
        return .rust
    }
}
