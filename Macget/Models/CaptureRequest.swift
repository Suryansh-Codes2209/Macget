import Foundation

/// A download captured by a browser extension and handed to Macget via the
/// native-messaging host (dropped as JSON into the inbox directory). The shape
/// matches the JSON the extension's service worker sends.
/// Whether a capture is a plain file download or a media (video) extraction.
enum CaptureKind: String, Codable, Sendable {
    case file
    case media
}

struct CaptureRequest: Codable, Sendable {
    /// The URL to fetch: the browser's `finalUrl` (after redirects) when it had one.
    let url: String
    /// The URL the download started from, before redirects. Informational.
    var originalURL: String?
    var filename: String?
    var referer: String?
    var userAgent: String?
    var cookie: String?
    var mimeType: String?
    var totalBytes: Int64?
    var origin: String?

    /// Discriminator from the extension. Absent (`nil`) for older payloads → `.file`.
    var kind: CaptureKind?
    /// For media captures: the watch/page URL handed to yt-dlp.
    var pageURL: String?
    /// For media captures: a direct stream/manifest hint, if the extension sniffed one.
    var mediaURL: String?
    /// HLS/DASH manifest URLs sniffed on the page (best-effort hints).
    var manifestURLs: [String]?
    var formatID: String?
    var title: String?

    /// Build the per-download request headers from the capture. Cookies are
    /// included so authenticated downloads work; `RequestHeaderPolicy` redacts
    /// them before anything is persisted.
    var requestHeaders: [String: String] {
        var h: [String: String] = [:]
        if let referer, !referer.isEmpty { h["Referer"] = referer }
        if let userAgent, !userAgent.isEmpty { h["User-Agent"] = userAgent }
        if let cookie, !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }
}

/// Who sent a capture, as the native-messaging host saw it. Chromium passes the
/// calling origin (`chrome-extension://<id>/`) as the host's first argument;
/// Firefox passes the manifest path and then the add-on id.
struct CaptureSender: Codable, Sendable, Equatable {
    enum Browser: String, Codable, Sendable { case chromium, firefox, unknown }
    let browser: Browser
    let id: String
}

/// One inbox file, wire protocol v2: the extension's request wrapped with the
/// sender and the time budget the host will wait for a verdict.
struct CaptureEnvelope: Codable, Sendable {
    let v: Int
    let id: String
    let sender: CaptureSender
    /// Seconds since 1970, when the host received the message.
    let receivedAt: Double
    /// Seconds since 1970. The host gives up (and withdraws the file) here.
    let deadline: Double
    let request: CaptureRequest
}
