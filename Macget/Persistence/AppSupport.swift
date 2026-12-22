import Foundation

/// Where MacGet keeps its own files: `~/Library/Application Support/Macget`.
///
/// Tests run inside the real app, so a test run is also an app launch. It must
/// not load the user's queue, take captures meant for their MacGet, or point
/// their browser extension at a test build. Those runs, and demo mode, get an
/// empty temporary folder instead. Everything that reads or writes user data
/// goes through here; don't look up Application Support anywhere else.
enum AppSupport {
    /// This launch is a test run or a demo, not someone using MacGet.
    static let isIsolated = isTestRun || DemoMode.isOn

    static let isTestRun: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
    }()

    /// `~/Library/Application Support`, or its stand-in.
    static let root: URL = {
        let fm = FileManager.default
        if isIsolated {
            return fm.temporaryDirectory.appendingPathComponent("macget-isolated-\(UUID().uuidString)", isDirectory: true)
        }
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
    }()

    /// MacGet's folder in `root`, created on first use.
    static let directory: URL = {
        let dir = root.appendingPathComponent("Macget", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}
