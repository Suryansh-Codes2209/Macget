import Foundation
import OSLog

/// The app's half of the capture handshake with `MacgetCaptureHost` (wire
/// protocol v2).
///
/// The host drops `<uuid>.json` (a `CaptureEnvelope`) into the inbox and waits
/// until the envelope's deadline for a verdict. For each request this class:
///
/// 1. claims it by renaming `<uuid>.json` to `<uuid>.claimed`. If the rename
///    fails, the host has already withdrawn it; skip.
/// 2. discards, without deciding, anything older than 120 s or not a v2
///    envelope (a 1.4 host's file). Nothing made while MacGet was off or not
///    listening is ever replayed.
/// 3. runs `decide`, off the scan loop, so one slow probe does not hold up the
///    next file. An undecodable v2 envelope is refused as `invalid`.
/// 4. writes `<uuid>.ack` or `<uuid>.nack` atomically, removes the claim, and
///    only then hands an accepted action to `onAccepted`. Nothing is accepted
///    after `deadline - 0.3 s`; such a decision becomes `nack` `late`.
///
/// The host deletes the verdict file after reading it.
@MainActor
final class CaptureInbox {
    /// Fired for each accepted capture, after its `.ack` is on disk.
    var onAccepted: ((CaptureAction) -> Void)?

    /// Test hook: runs just before a request file is claimed.
    var willClaim: ((URL) -> Void)?

    /// Requests (and leftover claims or verdicts) older than this are deleted unread.
    static let staleAfter: TimeInterval = 120

    private let directory: URL
    private let now: () -> Date
    private let decide: (CaptureEnvelope) async -> CaptureDecision
    private var source: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var enabled = false
    private var inFlight: [String: Task<Void, Never>] = [:]
    private let log = Logger(subsystem: "com.macget", category: "CaptureInbox")

    /// The shared inbox path. Must match `MacgetCaptureHost`'s computation.
    nonisolated static var defaultDirectory: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("Macget", isDirectory: true)
            .appendingPathComponent("incoming", isDirectory: true)
    }

    init(directory: URL = CaptureInbox.defaultDirectory,
         now: @escaping () -> Date = Date.init,
         decide: @escaping (CaptureEnvelope) async -> CaptureDecision) {
        self.directory = directory
        self.now = now
        self.decide = decide
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        if on { start() } else { stop() }
    }

    private func start() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Sweep whatever is already there. Stale files are deleted, not ingested.
        Task { await self.scanNow() }

        dirFD = open(directory.path, O_EVTONLY)
        guard dirFD >= 0 else {
            log.error("Could not open inbox directory for watching: \(self.directory.path)")
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD, eventMask: [.write], queue: .main
        )
        src.setEventHandler { [weak self] in
            Task { @MainActor in await self?.scanNow() }
        }
        src.setCancelHandler { [weak self] in
            if let fd = self?.dirFD, fd >= 0 { close(fd) }
            self?.dirFD = -1
        }
        source = src
        src.resume()
    }

    private func stop() {
        source?.cancel()
        source = nil
    }

    /// Claim every waiting request, start a decision for each, and return once
    /// every decision in flight (from this scan or an earlier one) is written.
    func scanNow() async {
        guard enabled else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }

        for file in files {
            switch file.pathExtension {
            case "json":
                claim(file)
            case "claimed", "ack", "nack":
                let stem = file.deletingPathExtension().lastPathComponent
                if inFlight[stem] == nil, age(ofFileAt: file) > Self.staleAfter {
                    try? fm.removeItem(at: file)   // left behind by a crash or a vanished host
                }
            default:
                continue
            }
        }

        while let next = inFlight.values.first {
            await next.value
        }
    }

    // MARK: - Steps

    private func claim(_ file: URL) {
        let fm = FileManager.default
        let stem = file.deletingPathExtension().lastPathComponent
        let claimed = directory.appendingPathComponent("\(stem).claimed")

        willClaim?(file)
        do {
            try fm.moveItem(at: file, to: claimed)
        } catch {
            return   // withdrawn by the host, or claimed by a concurrent scan
        }

        guard let data = try? Data(contentsOf: claimed),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (object["v"] as? Int) == 2 else {
            log.info("Discarding a capture file that is not a v2 envelope: \(stem, privacy: .public)")
            try? fm.removeItem(at: claimed)
            return
        }

        let ageSeconds = (object["receivedAt"] as? Double).map { now().timeIntervalSince1970 - $0 }
            ?? age(ofFileAt: claimed)
        guard ageSeconds <= Self.staleAfter else {
            log.info("Discarding a stale capture without ingesting it: \(stem, privacy: .public)")
            try? fm.removeItem(at: claimed)
            return
        }

        guard let envelope = try? JSONDecoder().decode(CaptureEnvelope.self, from: data) else {
            log.error("Refusing a malformed capture: \(stem, privacy: .public)")
            finish(stem: stem, deadline: .infinity, decision: .reject(.invalid))
            return
        }

        inFlight[stem] = Task { @MainActor in
            let decision = await self.decide(envelope)
            self.finish(stem: stem, deadline: envelope.deadline, decision: decision)
            self.inFlight[stem] = nil
        }
    }

    private func finish(stem: String, deadline: Double, decision: CaptureDecision) {
        var decision = decision
        if case .accept = decision,
           now().timeIntervalSince1970 > deadline - CapturePolicy.deadlineMargin {
            decision = .reject(.late)
        }

        let written: Bool
        switch decision {
        case .accept:
            written = writeVerdict(stem: stem, ext: "ack", body: ["ok": true])
        case .reject(let reason):
            written = writeVerdict(stem: stem, ext: "nack", body: ["ok": false, "reason": reason.rawValue])
            log.info("Refused a capture (\(reason.rawValue, privacy: .public)); it stays in the browser.")
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(stem).claimed"))

        // Without an ack on disk the host reports a timeout and the browser
        // keeps its copy, so starting our own download would duplicate it.
        if written, case .accept(let action) = decision {
            onAccepted?(action)
        }
    }

    private func writeVerdict(stem: String, ext: String, body: [String: Any]) -> Bool {
        do {
            let data = try JSONSerialization.data(withJSONObject: body)
            try data.write(to: directory.appendingPathComponent("\(stem).\(ext)"), options: .atomic)
            return true
        } catch {
            log.error("Could not write the capture verdict for \(stem, privacy: .public): \(error.localizedDescription)")
            return false
        }
    }

    private func age(ofFileAt url: URL) -> TimeInterval {
        // File times are wall-clock, so compare them with the real clock.
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return Date().timeIntervalSince(modified ?? Date())
    }
}
