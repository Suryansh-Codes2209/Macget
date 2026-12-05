import Foundation
import Observation

/// What the user typed into the command bar.
enum CommandInput: Equatable {
    case empty, search(String), link(URL), magnet(URL), torrentFile(URL)

    static func classify(_ text: String) -> CommandInput {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .empty }
        if t.lowercased().hasPrefix("magnet:"), let url = URL(string: t) { return .magnet(url) }
        if let url = URLValidation.parsePlausibleHTTPURL(t) { return .link(url) }
        if t.lowercased().hasSuffix(".torrent") {
            if let url = URL(string: t), url.isFileURL { return .torrentFile(url) }
            if t.hasPrefix("/") || t.hasPrefix("~") {
                return .torrentFile(URL(fileURLWithPath: (t as NSString).expandingTildeInPath))
            }
        }
        return .search(t)
    }
}

/// What the bar learned about a link before the user commits to it.
struct LinkDetection: Equatable {
    let typeLabel: String        // "ISO", "Video", "Torrent"
    let sizeText: String?        // "3.9 GB"
    let resumable: Bool?
    let connections: Int?
}

/// Drives the command bar: classifies the text, probes a pasted link after a
/// short debounce (cancelling the previous probe), and exposes a search query
/// only while the text is a search.
@MainActor
@Observable
final class CommandBarModel {
    enum Phase: Equatable {
        case idle, searching, detecting(URL), detected(URL, LinkDetection), unreachable(URL)
    }

    var text: String = ""
    private(set) var phase: Phase = .idle
    /// The bar is expanded into the add options (destination, threads, ...).
    var isExpanded = false

    private let probe: (URL) async throws -> RangeProbeResult
    private let defaultThreads: () -> Int
    private let debounce: Duration
    private var probeTask: Task<Void, Never>?

    init(probe: @escaping (URL) async throws -> RangeProbeResult = { try await RangeProbe.probe(url: $0, session: URLSessionFactory.metadata) },
         defaultThreads: @escaping () -> Int,
         debounce: Duration = .milliseconds(300)) {
        self.probe = probe
        self.defaultThreads = defaultThreads
        self.debounce = debounce
    }

    /// Non-empty only while the text is a search.
    var searchQuery: String {
        if case .search(let q) = CommandInput.classify(text) { return q }
        return ""
    }

    /// What Return or the Download button would add, if anything.
    var addableURL: URL? {
        switch CommandInput.classify(text) {
        case .link(let u), .magnet(let u), .torrentFile(let u): return u
        case .empty, .search: return nil
        }
    }

    func clear() {
        text = ""
        textChanged()
    }

    func textChanged() {
        probeTask?.cancel()
        probeTask = nil
        switch CommandInput.classify(text) {
        case .empty:
            phase = .idle
        case .search:
            phase = .searching
        case .magnet(let url):
            phase = .detected(url, LinkDetection(typeLabel: "Torrent", sizeText: nil, resumable: nil, connections: nil))
        case .torrentFile(let url):
            phase = .detected(url, LinkDetection(typeLabel: "Torrent", sizeText: nil, resumable: nil, connections: nil))
        case .link(let url):
            if MediaURLClassifier.isMediaURL(url) {
                phase = .detected(url, LinkDetection(typeLabel: "Video", sizeText: nil, resumable: nil, connections: nil))
                return
            }
            phase = .detecting(url)
            let debounce = self.debounce
            let probe = self.probe
            probeTask = Task { [weak self] in
                if debounce > .zero {
                    try? await Task.sleep(for: debounce)
                }
                guard !Task.isCancelled else { return }
                let outcome: Result<RangeProbeResult, Error>
                do { outcome = .success(try await probe(url)) } catch { outcome = .failure(error) }
                guard !Task.isCancelled, let self, self.phase == .detecting(url) else { return }
                switch outcome {
                case .success(let r):
                    let ext = url.pathExtension.uppercased()
                    self.phase = .detected(url, LinkDetection(
                        typeLabel: ext.isEmpty ? "File" : String(ext.prefix(5)),
                        sizeText: r.totalBytes.map { ByteFormatter.string($0) },
                        resumable: r.acceptsRanges,
                        connections: r.acceptsRanges ? self.defaultThreads() : 1))
                case .failure:
                    self.phase = .unreachable(url)
                }
            }
        }
    }
}
