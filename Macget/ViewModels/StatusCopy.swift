import Foundation

/// What "Needs a look" says about one download: what happened, what MacGet is
/// doing about it, and what you can do — in plain words, with one primary and
/// one secondary action. The raw technical text goes in `detail` and is shown
/// only behind a Details disclosure.
struct StatusCopy: Equatable {
    /// Decides the status icon and colour. Colour is never used alone.
    enum Tone: Equatable { case waiting, problem, info }

    enum Action: Equatable {
        /// Resume now (clears the retry backoff).
        case tryNow
        case pause
        case remove
        /// Focus the add field so a fresh link can be pasted.
        case pasteNewLink
        case learnHow
        /// Clear the learned per-host connection limit.
        case forgetLimit
        case details
    }

    let status: String
    let tone: Tone
    let message: String
    /// Live line under the message: "Trying again on its own", "6.8 MB/s · about 3 min left".
    let doing: String?
    let primary: Action?
    let secondary: Action?
    let detail: String?

    /// Shown once at the top of the page.
    static let pageNote = "Nothing here loses what you’ve already downloaded"

    static func make(_ item: NeedsLookItem) -> StatusCopy {
        let row = item.row
        switch item.reason {
        case .waiting(let text):
            if text.localizedCaseInsensitiveContains("network") {
                return StatusCopy(
                    status: "Waiting for internet", tone: .waiting,
                    message: "Your Mac isn’t connected to the internet right now. MacGet will carry on by itself when it’s back.",
                    doing: "Starts again when you’re back online",
                    primary: .tryNow, secondary: .pause, detail: text)
            }
            let safe = row.bytesDownloaded > 0
                ? "the \(ByteFormatter.string(row.bytesDownloaded)) you already have is safe."
                : "nothing you’ve downloaded is lost."
            return StatusCopy(
                status: "Waiting", tone: .waiting,
                message: "Nothing is coming through from this website right now. MacGet keeps trying on its own, and \(safe)",
                doing: "MacGet will try again on its own",
                primary: .tryNow, secondary: .pause, detail: text)

        case .failed(let error):
            return failed(error)

        case .hostLimited(let reason):
            let figures = DownloadFigures.make(row)
            return StatusCopy(
                status: "Downloading slowly", tone: .info,
                message: "This website limits how fast you can download from it. MacGet is going as fast as it allows.",
                doing: row.speedBytesPerSec > 0 ? figures.rowMeta : nil,
                // Only a limit learned in an earlier session is stored; one
                // that kicked in during this download has nothing to forget.
                primary: reason == .learnedHostCap ? .forgetLimit : nil,
                secondary: .details,
                detail: reason.displayText)

        case .torrentPortClosed:
            let gettingInfo = (row.totalBytes ?? 0) <= 0
            return StatusCopy(
                status: gettingInfo ? "Getting torrent info…" : "May be slow", tone: .info,
                message: "MacGet can’t reach other people sharing this file very well, so it may be slow. You can fix this with port forwarding.",
                doing: nil,
                primary: .learnHow, secondary: .pause,
                detail: "The listening port isn’t reachable from the internet (no port mapping from the router).")
        }
    }

    private static func failed(_ error: String) -> StatusCopy {
        let e = error.lowercased()
        let detail = error.isEmpty ? nil : error
        func has(_ any: String...) -> Bool { any.contains { e.contains($0) } }

        if has("proxy authentication") {
            return StatusCopy(
                status: "Needs a password", tone: .problem,
                message: "Your network’s proxy wants you to sign in first. Try again and MacGet will ask for your username and password.",
                doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
        }
        if has("username and password", "authentication required") {
            return StatusCopy(
                status: "Needs a password", tone: .problem,
                message: "This website wants you to sign in before it lets you download this file. Try again and MacGet will ask for your username and password.",
                doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
        }
        if has("kind of sign-in") {
            return StatusCopy(
                status: "Can’t sign in", tone: .problem,
                message: "\(e.contains("proxy") ? "Your network’s proxy" : "This website") wants a kind of sign-in that MacGet doesn’t support. Try the download on another network, or in your browser.",
                doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
        }
        if has("proxy settings") {
            return StatusCopy(
                status: "Check your proxy", tone: .problem,
                message: "MacGet couldn’t use the proxy set up on this Mac, so it stopped rather than go around it. Check the proxy in System Settings ▸ Network, then try again.",
                doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
        }
        if has("disk space") {
            return StatusCopy(
                status: "Not enough space", tone: .problem,
                message: "Your Mac doesn’t have enough free space for this file. Make some room, then try again.",
                doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
        }
        if has("403", "404", "410", "refused", "expired") {
            return StatusCopy(
                status: "Couldn’t download", tone: .problem,
                message: "The server refused this link. It may have expired. Paste a new link and MacGet will try again.",
                doing: nil, primary: .pasteNewLink, secondary: .remove, detail: detail)
        }
        if has("does not support resuming") {
            return StatusCopy(
                status: "Couldn’t finish", tone: .problem,
                message: "The connection dropped, and this website can’t carry on from where it stopped. Try again to start it over.",
                doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
        }
        return StatusCopy(
            status: "Couldn’t download", tone: .problem,
            message: "Something went wrong while downloading this file. Try again, or paste a new link if it keeps happening.",
            doing: nil, primary: .tryNow, secondary: .remove, detail: detail)
    }

    /// The button title for an action on this row.
    static func title(_ action: Action, for copy: StatusCopy) -> String {
        switch action {
        case .tryNow:       return copy.tone == .waiting ? "Try now" : "Try again"
        case .pause:        return "Pause"
        case .remove:       return "Remove"
        case .pasteNewLink: return "Paste new link"
        case .learnHow:     return "Learn how"
        case .forgetLimit:  return "Forget limit"
        case .details:      return "Details"
        }
    }
}
