import Foundation
import AppKit

/// `-MacgetDemoData YES` (Debug builds only) fills the window with the
/// mockup's sample downloads for screenshots. The list is never bootstrapped,
/// so the engine never loads, resumes or writes the real queue.json.
enum DemoMode {
    static var isOn: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "MacgetDemoData")
        #else
        false
        #endif
    }

    @MainActor
    static func load(list: DownloadListViewModel, inspector: InspectorModel) {
        #if DEBUG
        let rows = PreviewFixtures.all()
        list.loadDemo(rows)
        inspector.demoInspection = { id in PreviewFixtures.inspection(for: id, rows: rows) }
        #endif
    }

    @MainActor
    static func showToast(_ center: ToastCenter) {
        #if DEBUG
        center.show(.init(id: UUID(), title: "moby-dick.epub finished", subtitle: "1.2 MB · Downloads",
                          fileURL: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")))
        #endif
    }

    /// `-MacgetSnapshot /path/out.png` (Debug only): after the window settles,
    /// render the whole window frame (title bar and toolbar included) to a PNG
    /// and quit. For screenshots on machines where `screencapture` lacks the
    /// Screen Recording permission.
    @MainActor
    static func snapshotIfRequested() async {
        #if DEBUG
        guard let path = UserDefaults.standard.string(forKey: "MacgetSnapshot") else { return }
        let delay = UserDefaults.standard.double(forKey: "MacgetSnapshotDelay")
        try? await Task.sleep(for: .seconds(delay > 0 ? delay : 3))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.titled) }),
              let frameView = window.contentView?.superview else { return }
        // -MacgetSnapshotSize 860x560 checks the narrow layouts.
        if let size = UserDefaults.standard.string(forKey: "MacgetSnapshotSize")?.split(separator: "x"),
           size.count == 2, let w = Double(size[0]), let h = Double(size[1]) {
            window.setContentSize(NSSize(width: w, height: h))
            try? await Task.sleep(for: .seconds(1))
        }
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        frameView.cacheDisplay(in: bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        if !UserDefaults.standard.bool(forKey: "MacgetSnapshotKeepOpen") { NSApp.terminate(nil) }
        #endif
    }
}
