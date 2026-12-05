import Foundation
import OSLog

/// Writes (and removes) the Native Messaging host manifest that lets browser
/// extensions launch `MacgetCaptureHost`. One manifest per browser family, in
/// each browser's `NativeMessagingHosts` directory. The manifest's `path` points
/// at the host executable inside the app bundle and is re-stamped on every
/// install so it survives the user moving Macget.app.
enum NativeMessagingInstaller {
    private static let log = Logger(subsystem: "com.macget", category: "NativeMessaging")

    /// Native-messaging host name the extensions connect to.
    static let hostName = "com.suryansh.macget"

    /// Chromium extension IDs allowed to launch the host. Chromium requires
    /// explicit origins — no wildcards — so we list each one:
    ///   • the unpacked-dev ID, pinned by the `key` in manifest.json, and
    ///   • the Chrome Web Store ID assigned to the published extension.
    /// An Edge Add-ons listing gets its own ID; add it here when it exists.
    static let chromiumExtensionIDs = [
        "knccbiljmilfmhfellkfbdmilpbdkgni",  // unpacked dev (manifest `key`)
        "ldmhmgglgemkoogpokfcgplbpfokcejl",  // Chrome Web Store (published)
    ]

    /// Firefox add-on id (from `browser_specific_settings.gecko.id`).
    static let firefoxExtensionID = "macget@suryansh"

    /// Each browser's own folder under `~/Library/Application Support`. A
    /// manifest goes into `<folder>/NativeMessagingHosts` only when the folder
    /// already exists, i.e. the browser has been run on this Mac.
    ///
    /// The Arc, Vivaldi and Opera paths are from their documentation and
    /// memory, not yet confirmed on a Mac with each browser installed.
    static let chromiumBrowserFolders = [
        "Google/Chrome",
        "Google/Chrome Beta",
        "Google/Chrome Dev",
        "Google/Chrome Canary",
        "Google/Chrome for Testing",
        "Chromium",
        "Microsoft Edge",
        "Microsoft Edge Beta",
        "Microsoft Edge Dev",
        "Microsoft Edge Canary",
        "BraveSoftware/Brave-Browser",
        "BraveSoftware/Brave-Browser-Beta",
        "BraveSoftware/Brave-Browser-Nightly",
        "Arc/User Data",
        "Vivaldi",
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
    ]

    static let firefoxBrowserFolder = "Mozilla"

    private static var defaultAppSupport: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    }

    private static func hostsDirectory(_ folder: String, in appSupport: URL) -> URL {
        appSupport.appendingPathComponent(folder).appendingPathComponent("NativeMessagingHosts")
    }

    /// Absolute path to the host executable inside the running app bundle. Lives
    /// in `Contents/MacOS` alongside the main binary — the codesign-expected
    /// location for nested executables.
    static var hostExecutablePath: String {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/MacgetCaptureHost")
            .path
    }

    // MARK: - Public API

    static func install(appSupport: URL? = nil, hostPath: String? = nil) {
        let appSupport = appSupport ?? defaultAppSupport
        let path = hostPath ?? hostExecutablePath
        guard FileManager.default.fileExists(atPath: path) else {
            log.error("Host executable missing at \(path); skipping manifest install.")
            return
        }
        let fm = FileManager.default
        for folder in chromiumBrowserFolders
        where fm.fileExists(atPath: appSupport.appendingPathComponent(folder).path) {
            write(manifest: chromiumManifest(path: path), to: hostsDirectory(folder, in: appSupport))
        }
        if fm.fileExists(atPath: appSupport.appendingPathComponent(firefoxBrowserFolder).path) {
            write(manifest: firefoxManifest(path: path), to: hostsDirectory(firefoxBrowserFolder, in: appSupport))
        }
    }

    static func uninstall(appSupport: URL? = nil) {
        let appSupport = appSupport ?? defaultAppSupport
        for folder in chromiumBrowserFolders + [firefoxBrowserFolder] {
            let file = hostsDirectory(folder, in: appSupport).appendingPathComponent("\(hostName).json")
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Manifest builders

    private static func chromiumManifest(path: String) -> [String: Any] {
        [
            "name": hostName,
            "description": "Macget download capture host",
            "path": path,
            "type": "stdio",
            "allowed_origins": chromiumExtensionIDs.map { "chrome-extension://\($0)/" },
        ]
    }

    private static func firefoxManifest(path: String) -> [String: Any] {
        [
            "name": hostName,
            "description": "Macget download capture host",
            "path": path,
            "type": "stdio",
            "allowed_extensions": [firefoxExtensionID],
        ]
    }

    private static func write(manifest: [String: Any], to dir: URL) {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            let file = dir.appendingPathComponent("\(hostName).json")
            try data.write(to: file, options: .atomic)
        } catch {
            log.error("Failed writing native-messaging manifest to \(dir.path): \(error.localizedDescription)")
        }
    }
}
