import Foundation

/// Which HTTP engine runs a download.
enum HTTPEngine: String, Sendable {
    case swift, rust

    /// Hidden way back to the old engine:
    /// `defaults write com.suryansh.Macget MacgetHTTPEngine swift`.
    /// Anything else means Rust. Read each time a download starts.
    static let defaultsKey = "MacgetHTTPEngine"

    static var preferred: HTTPEngine { preferred(in: .standard) }

    static func preferred(in defaults: UserDefaults) -> HTTPEngine {
        defaults.string(forKey: defaultsKey).flatMap(HTTPEngine.init) ?? .rust
    }
}

/// Picks the engine for one run of a download. Both engines use the same
/// partial file and pieces, so a download can change engine between runs.
enum EngineRouter {
    /// Rust for every http(s) file. What turns out to be beyond it, the job
    /// hands to Swift itself.
    static func choose(
        preferred: HTTPEngine,
        download: Download
    ) -> HTTPEngine {
        guard preferred == .rust,
              download.kind == .httpFile,
              ["http", "https"].contains(download.url.scheme?.lowercased())
        else { return .swift }
        return .rust
    }
}
