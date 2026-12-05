import Foundation

// MacgetCaptureHost — a Native Messaging host (wire protocol v2).
//
// Browsers launch this executable and speak the Native Messaging protocol over
// stdio: a 4-byte little-endian length prefix followed by that many bytes of
// UTF-8 JSON. We read exactly one message and answer exactly once.
//
// A capture is offered to Macget, not handed over blind:
//
//   1. Wrap the message in an envelope (who sent it, when, and the deadline)
//      and write it atomically as `<uuid>.json` into Macget's inbox.
//   2. Make sure Macget is running (`open -g`).
//   3. Poll every 50 ms until the deadline (receivedAt + 3.5 s) for the app's
//      verdict: `<uuid>.ack` -> {"ok":true}, `<uuid>.nack` -> {"ok":false,reason}.
//      The verdict file is deleted once read.
//   4. No verdict by the deadline: delete `<uuid>.json`. If that works the
//      request is withdrawn and we answer "timeout". If the app has already
//      claimed it (renamed to `.claimed`), wait 0.5 s more for its verdict.
//
// The extension resumes the browser's own download on anything but ok, so a
// capture is never lost and never replayed later.
//
// This file is compiled on its own by a build phase (no other sources), so it
// stays a single self-contained file.

let appBundleID = "com.suryansh.Macget"

/// Protocol version reported to the extension. Bump when the message shape changes.
let hostVersion = 2

/// How long the host waits for the app's verdict.
let verdictBudget: TimeInterval = 3.5
/// Extra wait once the app has claimed the request but not answered yet.
let claimedGrace: TimeInterval = 0.5
let pollInterval: TimeInterval = 0.05

/// `MACGET_INBOX_DIR` (an absolute path) replaces the default inbox. It exists
/// for tests, which also must not launch the real app.
let inboxOverride: String? = {
    guard let raw = ProcessInfo.processInfo.environment["MACGET_INBOX_DIR"], raw.hasPrefix("/") else { return nil }
    return raw
}()

func inboxDirectory() -> URL {
    let base: URL
    if let inboxOverride {
        base = URL(fileURLWithPath: inboxOverride, isDirectory: true)
    } else {
        base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("Macget", isDirectory: true)
            .appendingPathComponent("incoming", isDirectory: true)
    }
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// Read exactly `count` bytes from stdin, or nil on EOF/short read.
func readExactly(_ count: Int) -> Data? {
    var buffer = Data()
    let stdin = FileHandle.standardInput
    while buffer.count < count {
        let chunk = stdin.readData(ofLength: count - buffer.count)
        if chunk.isEmpty { return nil }   // EOF
        buffer.append(chunk)
    }
    return buffer
}

func readMessage() -> Data? {
    guard let header = readExactly(4) else { return nil }
    let length = UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
    guard length > 0, length <= 16 * 1024 * 1024 else { return nil }   // sanity cap: 16 MB
    return readExactly(Int(length))
}

func reply(_ object: [String: Any]) {
    guard let payload = try? JSONSerialization.data(withJSONObject: object) else { return }
    var length = UInt32(payload.count).littleEndian
    FileHandle.standardOutput.write(Data(bytes: &length, count: 4))
    FileHandle.standardOutput.write(payload)
}

/// Who is calling. Chromium passes the caller's origin
/// (`chrome-extension://<id>/`) as the first argument; Firefox passes the host
/// manifest path and then the add-on id.
func senderFromArguments(_ args: [String]) -> [String: String] {
    let rest = Array(args.dropFirst())
    if let origin = rest.first, origin.hasPrefix("chrome-extension://") {
        let id = origin.dropFirst("chrome-extension://".count).split(separator: "/").first.map(String.init) ?? ""
        return ["browser": "chromium", "id": id]
    }
    if rest.count >= 2, rest[0].hasSuffix(".json") {
        return ["browser": "firefox", "id": rest[1]]
    }
    return ["browser": "unknown", "id": ""]
}

/// Ensure Macget is running so it sees the request. `open -g` is idempotent —
/// launching an already-running app just no-ops without foregrounding it.
func launchApp() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = ["-g", "-b", appBundleID]
    do {
        try task.run()
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            logError("`open -g -b \(appBundleID)` exited with status \(task.terminationStatus); "
                + "Macget may not be registered with LaunchServices yet. The browser keeps the download.")
        }
    } catch {
        logError("Could not run /usr/bin/open to launch Macget: \(error). The browser keeps the download.")
    }
}

/// Log to stderr — surfaced in Console.app and captured by the browser.
func logError(_ message: String) {
    FileHandle.standardError.write(Data("MacgetCaptureHost: \(message)\n".utf8))
}

/// Read and delete the app's verdict for `id`, if there is one yet.
func takeVerdict(in dir: URL, id: String) -> [String: Any]? {
    let fm = FileManager.default
    let ack = dir.appendingPathComponent("\(id).ack")
    if fm.fileExists(atPath: ack.path) {
        try? fm.removeItem(at: ack)
        return ["ok": true, "version": hostVersion]
    }
    let nack = dir.appendingPathComponent("\(id).nack")
    if let data = try? Data(contentsOf: nack) {
        try? fm.removeItem(at: nack)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let reason = object?["reason"] as? String ?? "refused"
        return ["ok": false, "reason": reason, "version": hostVersion]
    }
    return nil
}

/// Poll for a verdict until `deadline`.
func waitForVerdict(in dir: URL, id: String, until deadline: Date) -> [String: Any]? {
    while true {
        if let verdict = takeVerdict(in: dir, id: id) { return verdict }
        if Date() >= deadline { return nil }
        Thread.sleep(forTimeInterval: min(pollInterval, max(0, deadline.timeIntervalSinceNow)))
    }
}

// MARK: - main

guard let message = readMessage() else {
    reply(["ok": false, "reason": "invalid", "version": hostVersion])
    exit(1)
}

let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any]

// A `kind:"ping"` message is the extension's health check. Answer and exit —
// deliberately writing no inbox file and NOT launching Macget, because opening
// the browser popup must not start the app.
if let kind = object?["kind"] as? String, kind == "ping" {
    reply(["ok": true, "version": hostVersion])
    exit(0)
}

guard let request = object else {
    reply(["ok": false, "reason": "invalid", "version": hostVersion])
    exit(1)
}

let receivedAt = Date()
let deadline = receivedAt.addingTimeInterval(verdictBudget)
let id = UUID().uuidString
let envelope: [String: Any] = [
    "v": 2,
    "id": id,
    "sender": senderFromArguments(CommandLine.arguments),
    "receivedAt": receivedAt.timeIntervalSince1970,
    "deadline": deadline.timeIntervalSince1970,
    "request": request,
]

let dir = inboxDirectory()
let requestFile = dir.appendingPathComponent("\(id).json")
do {
    let data = try JSONSerialization.data(withJSONObject: envelope)
    try data.write(to: requestFile, options: .atomic)
} catch {
    logError("Could not write to the inbox at \(dir.path): \(error)")
    reply(["ok": false, "reason": "inboxUnavailable", "version": hostVersion])
    exit(1)
}

if inboxOverride == nil { launchApp() }

if let verdict = waitForVerdict(in: dir, id: id, until: deadline) {
    reply(verdict)
    exit(0)
}

// Out of time. Withdraw the request so it can never be ingested later.
if (try? FileManager.default.removeItem(at: requestFile)) != nil {
    reply(["ok": false, "reason": "timeout", "version": hostVersion])
    exit(0)
}

// The app claimed it already and is still deciding; give it a moment.
if let verdict = waitForVerdict(in: dir, id: id, until: Date().addingTimeInterval(claimedGrace)) {
    reply(verdict)
    exit(0)
}
reply(["ok": false, "reason": "timeout", "version": hostVersion])
exit(0)
