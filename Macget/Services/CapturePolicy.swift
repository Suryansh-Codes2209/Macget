import Foundation

/// Why the app refused a capture. The raw value is the `reason` written into
/// the `.nack` file and passed back to the extension.
enum CaptureRejection: String, Sendable {
    case captureDisabled, mediaNotAllowed, invalid, probeFailed, notAFile, late
}

/// What to do with an accepted capture.
enum CaptureAction: Sendable, Equatable {
    case file(url: URL, filename: String?, headers: [String: String])
    case media(pageURL: URL, title: String?, headers: [String: String])
}

enum CaptureDecision: Sendable, Equatable {
    case accept(CaptureAction)
    case reject(CaptureRejection)
}

/// The decision that can be made without touching the network.
enum CapturePrecheck: Sendable, Equatable {
    case reject(CaptureRejection)
    /// A media capture from the Firefox add-on; no probe.
    case acceptMedia(CaptureAction)
    /// A file capture; always `.file`. Probe it, then `judge`.
    case needsProbe(CaptureAction)
}

/// The rules for browser captures, as pure functions.
///
/// A file capture is always a plain file download: it never goes through
/// `MediaURLClassifier`, whatever its host. Media extraction is reachable only
/// from the Firefox add-on, identified by the sender the host recorded, so the
/// Chromium extension cannot reach it by any path.
enum CapturePolicy {
    /// No acceptance this close to the host's deadline: the host may already be
    /// withdrawing the request, and the extension would resume its own copy.
    static let deadlineMargin: TimeInterval = 0.3

    static func precheck(_ envelope: CaptureEnvelope,
                         browserCaptureEnabled: Bool,
                         mediaExtractionEnabled: Bool,
                         now: Date) -> CapturePrecheck {
        if now.timeIntervalSince1970 > envelope.deadline - deadlineMargin {
            return .reject(.late)
        }
        let request = envelope.request
        let headers = request.requestHeaders

        if request.kind == .media {
            let fromFirefoxAddon = envelope.sender.browser == .firefox
                && envelope.sender.id == NativeMessagingInstaller.firefoxExtensionID
            guard fromFirefoxAddon, mediaExtractionEnabled else { return .reject(.mediaNotAllowed) }
            guard let page = URLValidation.parsePlausibleHTTPURL(request.pageURL ?? request.url) else {
                return .reject(.invalid)
            }
            return .acceptMedia(.media(pageURL: page, title: request.title, headers: headers))
        }

        guard browserCaptureEnabled else { return .reject(.captureDisabled) }
        guard let url = URLValidation.parsePlausibleHTTPURL(request.url) else { return .reject(.invalid) }
        let filename = request.filename.map(FilenameResolver.sanitize).flatMap { $0.isEmpty ? nil : $0 }
        return .needsProbe(.file(url: url, filename: filename, headers: headers))
    }

    /// Judge a file capture by its probe. A server that cannot be probed, or
    /// that answers with a web page, keeps the download in the browser.
    static func judge(_ action: CaptureAction,
                      probe: Result<RangeProbeResult, Error>) -> CaptureDecision {
        switch probe {
        case .failure:
            return .reject(.probeFailed)
        case .success(let result):
            let mime = (result.mimeType ?? "")
                .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            if mime == "text/html" || mime == "application/xhtml+xml" {
                return .reject(.notAFile)
            }
            return .accept(action)
        }
    }
}
