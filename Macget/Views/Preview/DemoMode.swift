import Foundation
import AppKit

/// `-MacgetDemoData YES` (Debug builds only) fills the window with the
/// mockup's sample downloads for screenshots. The list is never bootstrapped,
/// so the engine never loads, resumes or writes the real queue.json.
///
/// Extra launch arguments pick what the window shows:
/// - `-MacgetDemoSet main|states|empty` — which sample set (default `main`).
/// - `-MacgetDemoPage downloads|finished|needsALook|books` — the sidebar page.
/// - `-MacgetDemoDetails YES` — open the card's Details.
/// - `-MacgetDemoOpen connections|addLink|settings` — open that popover, or Settings.
/// - `-appearance day|night` — Day or Night (the Settings key, via the argument domain).
enum DemoMode {
    static var isOn: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "MacgetDemoData")
        #else
        false
        #endif
    }

    private static func string(_ key: String) -> String? {
        isOn ? UserDefaults.standard.string(forKey: key) : nil
    }

    static var page: SidebarPage? { string("MacgetDemoPage").flatMap(SidebarPage.init(rawValue:)) }
    static var detailsOpen: Bool { isOn && UserDefaults.standard.bool(forKey: "MacgetDemoDetails") }
    private static var open: String? { string("MacgetDemoOpen") }

    static let demoLink = URL(string: "https://releases.ubuntu.com/26.04/ubuntu-26.04-desktop-arm64.iso")!

    @MainActor
    static func load(list: DownloadListViewModel, inspector: InspectorModel, hostLimits: HostLimitWatcher,
                     connections: ConnectionsModel, settings: SettingsViewModel) {
        #if DEBUG
        let set = string("MacgetDemoSet").flatMap(PreviewFixtures.Sample.init(rawValue:)) ?? .main
        let rows = PreviewFixtures.all(set)
        list.loadDemo(rows)
        inspector.demoInspection = { id in PreviewFixtures.inspection(for: id, rows: rows) }
        inspector.seedDemoHistory(PreviewFixtures.speedHistory)
        hostLimits.inspect = { id in PreviewFixtures.inspection(for: id, rows: rows) }
        connections.loadDemo([PreviewFixtures.wifiLink, PreviewFixtures.iphoneLink])
        // In memory only: never persisted, so the real settings are untouched.
        settings.settings.bonding.enabled = true
        #endif
    }

    /// A command bar already holding the mockup's link, read as 6.25 GB.
    @MainActor
    static func commandBar(defaultThreads: @escaping () -> Int) -> CommandBarModel? {
        #if DEBUG
        guard open == "addLink" else { return nil }
        let model = CommandBarModel(probe: { _ in
            RangeProbeResult(totalBytes: 6_250_000_000, acceptsRanges: true, etag: nil, lastModified: nil,
                             contentDispositionFilename: nil, suggestedFilename: nil, mimeType: nil)
        }, defaultThreads: defaultThreads, debounce: .zero)
        model.text = demoLink.absoluteString
        model.textChanged()
        return model
        #else
        return nil
        #endif
    }

    @MainActor
    static func prepare(copiedLink: CopiedLinkModel, toasts: ToastCenter, openConnections: () -> Void,
                        openSettings: () -> Void) {
        #if DEBUG
        if open == "settings" { openSettings() }
        if string("MacgetDemoSet") == PreviewFixtures.Sample.empty.rawValue { copiedLink.loadDemo(demoLink) }
        if open == "connections" { openConnections() }
        if UserDefaults.standard.bool(forKey: "MacgetDemoToast") {
            toasts.show(.init(id: UUID(), title: "Moby Dick - Herman Melville.epub finished", subtitle: "1.2 MB · Downloads",
                              fileURL: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")))
        }
        #endif
    }

    /// `-MacgetSnapshot /path/out.png` (Debug only): after the window settles,
    /// render the window frame (title bar and toolbar included) to a PNG and
    /// quit. An open popover is written beside it as `out-popover.png`. For
    /// screenshots on machines where `screencapture` lacks the Screen
    /// Recording permission.
    @MainActor
    static func snapshotIfRequested() async {
        #if DEBUG
        guard let path = UserDefaults.standard.string(forKey: "MacgetSnapshot") else { return }
        let delay = UserDefaults.standard.double(forKey: "MacgetSnapshotDelay")
        try? await Task.sleep(for: .seconds(delay > 0 ? delay : 3))
        let titled = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.titled) }
        // -MacgetDemoOpen settings snapshots the Settings window instead.
        let wantsSettings = UserDefaults.standard.string(forKey: "MacgetDemoOpen") == "settings"
        guard let window = (wantsSettings ? titled.first { $0.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true || $0.title != "" && !$0.title.contains("Downloads") } : nil) ?? titled.first,
              let frameView = window.contentView?.superview else { return }
        // -MacgetSnapshotSize 860x560 checks the narrow layouts.
        if let size = UserDefaults.standard.string(forKey: "MacgetSnapshotSize")?.split(separator: "x"),
           size.count == 2, let w = Double(size[0]), let h = Double(size[1]) {
            window.setContentSize(NSSize(width: w, height: h))
            try? await Task.sleep(for: .seconds(1))
        }
        write(frameView, to: URL(fileURLWithPath: path))
        for other in NSApp.windows where other !== window && other.isVisible
            && String(describing: type(of: other)).contains("Popover") {
            if let view = other.contentView?.superview ?? other.contentView {
                write(view, to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-popover.png")))
            }
        }
        // exit, not terminate: demo mode never bootstraps the engine, so the
        // delegate's orderly shutdown has nothing to wait for.
        if !UserDefaults.standard.bool(forKey: "MacgetSnapshotKeepOpen") { exit(0) }
        #endif
    }

    @MainActor
    private static func write(_ view: NSView, to url: URL) {
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
